// Final review I3: the post-install notes of the old InstallingScreen tests
// (test/widgets/installing_report_test.dart, installing_shrink_test.dart),
// asserted the same way against the routed InstallStep. The old tests stay.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'package:ro_installer/ui/steps/install_step.dart';

import '../services/helper_client_test.dart' as f;
import '../services/helper_v2_test.dart' as v2;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  /// [fs] 'ext4' or 'btrfs': the same table's plan for a Linux partition 2.
  ShrinkInstallationPlan plan([String fs = 'ntfs']) {
    final v =
        jsonDecode(File('test/fixtures/shrink_plan_v1.json').readAsStringSync())
            as Map<String, dynamic>;
    return ShrinkInstallationPlan.fromHelper(
      fs == 'ntfs' ? v['plan'] : (v[fs] as Map<String, dynamic>)['plan'],
      GptDiskSnapshot.fromJson(v['snapshot']),
    );
  }

  InstallerState shrinkState(ShrinkInstallationPlan p) {
    final state = InstallerState(translations: catalog)
      ..selectedDisk = '/dev/vda'
      ..selectedLanguage = 'tr';
    state.updatePartitionMethod('shrink');
    expect(state.partitionMethod, 'shrink');
    expect(state.selectShrinkPlan(p), isTrue);
    expect(state.confirmShrinkPlan(p, state.diskSelectionRevision), isTrue);
    state.confirmedSystemsFingerprint = 'ab' * 32;
    return state;
  }

  InstallerState fullState(String language) {
    final state = InstallerState(translations: catalog)
      ..selectedDisk = '/dev/vda'
      ..selectedLanguage = language
      ..confirmedDevice = f.identity;
    expect(
      state.confirmPlan(
        ApprovedFullDiskPlan(f.identity),
        state.diskSelectionRevision,
      ),
      isTrue,
    );
    state.confirmedSystemsFingerprint = 'ab' * 32;
    return state;
  }

  Future<void> pump(
    WidgetTester tester,
    InstallerState state,
    f.FakeHelperProcess process, {
    required void Function() exported,
    Future<InstallLogExportResult>? pending,
  }) async {
    CommandRunner.setInstance(FakeCommandRunner());
    addTearDown(CommandRunner.resetInstance);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: StageWithinScope(
          within: StageWithin(),
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: InstallStep(
                helperClient: HelperClient(
                  protocolVersion: 2,
                  start: (_, _) async => process,
                ),
                exportSession:
                    ({
                      required startedAt,
                      required finishedAt,
                      required success,
                      required finalStatus,
                      required statusHistory,
                      required technicalLogs,
                      required installContext,
                    }) async {
                      exported();
                      return pending ??
                          const InstallLogExportResult(success: false);
                    },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> settle(WidgetTester tester, bool Function() exported) async {
    for (var i = 0; i < 30 && !exported(); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(exported(), isTrue);
  }

  Map<String, dynamic> progress(int stage, String key) => {
    'protocolVersion': 2,
    'type': 'progress',
    'stage': stage,
    'progress': stage / 10,
    'messageKey': key,
  };

  Map<String, dynamic> failed(String operation) => {
    'protocolVersion': 2,
    'type': 'result',
    'operation': operation,
    'ok': false,
    'error': {'code': 'INSTALL_FAILED', 'message': 'failure'},
  };

  Finder note() => find.byKey(const ValueKey('install-note'));

  for (final fs in ['ntfs', 'ext4', 'btrfs']) {
    testWidgets(
      '$fs: window close is refused while the shrink stage runs; chkdsk note '
      'only for NTFS',
      (tester) async {
        final p = plan(fs);
        final ntfs = fs == 'ntfs';
        final powerKey = ntfs
            ? 'shrink_do_not_power_off'
            : 'shrink_do_not_power_off_linux';
        final state = shrinkState(p);
        final stream = StreamController<List<int>>();
        final process = f.FakeHelperProcess(stream.stream);
        var exported = false;
        await pump(tester, state, process, exported: () => exported = true);
        void send(Map<String, dynamic> value) =>
            stream.add(utf8.encode('${jsonEncode(value)}\n'));
        final sent = jsonDecode(process.sent);
        expect(sent['operation'], 'install-shrink');
        expect(sent['confirmedPlan'], p.json);

        send(progress(1, 'install_stage_disk_preparation'));
        await tester.pump();
        await tester.pump();
        expect(
          await tester.binding.handleRequestAppExit(),
          AppExitResponse.exit,
        );

        send(progress(2, 'install_stage_partitioning'));
        await tester.pump();
        await tester.pump();
        expect(
          await tester.binding.handleRequestAppExit(),
          AppExitResponse.cancel,
        );
        expect(find.text(state.t(powerKey)), findsWidgets);
        expect(
          find.textContaining('Windows'),
          ntfs ? findsWidgets : findsNothing,
        );

        send(progress(3, 'install_stage_formatting'));
        await tester.pump();
        await tester.pump();
        expect(
          await tester.binding.handleRequestAppExit(),
          AppExitResponse.exit,
        );
        expect(find.text(state.t(powerKey)), findsNothing);

        send(v2.report(v2.fixture()));
        send({
          ...f.result('install-shrink', {'installed': true}),
          'protocolVersion': 2,
        });
        await stream.close();
        await settle(tester, () => exported);
        expect(find.text(state.t('done_title')), findsOneWidget);
        // Only Windows checks its disk after its volume was shrunk.
        expect(
          find.text(state.t('shrink_chkdsk_note')),
          ntfs ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        state.dispose();
      },
    );
  }

  testWidgets('the confirmed plan outlives the install; Linux never turns '
      'Windows', (tester) async {
    final p = plan('ext4');
    final state = shrinkState(p);
    final process = f.FakeHelperProcess(
      f.messages([
        progress(2, 'install_stage_partitioning'),
        v2.report(
          v2.fixture()
            ..['terminalStatus'] = 'failed'
            ..['primaryError'] = 'SHRINK_INCOMPLETE'
            ..['failedStage'] = 2
            ..['lastSuccessfulStage'] = 1,
        ),
        failed('install-shrink'),
      ]),
      status: 8,
    );
    var exported = false;
    await pump(tester, state, process, exported: () => exported = true);
    await settle(tester, () => exported);
    expect(identical(state.confirmedShrinkPlan, p), isTrue);
    expect(state.confirmedShrinkPlan!.shrunk.isNtfs, isFalse);
    expect(
      find.text(state.t('shrink_incomplete_linux_table_unchanged')),
      findsOneWidget,
    );
    expect(find.textContaining('Windows'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  const ntfsTexts = {
    'SHRINK_REFUSED': 'shrink_refused_windows_unchanged',
    'SHRINK_INCOMPLETE': 'shrink_incomplete_table_unchanged',
    'SHRINK_TABLE_FAILED': 'shrink_incomplete_table_entry',
  };
  const linuxTexts = {
    'SHRINK_REFUSED': 'shrink_refused_linux_unchanged',
    'SHRINK_INCOMPLETE': 'shrink_incomplete_linux_table_unchanged',
    'SHRINK_TABLE_FAILED': 'shrink_incomplete_linux_table_entry',
  };
  for (final fs in ['ntfs', 'ext4']) {
    for (final primary in [...ntfsTexts.keys, 'STAGE_2_FAILED']) {
      testWidgets('$fs: a $primary install ends with the matching message', (
        tester,
      ) async {
        final state = shrinkState(plan(fs));
        final shrinkTexts = fs == 'ntfs' ? ntfsTexts : linuxTexts;
        final otherTexts = fs == 'ntfs' ? linuxTexts : ntfsTexts;
        final report = v2.fixture()
          ..['terminalStatus'] = 'failed'
          ..['primaryError'] = primary
          ..['failedStage'] = 2
          ..['lastSuccessfulStage'] = 1;
        final process = f.FakeHelperProcess(
          f.messages([
            progress(2, 'install_stage_partitioning'),
            v2.report(report),
            failed('install-shrink'),
          ]),
          status: 8,
        );
        var exported = false;
        await pump(tester, state, process, exported: () => exported = true);
        await settle(tester, () => exported);
        expect(find.text(state.t('install_failed_title')), findsOneWidget);
        // Exactly the text of this failure, never another shrink text.
        for (final entry in shrinkTexts.entries) {
          expect(
            find.text(state.t(entry.value)),
            entry.key == primary ? findsOneWidget : findsNothing,
          );
        }
        for (final key in otherTexts.values) {
          expect(find.text(state.t(key)), findsNothing);
        }
        expect(note(), primary == 'STAGE_2_FAILED' ? findsNothing : findsOne);
        if (fs != 'ntfs') {
          expect(find.textContaining('Windows'), findsNothing);
        }
        // A finished install never holds the window.
        expect(
          await tester.binding.handleRequestAppExit(),
          AppExitResponse.exit,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        state.dispose();
      });
    }
  }

  for (final mode in [
    'complete',
    'failed',
    'install-failed',
    'transport-eof',
    'pending-export',
    'leftover-failed',
  ]) {
    testWidgets('report $mode: the leftover note and the outcome', (
      tester,
    ) async {
      final state = fullState(mode == 'complete' ? 'en' : 'tr');
      final report = v2.fixture();
      if (mode == 'failed') {
        report['logStatus'] = 'failed';
        report['logError'] = 'LOG_WRITE_FAILED';
      }
      final successful = !const [
        'install-failed',
        'transport-eof',
      ].contains(mode);
      if (mode == 'leftover-failed') {
        report['boot']['leftoverCleanup'] = 'failed';
      }
      if (mode == 'install-failed') {
        report['terminalStatus'] = 'failed';
        report['primaryError'] = 'STAGE_5_FAILED';
      }
      final process = f.FakeHelperProcess(
        f.messages([
          progress(9, 'install_stage_cleanup')..['progress'] = 1.0,
          v2.report(report),
          if (mode != 'transport-eof') v2.terminal(ok: successful),
        ]),
        status: successful ? 0 : 8,
      );
      final pending = Completer<InstallLogExportResult>();
      var exported = false;
      await pump(
        tester,
        state,
        process,
        exported: () => exported = true,
        pending: mode == 'pending-export' ? pending.future : null,
      );
      await settle(tester, () => exported);
      expect(jsonDecode(process.sent)['uiLanguage'], state.selectedLanguage);
      expect(
        find.text(state.t(successful ? 'done_title' : 'install_failed_title')),
        findsOneWidget,
      );
      expect(
        find.text(state.t('install_leftover_cleanup_failed')),
        mode == 'leftover-failed' ? findsOneWidget : findsNothing,
      );
      // A full-disk install has no shrink or chkdsk note.
      expect(note(), mode == 'leftover-failed' ? findsOne : findsNothing);
      if (mode == 'pending-export') {
        // Reboot waits for the session export.
        final runner = CommandRunner.instance as FakeCommandRunner;
        // The button grows out of its dot last; wait for the whole finale,
        // so that only the pending export is what holds the reboot back.
        await tester.pump(const Duration(seconds: 3));
        await tester.tap(find.byKey(const ValueKey('install-action')));
        await tester.pump();
        expect(
          runner.commandLog.map((c) => c.command),
          isNot(contains('systemctl')),
        );
        pending.complete(
          const InstallLogExportResult(success: false, error: 'EXPORT_FAILED'),
        );
        await tester.pump();
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('install-action')));
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          runner.commandLog.map((c) => '${c.command} ${c.args.join(' ')}'),
          contains('systemctl reboot'),
        );
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });
  }
}
