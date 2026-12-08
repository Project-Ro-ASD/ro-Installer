import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/ui/steps/install_step.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/format.dart';
import '../services/helper_client_test.dart' as f;
import '../services/helper_v2_test.dart' as v2;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  testWidgets(
    'production v2 refuses identity-only confirmation before helper starts',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = InstallerState(translations: catalog)
        ..selectedDisk = '/dev/vda'
        ..confirmedDevice = f.identity;
      var starts = 0;
      var exported = false;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: InstallStep(
                helperClient: HelperClient(
                  protocolVersion: 2,
                  start: (_, _) async {
                    starts++;
                    return f.FakeHelperProcess(f.messages([v2.terminal()]));
                  },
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
                      exported = true;
                      expect(success, false);
                      return const InstallLogExportResult(success: false);
                    },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(starts, 0);
      expect(exported, true);
      expect(find.text(state.t('install_failed_title')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'live copy measurement expires, clears by stage and never marks success',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = InstallerState(translations: catalog)
        ..selectedDisk = '/dev/vda'
        ..confirmedDevice = f.identity
        ..selectedLanguage = 'en';
      state.confirmPlan(
        ApprovedFullDiskPlan(f.identity),
        state.diskSelectionRevision,
      );
      state.confirmedSystemsFingerprint = 'ab' * 32;
      final stream = StreamController<List<int>>();
      final process = f.FakeHelperProcess(stream.stream);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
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
                    }) async => const InstallLogExportResult(
                      success: false,
                      error: 'fixture',
                    ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      void send(Map<String, dynamic> value) =>
          stream.add(utf8.encode('${jsonEncode(value)}\n'));
      send({
        'protocolVersion': 2,
        'type': 'progress',
        'stage': 5,
        'progress': 0.42,
        'messageKey': 'install_stage_file_copy',
      });
      const value = CopyProgress(
        phase: 'main',
        bytesProcessed: 4096,
        bytesPerSecond: 1024,
        etaSeconds: 12,
      );
      send(value.toJson(version: 2));
      await tester.pump();
      await tester.pump();
      expect(find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.key == const ValueKey('install-job') &&
              (w.data ?? '').contains(formatGb(4096)),
        ), findsOneWidget);
      expect(find.textContaining('~0:12'), findsOneWidget);
      expect(find.text(state.t('install_step_title')), findsOneWidget);
      expect(jsonDecode(process.sent)['includeCopyProgress'], true);
      await tester.pump(const Duration(seconds: 3));
      expect(find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.key == const ValueKey('install-job') &&
              (w.data ?? '').contains(formatGb(4096)),
        ), findsNothing);
      send(value.toJson(version: 2));
      await tester.pump();
      await tester.pump();
      expect(find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.key == const ValueKey('install-job') &&
              (w.data ?? '').contains(formatGb(4096)),
        ), findsOneWidget);
      send({
        'protocolVersion': 2,
        'type': 'progress',
        'stage': 6,
        'progress': 0.6,
        'messageKey': 'install_stage_target_finalization',
      });
      await tester.pump();
      await tester.pump();
      expect(find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.key == const ValueKey('install-job') &&
              (w.data ?? '').contains(formatGb(4096)),
        ), findsNothing);
      send(v2.terminal());
      await stream.close();
      for (
        var i = 0;
        i < 20 &&
            find.text(state.t('done_title')).evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(
        find.text(state.t('done_title')),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((v) => v.data)
            .join(' | '),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  for (final mode in [
    'complete',
    'failed',
    'unavailable',
    'truncated',
    'invalid',
    'missing',
    'install-failed',
    'transport-eof',
    'pending-export',
    'leftover-failed',
  ]) {
    testWidgets('GUI safe report and independent terminal $mode', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = InstallerState(translations: catalog)
        ..selectedDisk = '/dev/vda'
        ..selectedLanguage = mode == 'complete' ? 'en' : 'tr'
        ..confirmedDevice = f.identity;
      state.confirmPlan(
        ApprovedFullDiskPlan(f.identity),
        state.diskSelectionRevision,
      );
      state.confirmedSystemsFingerprint = 'ab' * 32;
      final report = v2.fixture();
      if (const ['failed', 'unavailable', 'truncated'].contains(mode)) {
        report['logStatus'] = mode;
        report['logError'] = mode == 'truncated'
            ? 'LOG_LIMIT'
            : 'LOG_WRITE_FAILED';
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
          {
            'protocolVersion': 2,
            'type': 'progress',
            'stage': 9,
            'progress': 1.0,
            'messageKey': 'install_stage_cleanup',
          },
          if (mode != 'missing')
            v2.report(
              mode == 'invalid' ? {'stdout': 'SECRET_SENTINEL'} : report,
            ),
          if (mode != 'transport-eof') v2.terminal(ok: successful),
        ]),
        status: successful ? 0 : 8,
      );
      final pending = Completer<InstallLogExportResult>();
      var exported = false;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: InstallStep(
                helperClient: HelperClient(
                  protocolVersion: 2,
                  start: (_, args) async {
                    expect(args.last, '--protocol=2');
                    return process;
                  },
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
                      exported = true;
                      expect(success, successful);
                      expect(
                        technicalLogs.join('\n'),
                        isNot(contains('SECRET_SENTINEL')),
                      );
                      if (const [
                        'invalid',
                        'missing',
                        'transport-eof',
                      ].contains(mode)) {
                        expect(
                          installContext.containsKey('sessionReport'),
                          isFalse,
                        );
                        expect(
                          installContext['reportStatus'],
                          mode == 'invalid' ? 'invalid' : 'unavailable',
                        );
                      } else {
                        expect(
                          installContext['sessionReport']['schemaVersion'],
                          1,
                        );
                        expect(
                          installContext['sessionReport']['sessionId'],
                          '1' * 32,
                        );
                        if (const [
                          'failed',
                          'unavailable',
                          'truncated',
                        ].contains(mode)) {
                          expect(
                            technicalLogs,
                            contains(
                              state.t('install_backend_record_incomplete'),
                            ),
                          );
                        }
                      }
                      if (mode == 'pending-export') return pending.future;
                      return const InstallLogExportResult(
                        success: false,
                        error: 'EXPORT_FAILED',
                      );
                    },
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      for (var i = 0; i < 30 && !exported; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump(const Duration(seconds: 1));
      expect(exported, isTrue);
      expect(jsonDecode(process.sent)['uiLanguage'], state.selectedLanguage);
      expect(
        find.text(
          state.t(
            successful ? 'done_title' : 'install_failed_title',
          ),
        ),
        findsOneWidget,
      );
      expect(
        find.text(state.t('install_leftover_cleanup_failed')),
        mode == 'leftover-failed' ? findsOneWidget : findsNothing,
      );
      if (mode == 'pending-export') {
        final button = find.byKey(const ValueKey('install-action'));
        expect(tester.widget<RoMorphButton>(button).onPressed, isNull);
        pending.complete(
          const InstallLogExportResult(success: false, error: 'EXPORT_FAILED'),
        );
        await tester.pump();
        expect(tester.widget<RoMorphButton>(button).onPressed, isNotNull);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });
  }

  testWidgets('a confirmed replace plan installs through install-replace', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final f0 =
        jsonDecode(
              File('test/fixtures/replace_plan_v1.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final plan = ReplaceInstallationPlan.fromHelper(
      f0['plan'],
      GptDiskSnapshot.fromJson(f0['snapshot']),
    );
    final state = InstallerState(translations: catalog)
      ..selectedDisk = '/dev/vda';
    state.updatePartitionMethod('replace');
    expect(state.partitionMethod, 'replace');
    expect(state.selectReplacePlan(plan), isTrue);
    expect(state.confirmReplacePlan(plan, state.diskSelectionRevision), isTrue);
    state.confirmedSystemsFingerprint = 'ab' * 32;
    final process = f.FakeHelperProcess(
      f.messages([
        v2.report(v2.fixture()),
        {
          ...f.result('install-replace', {'installed': true}),
          'protocolVersion': 2,
        },
      ]),
    );
    var exported = false;
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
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
                    exported = true;
                    expect(success, isTrue);
                    return const InstallLogExportResult(success: false);
                  },
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 30 && !exported; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(exported, isTrue);
    final sent = jsonDecode(process.sent);
    expect(sent['operation'], 'install-replace');
    expect(sent['confirmedPlan'], plan.json);
    expect(sent['confirmedSystemsFingerprint'], 'ab' * 32);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
}
