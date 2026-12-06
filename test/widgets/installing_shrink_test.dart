import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/screens/installing_screen.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import '../services/helper_client_test.dart' as f;
import '../services/helper_v2_test.dart' as v2;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  ShrinkInstallationPlan plan() {
    final v =
        jsonDecode(File('test/fixtures/shrink_plan_v1.json').readAsStringSync())
            as Map<String, dynamic>;
    return ShrinkInstallationPlan.fromHelper(
      v['plan'],
      GptDiskSnapshot.fromJson(v['snapshot']),
    );
  }

  InstallerState confirmed(ShrinkInstallationPlan p) {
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

  Future<void> pump(
    WidgetTester tester,
    InstallerState state,
    f.FakeHelperProcess process,
    void Function() exported,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: InstallingScreen(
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
                    return const InstallLogExportResult(success: false);
                  },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Map<String, dynamic> progress(int stage, String key) => {
    'protocolVersion': 2,
    'type': 'progress',
    'stage': stage,
    'progress': stage / 10,
    'messageKey': key,
  };

  testWidgets(
    'window close is refused while the shrink stage runs; chkdsk note after',
    (tester) async {
      final p = plan();
      final state = confirmed(p);
      final stream = StreamController<List<int>>();
      final process = f.FakeHelperProcess(stream.stream);
      var exported = false;
      await pump(tester, state, process, () => exported = true);
      void send(Map<String, dynamic> value) =>
          stream.add(utf8.encode('${jsonEncode(value)}\n'));
      final sent = jsonDecode(process.sent);
      expect(sent['operation'], 'install-shrink');
      expect(sent['confirmedPlan'], p.json);

      send(progress(1, 'install_stage_disk_preparation'));
      await tester.pump();
      await tester.pump();
      expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);

      send(progress(2, 'install_stage_partitioning'));
      await tester.pump();
      await tester.pump();
      expect(
        await tester.binding.handleRequestAppExit(),
        AppExitResponse.cancel,
      );
      expect(find.text(state.t('shrink_do_not_power_off')), findsWidgets);

      send(progress(3, 'install_stage_formatting'));
      await tester.pump();
      await tester.pump();
      expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);
      expect(find.text(state.t('shrink_do_not_power_off')), findsNothing);

      send(v2.report(v2.fixture()));
      send({
        ...f.result('install-shrink', {'installed': true}),
        'protocolVersion': 2,
      });
      await stream.close();
      for (var i = 0; i < 30 && !exported; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(seconds: 1));
      expect(exported, isTrue);
      expect(find.text(state.t('install_badge_success')), findsOneWidget);
      expect(find.text(state.t('shrink_chkdsk_note')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );

  const shrinkTexts = {
    'SHRINK_REFUSED': 'shrink_refused_windows_unchanged',
    'SHRINK_INCOMPLETE': 'shrink_incomplete_table_unchanged',
    'SHRINK_TABLE_FAILED': 'shrink_incomplete_table_entry',
  };
  for (final primary in [...shrinkTexts.keys, 'STAGE_2_FAILED']) {
    testWidgets('a $primary install ends with the matching message', (
      tester,
    ) async {
      final state = confirmed(plan());
      final report = v2.fixture()
        ..['terminalStatus'] = 'failed'
        ..['primaryError'] = primary
        ..['failedStage'] = 2
        ..['lastSuccessfulStage'] = 1;
      final process = f.FakeHelperProcess(
        f.messages([
          progress(2, 'install_stage_partitioning'),
          v2.report(report),
          {
            'protocolVersion': 2,
            'type': 'result',
            'operation': 'install-shrink',
            'ok': false,
            'error': {'code': 'INSTALL_FAILED', 'message': 'failure'},
          },
        ]),
        status: 8,
      );
      var exported = false;
      await pump(tester, state, process, () => exported = true);
      for (var i = 0; i < 30 && !exported; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(seconds: 1));
      expect(exported, isTrue);
      expect(find.text(state.t('install_badge_failure')), findsOneWidget);
      // Exactly the text of this failure, never another shrink text.
      for (final entry in shrinkTexts.entries) {
        expect(
          find.text(state.t(entry.value)),
          entry.key == primary ? findsOneWidget : findsNothing,
        );
      }
      // A finished install never holds the window.
      expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });
  }
}
