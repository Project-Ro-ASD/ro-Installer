import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/free_space_installation_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_selection.dart';
import 'package:ro_installer/models/manual_v2_validation.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/install_run_controller.dart';
import 'package:ro_installer/ui/install/install_lines.dart';

import '../services/helper_client_test.dart' as f;
import '../services/helper_v2_test.dart' as v2;

Map<String, dynamic> _json(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  const fingerprint =
      'abababababababababababababababababababababababababababababababab';

  ShrinkInstallationPlan shrinkPlan() {
    final v = _json('test/fixtures/shrink_plan_v1.json');
    return ShrinkInstallationPlan.fromHelper(
      v['plan'],
      GptDiskSnapshot.fromJson(v['snapshot']),
    );
  }

  ReplaceInstallationPlan replacePlan() {
    final v = _json('test/fixtures/replace_plan_v1.json');
    return ReplaceInstallationPlan.fromHelper(
      v['plan'],
      GptDiskSnapshot.fromJson(v['snapshot']),
    );
  }

  FreeSpaceInstallationPlan freePlan() {
    final snapshot = GptDiskSnapshot.fromJson(
      _json('test/fixtures/gpt_probe_snapshot_v1.json'),
    );
    return FreeSpaceInstallationPlan.build(
      snapshot,
      snapshot.freeExtents.first,
    );
  }

  ManualV2Selection manualSelection() {
    final plan = ManualPlanV2.fromJson(
      _json('test/fixtures/manual_installation_plan_v2.json'),
    );
    return ManualV2Selection(plan)
      ..validation = ManualV2Validation.fromHelper(
        plan.intentJson,
        const [],
        plan,
        eraseSystems: false,
      );
  }

  /// A fully confirmed state for [method]; [confirm] false leaves the plan
  /// selected but unconfirmed.
  InstallerState confirmed(String method, {bool confirm = true}) {
    // Turkish: the English helper_error text contains "authorization", which
    // the log redactor masks together with the error code.
    final state = InstallerState(translations: catalog)
      ..selectedLanguage = 'tr';
    switch (method) {
      case 'full':
        state
          ..selectedDisk = '/dev/vda'
          ..confirmedDevice = f.identity;
        if (confirm) {
          expect(
            state.confirmPlan(
              ApprovedFullDiskPlan(f.identity),
              state.diskSelectionRevision,
            ),
            isTrue,
          );
        }
      case 'free_space':
        final p = freePlan();
        state.updateDiskParams(p.snapshot.device.path, 'btrfs', 'free_space');
        expect(state.selectFreeSpacePlan(p), isTrue);
        if (confirm) {
          expect(
            state.confirmFreeSpacePlan(p, state.diskSelectionRevision),
            isTrue,
          );
        }
      case 'manual':
        final p = manualSelection();
        state.updateDiskParams(p.plan.snapshot.device.path, 'btrfs', 'manual');
        expect(state.selectManualV2(p), isTrue);
        if (confirm) {
          expect(
            state.confirmManualV2(p, state.diskSelectionRevision),
            isTrue,
          );
        }
      case 'replace':
        final p = replacePlan();
        state.updateDiskParams(p.snapshot.device.path, 'btrfs', 'replace');
        expect(state.selectReplacePlan(p), isTrue);
        if (confirm) {
          expect(
            state.confirmReplacePlan(p, state.diskSelectionRevision),
            isTrue,
          );
        }
      case 'shrink':
        final p = shrinkPlan();
        state.updateDiskParams(p.snapshot.device.path, 'btrfs', 'shrink');
        expect(state.selectShrinkPlan(p), isTrue);
        if (confirm) {
          expect(
            state.confirmShrinkPlan(p, state.diskSelectionRevision),
            isTrue,
          );
        }
    }
    expect(state.partitionMethod, method);
    state.confirmedSystemsFingerprint = fingerprint;
    return state;
  }

  final starts = <int>[0];
  late List<bool> exports;

  InstallRunController controller(
    InstallerState state, {
    int protocolVersion = 2,
    f.FakeHelperProcess? process,
  }) {
    starts[0] = 0;
    exports = [];
    return InstallRunController(
      state: state,
      helperClient: HelperClient(
        protocolVersion: protocolVersion,
        start: (_, _) async {
          starts[0]++;
          return process ?? f.FakeHelperProcess(f.messages([v2.terminal()]));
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
            exports.add(success);
            return const InstallLogExportResult(success: false);
          },
    );
  }

  Future<void> finish(WidgetTester tester, InstallRunController c) async {
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 50 && exports.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump();
  }

  Future<void> expectRefused(
    WidgetTester tester,
    InstallerState state, {
    int protocolVersion = 2,
  }) async {
    final c = controller(state, protocolVersion: protocolVersion);
    unawaited(c.start());
    await finish(tester, c);
    expect(starts[0], 0, reason: 'no helper call');
    expect(exports, [false]);
    expect(c.terminal, InstallationTerminalState.failed);
    expect(c.statusKey, 'install_failed_log_hint');
    expect(
      c.technicalLogs,
      contains('${state.t('helper_error')} (MISSING_CONFIRMATION)'),
    );
    expect(c.exporting, isFalse);
    c.dispose();
    state.dispose();
  }

  group('each guard throws MISSING_CONFIRMATION without a helper call', () {
    testWidgets('full: identity-only confirmation on protocol 2', (t) async {
      await expectRefused(t, confirmed('full', confirm: false));
    });
    testWidgets('full: no confirmed systems fingerprint', (t) async {
      final state = confirmed('full')..confirmedSystemsFingerprint = null;
      await expectRefused(t, state);
    });
    testWidgets('full: identity path differs from the selected disk', (
      t,
    ) async {
      final state = confirmed('full')..selectedDisk = '/dev/vdb';
      await expectRefused(t, state);
    });
    testWidgets('full: unknown partition method', (t) async {
      final state = confirmed('full')..partitionMethod = 'everything';
      await expectRefused(t, state);
    });
    testWidgets('full: file system is not btrfs', (t) async {
      final state = confirmed('full')..fileSystem = 'ext4';
      await expectRefused(t, state);
    });
    for (final method in ['free_space', 'manual', 'replace', 'shrink']) {
      testWidgets('$method: protocol 1 helper', (t) async {
        await expectRefused(t, confirmed(method), protocolVersion: 1);
      });
      testWidgets('$method: plan selected but not confirmed', (t) async {
        await expectRefused(t, confirmed(method, confirm: false));
      });
      testWidgets('$method: no confirmed systems fingerprint', (t) async {
        final state = confirmed(method)..confirmedSystemsFingerprint = null;
        await expectRefused(t, state);
      });
    }
  });

  Map<String, dynamic> progress(int stage, String key) => {
    'protocolVersion': 2,
    'type': 'progress',
    'stage': stage,
    'progress': stage / 10,
    'messageKey': key,
  };

  testWidgets('progress/stage/copy/report flow through', (tester) async {
    final p = shrinkPlan();
    final state = confirmed('shrink');
    final stream = StreamController<List<int>>();
    final process = f.FakeHelperProcess(stream.stream);
    final c = controller(state, process: process);
    var notified = 0;
    c.addListener(() => notified++);
    unawaited(c.start());
    expect(c.statusKey, 'install_progress_initial');
    expect(c.terminal, InstallationTerminalState.running);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(state.installationActive, isTrue);
    void send(Map<String, dynamic> value) =>
        stream.add(utf8.encode('${jsonEncode(value)}\n'));
    final sent = jsonDecode(process.sent);
    expect(sent['operation'], 'install-shrink');
    expect(sent['confirmedPlan'], p.json);
    expect(sent['confirmedSystemsFingerprint'], fingerprint);

    send(progress(2, 'install_stage_partitioning'));
    await tester.pump();
    await tester.pump();
    expect(c.shrinkRunning, isTrue);
    expect(c.stage, 2);
    expect(c.progress, closeTo(0.2, 1e-9));
    expect(c.statusKey, 'install_stage_partitioning');
    expect(c.statusText, state.t('install_stage_partitioning'));
    expect(c.statusHistory.last, state.t('install_stage_partitioning'));

    send(progress(5, 'install_stage_file_copy'));
    const copy = CopyProgress(
      phase: 'main',
      bytesProcessed: 4096,
      bytesPerSecond: 1024,
      etaSeconds: 12,
    );
    send(copy.toJson(version: 2));
    await tester.pump();
    await tester.pump();
    expect(c.shrinkRunning, isFalse);
    expect(c.stage, 5);
    expect(c.copy?.bytesProcessed, 4096);
    await tester.pump(const Duration(seconds: 3));
    expect(c.copy, isNull, reason: 'copy measurement expires after 3 s');
    send(copy.toJson(version: 2));
    await tester.pump();
    await tester.pump();
    expect(c.copy, isNotNull);
    send(progress(6, 'install_stage_target_finalization'));
    await tester.pump();
    await tester.pump();
    expect(c.copy, isNull, reason: 'a later stage clears the measurement');

    send(v2.report(v2.fixture()));
    send({
      ...f.result('install-shrink', {'installed': true}),
      'protocolVersion': 2,
    });
    await stream.close();
    await finish(tester, c);
    expect(exports, [true]);
    expect(c.terminal, InstallationTerminalState.succeeded);
    expect(c.progress, 1.0);
    expect(c.report, isNotNull);
    expect(c.reportStatus, 'available');
    expect(c.statusKey, 'install_ready_reboot_status');
    expect(c.exporting, isFalse);
    expect(notified, greaterThan(0));
    c.dispose();
    state.dispose();
  });

  testWidgets('DEVICE_CHANGED sets systemsChanged', (tester) async {
    final state = confirmed('shrink');
    final c = controller(
      state,
      process: f.FakeHelperProcess(
        f.messages([
          {
            'protocolVersion': 2,
            'type': 'result',
            'operation': 'install-shrink',
            'ok': false,
            'error': {'code': 'DEVICE_CHANGED', 'message': 'changed'},
          },
        ]),
        status: 8,
      ),
    );
    unawaited(c.start());
    await finish(tester, c);
    expect(starts[0], 1);
    expect(c.systemsChanged, isTrue);
    expect(c.terminal, InstallationTerminalState.failed);
    expect(
      c.technicalLogs,
      contains('${state.t('systems_changed')} (DEVICE_CHANGED)'),
    );
    c.dispose();
    state.dispose();
  });

  testWidgets('failure-detail is stored and requested', (tester) async {
    final state = confirmed('shrink');
    final process = f.FakeHelperProcess(
      f.messages([
        {
          'protocolVersion': 2,
          'type': 'failure-detail',
          'untouched': true,
          'tool': 'sfdisk',
          'stage': 3,
          'lines': ['boom'],
        },
        {
          'protocolVersion': 2,
          'type': 'result',
          'operation': 'install-shrink',
          'ok': false,
          'error': {'code': 'INSTALL_FAILED', 'message': 'failed'},
        },
      ]),
      status: 1,
    );
    final c = controller(state, process: process);
    expect(c.failure, isNull);
    unawaited(c.start());
    await finish(tester, c);
    expect(jsonDecode(process.sent)['includeFailureTail'], true);
    expect(c.failure?.untouched, isTrue);
    expect(c.failure?.tool, 'sfdisk');
    expect(c.failure?.lines, ['boom']);
    c.dispose();
    state.dispose();
  });

  testWidgets('start twice runs once', (tester) async {
    final state = confirmed('full');
    final c = controller(state);
    final first = c.start();
    final second = c.start();
    await finish(tester, c);
    await first;
    await second;
    expect(starts[0], 1);
    expect(exports, [true]);
    expect(
      c.statusHistory.where((s) => s == state.t('install_progress_initial')),
      hasLength(1),
    );
    c.dispose();
    state.dispose();
  });

  testWidgets('dispose during install drops later updates', (tester) async {
    final state = confirmed('shrink');
    final stream = StreamController<List<int>>();
    final c = controller(state, process: f.FakeHelperProcess(stream.stream));
    unawaited(c.start());
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(starts[0], 1);
    c.dispose();
    void send(Map<String, dynamic> value) =>
        stream.add(utf8.encode('${jsonEncode(value)}\n'));
    // Any notifyListeners after dispose would throw.
    send(progress(2, 'install_stage_partitioning'));
    send(
      const CopyProgress(
        phase: 'main',
        bytesProcessed: 1,
        bytesPerSecond: 1,
        etaSeconds: 1,
      ).toJson(version: 2),
    );
    send({
      ...f.result('install-shrink', {'installed': true}),
      'protocolVersion': 2,
    });
    await stream.close();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(c.progress, 0.0);
    expect(c.shrinkRunning, isFalse);
    expect(c.terminal, InstallationTerminalState.running);
    expect(exports, isEmpty, reason: 'old screen returned before export');
    expect(tester.takeException(), isNull);
    state.dispose();
  });

  testWidgets('records stage and copy events', (tester) async {
    final state = confirmed('full');
    final process = f.FakeHelperProcess(
      f.messages([
        {
          'protocolVersion': 2,
          'type': 'progress',
          'stage': 1,
          'progress': 0.1,
          'messageKey': 'install_stage_disk_preparation',
        },
        {
          'protocolVersion': 2,
          'type': 'progress',
          'stage': 5,
          'progress': 0.5,
          'messageKey': 'install_stage_file_copy',
        },
        const CopyProgress(
          phase: 'main',
          bytesProcessed: 1000,
        ).toJson(version: 2),
        const CopyProgress(
          phase: 'main',
          bytesProcessed: 2000,
        ).toJson(version: 2),
        v2.terminal(),
      ]),
    );
    final c = controller(state, process: process);
    expect(c.events, isEmpty);
    unawaited(c.start());
    await finish(tester, c);
    expect(c.terminal, InstallationTerminalState.succeeded);
    final events = c.events;
    expect(events[0], isA<StageStarted>().having((e) => e.stage, 's', 1));
    expect(events[1], isA<StageDone>().having((e) => e.stage, 's', 1));
    expect(events[2], isA<StageStarted>().having((e) => e.stage, 's', 5));
    // A run of copy measurements keeps the latest one.
    expect(events, hasLength(4));
    expect(
      events[3],
      isA<Copy>().having((e) => e.progress.bytesProcessed, 'bytes', 2000),
    );
    c.dispose();
    state.dispose();
  });

  // Final review I4: in English the helper_error text contains
  // "authorization", and the redactor masks the rest of that line with the
  // code. The code is therefore logged first, on its own line.
  test('every helper error code survives the log redactor on its own line', () {
    for (final code in {
      ...helperErrorCodes,
      'AUTH_CANCELLED',
      'AUTH_DENIED',
      'HELPER_FAILED',
      'MISSING_CONFIRMATION',
      'PKEXEC_UNAVAILABLE',
      'PROTOCOL_ERROR',
      'TIMEOUT',
      'TRANSPORT_ERROR',
      'OUTPUT_LIMIT',
    }) {
      expect(
        SecretRedactor.redactText('[HELPER] code=$code'),
        '[HELPER] code=$code',
      );
    }
  });

  for (final language in ['en', 'tr']) {
    testWidgets('$language: the helper error code is in the technical log', (
      tester,
    ) async {
      final state = confirmed('full', confirm: false)
        ..selectedLanguage = language;
      final c = controller(state);
      unawaited(c.start());
      await finish(tester, c);
      expect(starts[0], 0);
      final code = c.technicalLogs.indexOf(
        '[HELPER] code=MISSING_CONFIRMATION',
      );
      expect(code, isNot(-1));
      // The translated line still follows it (masked or not).
      expect(
        c.technicalLogs[code + 1],
        SecretRedactor.redactText(
          '${state.t('helper_error')} (MISSING_CONFIRMATION)',
        ),
      );
      if (language == 'en') {
        expect(
          c.technicalLogs[code + 1],
          isNot(contains('MISSING_CONFIRMATION')),
        );
      }
      c.dispose();
      state.dispose();
    });
  }
}
