import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/services/session_report.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/motion_policy.dart';
import 'package:ro_installer/ui/shell/stage_progress.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';
import 'package:ro_installer/ui/steps/done_step.dart';
import 'package:ro_installer/ui/steps/install_step.dart';
import 'package:ro_installer/widgets/installer_layout.dart';

import 'methods/harness.dart';

/// A client whose install is the test's to finish.
class _Client extends MethodClient {
  int installs = 0;
  Completer<void> done = Completer();
  bool fail = false;

  @override
  Future<void> installWithReport(
    DeviceIdentity identity,
    void Function(double, String) onProgress, {
    void Function(SessionReport? report, String status)? onReport,
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(FailureDetail)? onFailureDetail,
    ApprovedFullDiskPlan? confirmedPlan,
    String? systemsFingerprint,
  }) async {
    installs++;
    await done.future;
    if (fail) throw const HelperException('INSTALL_FAILED');
  }
}

Future<InstallLogExportResult> _noExport({
  required DateTime startedAt,
  required DateTime finishedAt,
  required bool success,
  required String finalStatus,
  required List<String> statusHistory,
  required List<String> technicalLogs,
  required Map<String, dynamic> installContext,
}) async => const InstallLogExportResult(success: false);

class _Router extends StatelessWidget {
  const _Router(this.client, this.disks);
  final _Client client;
  final DiskService disks;
  @override
  Widget build(BuildContext context) {
    final state = context.watch<InstallerState>();
    final child = switch (state.steps[state.currentStep]) {
      'Disk' => DiskStep(diskService: disks, helperClient: client),
      'Install' => InstallStep(helperClient: client, exportSession: _noExport),
      _ => const SizedBox(),
    };
    return InstallerLayout(child: child);
  }
}

Future<InstallerState> _host(
  WidgetTester t,
  _Client client, {
  bool reduced = false,
}) async {
  final catalog = await t.runAsync(InstallerTranslationCatalog.loadBundled);
  final runner = oneDiskRunner(size: 64 * gib);
  CommandRunner.setInstance(runner);
  addTearDown(CommandRunner.resetInstance);
  final state = InstallerState(translations: catalog!)..selectedLanguage = 'en';
  state.nextStep();
  final within = StageWithin();
  addTearDown(within.dispose);
  t.view.physicalSize = const Size(1600, 1000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: MotionScope(
        policy: MotionPolicy(
          environment: {if (reduced) 'RO_INSTALLER_REDUCED_MOTION': '1'},
        ),
        child: StageWithinScope(
          within: within,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: _Router(client, DiskService(commandRunner: runner)),
          ),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return state;
}

Future<void> _toSummary(WidgetTester t) async {
  await chooseMethod(t, 'full');
  final check = find.byKey(const ValueKey('summary-erase-check'));
  await t.tap(check);
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'summary-action morphs to a spinner, then InstallStep, <=600 ms',
    (t) async {
      final client = _Client()..probeAnswer = Completer();
      final state = await _host(t, client);
      await _toSummary(t);
      expect(find.byType(InstallStep), findsNothing);
      await t.tap(summaryAction);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('morph-spinner')), findsOneWidget);
      expect(find.byType(InstallStep), findsNothing);
      // The confirmation answers: from now on the visible change is <=600 ms.
      client.probeAnswer!.complete(client.identity);
      await t.pump();
      expect(state.currentStep, 2);
      await t.pump(const Duration(milliseconds: 600));
      expect(find.byType(InstallStep), findsOneWidget);
      expect(find.byType(DiskStep), findsNothing);
      expect(summaryAction, findsNothing);
      // Leave the run unfinished; the controller's timers are the app's.
      client.done.complete();
      await t.pump(const Duration(seconds: 2));
      // The finish screen's ambient lights never stop: no pumpAndSettle.
      await t.pump(const Duration(seconds: 4));
    },
  );

  testWidgets('tap and Enter during the morph do nothing extra', (t) async {
    final client = _Client()..probeAnswer = Completer();
    final state = await _host(t, client);
    await _toSummary(t);
    await t.tap(summaryAction);
    await t.pump(const Duration(milliseconds: 50));
    await t.tap(summaryAction, warnIfMissed: false);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump(const Duration(milliseconds: 200));
    client.probeAnswer!.complete(client.identity);
    await t.pump();
    // Taps while the screens swap.
    for (var i = 0; i < 6; i++) {
      if (summaryAction.evaluate().isNotEmpty) {
        await t.tap(summaryAction, warnIfMissed: false);
      }
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pump(const Duration(seconds: 3));
    expect(client.probePaths, ['/dev/vda'], reason: 'one confirmation');
    expect(state.currentStep, 2, reason: 'one step forward');
    expect(client.installs, 1, reason: 'one install start');
    client.done.complete();
    await t.pump(const Duration(seconds: 2));
    // The finish screen's ambient lights never stop: no pumpAndSettle.
    await t.pump(const Duration(seconds: 4));
  });

  testWidgets('reduced motion: 150 ms fade, no spinning arc', (t) async {
    final client = _Client()..probeAnswer = Completer();
    await _host(t, client, reduced: true);
    await _toSummary(t);
    await t.tap(summaryAction);
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));
    final spinner = t.widget<CircularProgressIndicator>(
      find.descendant(
        of: find.byKey(const ValueKey('morph-spinner')),
        matching: find.byType(CircularProgressIndicator),
      ),
    );
    expect(spinner.value, isNotNull, reason: 'a still arc');
    client.probeAnswer!.complete(client.identity);
    await t.pump();
    await t.pump(const Duration(milliseconds: 160));
    expect(find.byType(InstallStep), findsOneWidget);
    expect(find.byType(DiskStep), findsNothing, reason: '150 ms is enough');
    // The incoming screen does not slide: it only fades.
    expect(
      find.descendant(
        of: find.byType(AnimatedSwitcher),
        matching: find.byType(SlideTransition),
      ),
      findsNothing,
    );
    client.done.complete();
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
  });

  for (final fail in [false, true]) {
    testWidgets('no ticker runs after the install ended (fail: $fail)', (
      t,
    ) async {
      final client = _Client()
        ..probeAnswer = Completer()
        ..fail = fail;
      // The finish screen's ambient lights move on purpose; with reduced
      // motion (the policy the lights obey) nothing may tick once it ended.
      await _host(t, client, reduced: !fail);
      await _toSummary(t);
      await t.tap(summaryAction);
      await t.pump();
      client.probeAnswer!.complete(client.identity);
      await t.pump();
      await t.pump(const Duration(seconds: 2));
      expect(client.installs, 1);
      client.done.complete();
      await t.pump(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle(const Duration(milliseconds: 100));
      expect(t.binding.hasScheduledFrame, isFalse);
      expect(SchedulerBinding.instance.transientCallbackCount, 0);
    });
  }

  testWidgets('with normal motion only the finish screen ticks, and it ends', (
    t,
  ) async {
    final client = _Client()..probeAnswer = Completer();
    await _host(t, client);
    await _toSummary(t);
    await t.tap(summaryAction);
    await t.pump();
    client.probeAnswer!.complete(client.identity);
    await t.pump();
    await t.pump(const Duration(seconds: 2));
    client.done.complete();
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 4));
    // The ambient lights are the finish screen's own ticker.
    expect(find.byType(DoneView), findsOneWidget);
    expect(t.hasRunningAnimations, isTrue);
    // Without it nothing else runs.
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
    expect(t.binding.hasScheduledFrame, isFalse);
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
  });
}
