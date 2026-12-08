import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_validation.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/controls/morph_checkbox.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/methods/layout_ring.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';

import 'harness.dart';
import 'manual_v2_harness.dart' as v2;
import 'replace_port_test.dart' as rp;
import 'shrink_port_test.dart' as sp;

Finder get action => summaryAction;
Finder get eraseCheck => find.byKey(const ValueKey('summary-erase-check'));
Finder get changedNote => find.byKey(const ValueKey('summary-changed-note'));

bool actionEnabled(WidgetTester t) =>
    t.widget<RoMorphButton>(action).onPressed != null;

DiskFlowController flowOf(WidgetTester t) =>
    (t.state(find.byType(DiskStep)) as dynamic).flow as DiskFlowController;

Future<void> tapKey(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.tap(f);
  await t.pumpAndSettle();
}

/// A full-disk client whose fresh probe agrees with the listing (64 GiB).
Future<InstallerState> fullHost(
  WidgetTester t,
  MethodClient client, {
  Size size = const Size(1600, 1000),
}) async {
  final runner = oneDiskRunner(size: 64 * gib);
  CommandRunner.setInstance(runner);
  return pumpDiskStep(
    t,
    helper: client,
    disks: DiskService(commandRunner: runner),
    size: size,
  );
}

/// Holds the discovery's lsblk read while [hold] is set.
class _HeldListing extends FakeCommandRunner {
  Completer<void>? hold;
  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    final wait = hold;
    if (wait != null && command == 'lsblk') await wait.future;
    return super.run(
      command,
      args,
      isMock: isMock,
      onLog: onLog,
      timeout: timeout,
      stdinText: stdinText,
    );
  }
}

class CountingManual extends v2.V2Probe {
  CountingManual() : super(value: v2.linuxDisk());
  int validations = 0;
  @override
  Future<ManualV2Validation> validateManualPlanV2(
    ManualPlanV2 plan, {
    required String systemsFingerprint,
    bool eraseSystems = false,
  }) {
    validations++;
    return super.validateManualPlanV2(
      plan,
      systemsFingerprint: systemsFingerprint,
      eraseSystems: eraseSystems,
    );
  }
}

/// Manual question on the old-Linux disk, the suggestion applied, the EFI
/// partition formatted when [formatEsp]; Devam not pressed.
Future<InstallerState> manualReady(
  WidgetTester t,
  v2.V2Probe probe, {
  bool formatEsp = false,
  Size size = const Size(1600, 1400),
}) async {
  final state = await v2.showManual(t, probe, viewport: size);
  await v2.fill(t);
  if (formatEsp) await v2.formatEsp(t);
  return state;
}

void main() {
  testWidgets(
    'full disk: action disabled until erase tick; probe then confirmPlan then nextStep',
    (t) async {
      final client = MethodClient();
      final state = await fullHost(t, client);
      await chooseMethod(t, 'full');
      expect(action, findsOneWidget);
      expect(client.probePaths, isEmpty, reason: 'nothing probed yet');
      expect(find.text(state.t('summary_nothing_written')), findsOneWidget);
      expect(actionEnabled(t), isFalse);
      await tapKey(t, eraseCheck);
      expect(actionEnabled(t), isTrue);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(client.probePaths, ['/dev/vda']);
      expect(state.confirmedPlan!.device.json, client.identity.json);
      expect(state.currentStep, 2);
    },
  );

  testWidgets('full disk lists the erased systems above the tick', (t) async {
    final client = MethodClient(
      systems: [
        scanOf([systemJson('windows', 'Windows 11', '/dev/vda')]),
      ],
    );
    final state = await fullHost(t, client);
    await chooseMethod(t, 'full');
    expect(find.text(state.t('systems_erased')), findsOneWidget);
    expect(find.text('Windows 11'), findsOneWidget);
    expectNaturalSize(t, find.text('Windows 11'), 'erased system label');
    expect(
      t.getTopLeft(find.text('Windows 11')).dy,
      lessThan(t.getTopLeft(eraseCheck).dy),
    );
  });

  testWidgets('shrink: backup tick required; confirmShrinkPlan once', (
    t,
  ) async {
    final probe = sp.Probe();
    final state = await pumpDiskStep(
      t,
      helper: probe,
      size: const Size(1600, 1400),
    );
    await chooseMethod(t, 'shrink');
    await tapKey(t, find.byKey(const ValueKey('shrink-row-2')));
    await t.tap(primary);
    await t.pumpAndSettle();
    await t.tap(primary); // plan
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('shrink-backup-check')), findsNothing);
    await t.tap(primary); // to the Summary
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('summary-intro')), findsOneWidget);
    expect(actionEnabled(t), isFalse);
    await tapKey(t, find.byKey(const ValueKey('shrink-backup-check')));
    expect(actionEnabled(t), isTrue);
    await t.tap(action);
    await t.pumpAndSettle();
    expect(
      identical(state.confirmedShrinkPlan, state.selectedShrinkPlan),
      isTrue,
    );
    expect(state.currentStep, 2);
    // Another press after the confirmation does nothing.
    await t.tap(action, warnIfMissed: false);
    await t.pumpAndSettle();
    expect(state.currentStep, 2);
  });

  testWidgets('replace: replace tick required; confirmReplacePlan once', (
    t,
  ) async {
    final probe = rp.Probe();
    final state = await pumpDiskStep(
      t,
      helper: probe,
      size: const Size(1600, 1400),
    );
    await chooseMethod(t, 'replace');
    await tapKey(t, find.byKey(const ValueKey('replace-row-2')));
    expect(find.byKey(const ValueKey('replace-confirm-check')), findsNothing);
    await t.tap(primary);
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('summary-intro')), findsOneWidget);
    expect(actionEnabled(t), isFalse);
    await tapKey(t, find.byKey(const ValueKey('replace-confirm-check')));
    expect(actionEnabled(t), isTrue);
    await t.tap(action);
    await t.pumpAndSettle();
    expect(
      identical(state.confirmedReplacePlan, state.selectedReplacePlan),
      isTrue,
    );
    expect(state.currentStep, 2);
  });

  testWidgets('free space: no tick; one press confirms', (t) async {
    final client = MethodClient()..freeValue = oneGapSnapshot();
    final state = await pumpDiskStep(t, helper: client);
    await chooseMethod(t, 'free_space');
    expect(action, findsOneWidget, reason: 'one gap goes straight to Summary');
    expect(eraseCheck, findsNothing);
    expect(actionEnabled(t), isTrue);
    expect(state.confirmedFreeSpacePlan, isNull);
    await t.tap(action);
    await t.pumpAndSettle();
    expect(
      identical(state.confirmedFreeSpacePlan, state.selectedFreeSpacePlan),
      isTrue,
    );
    expect(state.currentStep, 2);
  });

  testWidgets(
    'manual formatting a kept partition needs erase tick; validateManualPlan called once',
    (t) async {
      final probe = CountingManual();
      final state = await manualReady(t, probe, formatEsp: true);
      final flow = flowOf(t);
      final plan = state.selectedManualV2!;
      expect(
        plan.plan.request.operations.any((o) => o.kind.name == 'format'),
        isTrue,
      );
      expect(probe.validations, 0, reason: 'nothing validated before Devam');
      await t.tap(primary);
      await t.pumpAndSettle();
      expect(action, findsOneWidget);
      expect(probe.validations, 1);
      expect(actionEnabled(t), isFalse);
      await tapKey(t, eraseCheck);
      expect(actionEnabled(t), isTrue);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(probe.validations, 1, reason: 'asked once, on Devam');
      expect(identical(state.confirmedManualV2, plan), isTrue);
      expect(state.currentStep, 2);
      expect(flow.isConfirming, isFalse);
    },
  );

  testWidgets(
    'probe size differs -> declined, no nextStep, summary-changed-note, tick cleared',
    (t) async {
      final client = MethodClient()
        ..identity = DeviceIdentity(
          path: '/dev/vda',
          majorMinor: '252:0',
          size: 65 * gib,
          diskSequence: 11,
        );
      final state = await fullHost(t, client);
      await chooseMethod(t, 'full');
      await tapKey(t, eraseCheck);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(client.probePaths, ['/dev/vda']);
      expect(state.confirmedPlan, isNull);
      expect(state.confirmedDevice, isNull);
      expect(state.currentStep, 1);
      expect(changedNote, findsOneWidget);
      expect(actionEnabled(t), isFalse, reason: 'tick cleared');
      expect(
        t.widget<RoMorphCheckbox>(eraseCheck).value,
        isFalse,
        reason: 'erase tick cleared',
      );
    },
  );

  testWidgets(
    'systems rescan with another list between show and press -> stale, nothing confirmed',
    (t) async {
      final client = MethodClient(
        systems: [
          scanOf([]),
          scanOf([
            systemJson('windows', 'Windows 11', '/dev/vda'),
          ], fingerprint: 'cd'),
        ],
      );
      final state = await fullHost(t, client);
      await chooseMethod(t, 'full');
      await tapKey(t, eraseCheck);
      expect(actionEnabled(t), isTrue);
      await flowOf(t).probeSystems();
      await t.pumpAndSettle();
      expect(changedNote, findsOneWidget);
      expect(find.text('Windows 11'), findsOneWidget, reason: 'rebuilt');
      expect(actionEnabled(t), isFalse);
      await t.tap(action, warnIfMissed: false);
      await t.pumpAndSettle();
      expect(client.probePaths, isEmpty);
      expect(state.confirmedPlan, isNull);
      expect(state.currentStep, 1);
    },
  );

  testWidgets('a rescan landing during the probe confirms nothing', (t) async {
    final client = MethodClient(
      systems: [
        scanOf([]),
        scanOf([
          systemJson('windows', 'Windows 11', '/dev/vda'),
        ], fingerprint: 'cd'),
      ],
    )..probeAnswer = Completer();
    final state = await fullHost(t, client);
    await chooseMethod(t, 'full');
    await tapKey(t, eraseCheck);
    await t.tap(action);
    await t.pump();
    await flowOf(t).probeSystems();
    client.probeAnswer!.complete(client.identity);
    await t.pumpAndSettle();
    expect(state.confirmedPlan, isNull);
    expect(state.currentStep, 1);
    expect(changedNote, findsOneWidget);
    expect(actionEnabled(t), isFalse);
  });

  testWidgets(
    'back then other size then forward -> ticks cleared, action disabled',
    (t) async {
      final probe = sp.Probe();
      final state = await pumpDiskStep(
        t,
        helper: probe,
        size: const Size(1600, 1400),
      );
      await chooseMethod(t, 'shrink');
      await tapKey(t, find.byKey(const ValueKey('shrink-row-2')));
      await t.tap(primary);
      await t.pumpAndSettle();
      await t.tap(primary);
      await t.pumpAndSettle();
      await t.tap(primary);
      await t.pumpAndSettle();
      await tapKey(t, find.byKey(const ValueKey('shrink-backup-check')));
      expect(actionEnabled(t), isTrue);
      final first = state.selectedShrinkPlan;
      await tapKey(t, summaryBack);
      expect(find.byKey(const ValueKey('shrink-slider')), findsOneWidget);
      expect(flowOf(t).shrink?.acknowledged, isNot(isTrue));
      await tapKey(t, find.byKey(const ValueKey('shrink-preset-min')));
      await t.tap(primary); // plan the other size
      await t.pumpAndSettle();
      await t.tap(primary);
      await t.pumpAndSettle();
      expect(action, findsOneWidget);
      expect(identical(state.selectedShrinkPlan, first), isFalse);
      expect(actionEnabled(t), isFalse);
      expect(state.confirmedShrinkPlan, isNull);
    },
  );

  testWidgets('erase tick does not survive back and forward', (t) async {
    final client = MethodClient();
    await fullHost(t, client);
    await chooseMethod(t, 'full');
    await tapKey(t, eraseCheck);
    expect(actionEnabled(t), isTrue);
    await tapKey(t, summaryBack);
    expect(find.byKey(const ValueKey('method-full')), findsOneWidget);
    await t.tap(primary);
    await t.pumpAndSettle();
    expect(actionEnabled(t), isFalse);
  });

  testWidgets(
    'double tap and held Enter -> one confirm; back and answer rows disabled while confirming',
    (t) async {
      final client = MethodClient()..probeAnswer = Completer();
      final state = await fullHost(t, client);
      await chooseMethod(t, 'full');
      await tapKey(t, eraseCheck);
      await t.tap(action);
      await t.tap(action, warnIfMissed: false);
      await t.pump();
      // Held Enter on the button while the probe runs.
      t
          .widget<Focus>(
            find.descendant(of: action, matching: find.byType(Focus)).first,
          )
          .focusNode
          ?.requestFocus();
      await t.pump();
      await t.sendKeyDownEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 5; i++) {
        await t.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      }
      await t.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await t.pump(const Duration(milliseconds: 50));
      expect(client.probePaths, ['/dev/vda'], reason: 'one confirmation');
      expect(t.widget<TextButton>(summaryBack).onPressed, isNull);
      for (var i = 0; i < 3; i++) {
        final row = find.byKey(ValueKey('rehber-answer-$i'));
        if (row.evaluate().isEmpty) continue;
        expect(
          find.descendant(of: row, matching: find.byType(GestureDetector)),
          findsNothing,
          reason: 'answer row $i takes taps',
        );
      }
      client.probeAnswer!.complete(client.identity);
      await t.pumpAndSettle();
      expect(client.probePaths, ['/dev/vda']);
      expect(state.currentStep, 2);
    },
  );

  testWidgets('free space: a double tap confirms once', (t) async {
    final client = MethodClient()..freeValue = oneGapSnapshot();
    final state = await pumpDiskStep(t, helper: client);
    await chooseMethod(t, 'free_space');
    final flow = flowOf(t);
    var confirms = 0;
    void count() {
      if (flow.isConfirming) confirms++;
    }

    flow.addListener(count);
    await t.tap(action);
    await t.tap(action, warnIfMissed: false);
    await t.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await t.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    flow.removeListener(count);
    expect(confirms, 1);
    expect(state.currentStep, 2);
  });

  testWidgets('default focus is summary-back; Esc goes back', (t) async {
    final client = MethodClient();
    final state = await fullHost(t, client);
    await chooseMethod(t, 'full');
    final focused = FocusManager.instance.primaryFocus;
    expect(focused?.context, isNotNull);
    expect(
      find.ancestor(
        of: find.byWidgetPredicate(
          (w) => identical(w, focused!.context!.widget),
        ),
        matching: summaryBack,
      ),
      findsOneWidget,
      reason: 'the safe option has the focus',
    );
    // Enter on the focused back button goes back, never forward, even
    // with the tick given.
    await tapKey(t, eraseCheck);
    expect(actionEnabled(t), isTrue);
    focused!.requestFocus();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('method-full')), findsOneWidget);
    expect(client.probePaths, isEmpty);
    expect(state.confirmedPlan, isNull);
    expect(state.currentStep, 1);
    // Esc goes back too.
    await t.tap(primary);
    await t.pumpAndSettle();
    await tapKey(t, eraseCheck);
    FocusManager.instance.primaryFocus?.unfocus();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('method-full')), findsOneWidget);
    expect(client.probePaths, isEmpty);
    expect(state.confirmedPlan, isNull);
  });

  testWidgets(
    'probe disagrees with the listing: the list is read again, then one press confirms',
    (t) async {
      final runner = FakeCommandRunner();
      addListing(runner, [64 * gib]);
      addListing(runner, [65 * gib]);
      CommandRunner.setInstance(runner);
      final client = MethodClient()
        ..identity = DeviceIdentity(
          path: '/dev/vda',
          majorMinor: '252:0',
          size: 65 * gib,
          diskSequence: 11,
        );
      final state = await pumpDiskStep(
        t,
        helper: client,
        disks: DiskService(commandRunner: runner),
        size: const Size(1600, 1000),
      );
      await chooseMethod(t, 'full');
      await tapKey(t, eraseCheck);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(client.probePaths, ['/dev/vda']);
      expect(state.confirmedPlan, isNull);
      // The list was read once more (one discovery read, not a loop).
      expect(
        runner.commandLog
            .where((c) => c.command == 'lsblk' && c.args.length == 4)
            .length,
        2,
      );
      // Rebuilt from the list read again: the new size, the note, no tick.
      expect(changedNote, findsOneWidget);
      expect(find.text(state.t('summary_changed_note')), findsOneWidget);
      expect(find.textContaining('/dev/vda (65.0 GiB)'), findsOneWidget);
      expect(actionEnabled(t), isFalse);
      await tapKey(t, eraseCheck);
      expect(actionEnabled(t), isTrue);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(client.probePaths, ['/dev/vda', '/dev/vda']);
      expect(state.confirmedPlan!.device.json, client.identity.json);
      expect(state.currentStep, 2);
    },
  );

  for (final gone in [true, false]) {
    testWidgets(
      'probe disagrees and the disk is ${gone ? 'gone' : 'still different'}: '
      'no confirm, go back to the disk question',
      (t) async {
        final runner = FakeCommandRunner();
        addListing(runner, [64 * gib]);
        addListing(runner, gone ? const [] : [64 * gib]);
        CommandRunner.setInstance(runner);
        final client = MethodClient()
          ..identity = DeviceIdentity(
            path: '/dev/vda',
            majorMinor: '252:0',
            size: 65 * gib,
            diskSequence: 11,
          );
        final state = await pumpDiskStep(
          t,
          helper: client,
          disks: DiskService(commandRunner: runner),
          size: const Size(1600, 1000),
        );
        await chooseMethod(t, 'full');
        await tapKey(t, eraseCheck);
        await t.tap(action);
        await t.pumpAndSettle();
        expect(find.text(state.t('summary_disk_gone_note')), findsOneWidget);
        expect(actionEnabled(t), isFalse);
        await tapKey(t, eraseCheck);
        expect(actionEnabled(t), isFalse);
        await t.tap(action, warnIfMissed: false);
        await t.pumpAndSettle();
        expect(client.probePaths, ['/dev/vda']);
        expect(state.confirmedPlan, isNull);
        expect(state.currentStep, 1);
        // The disk the list auto-selected is not the user's choice: it is
        // dropped, and Back goes straight to the disk question.
        expect(state.selectedDisk, isEmpty);
        await t.tap(summaryBack);
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('disk-question')), findsOneWidget);
        expect(find.byKey(const ValueKey('disk-method')), findsNothing);
        expect(state.selectedDisk, isEmpty);
      },
    );
  }

  testWidgets('a reload that lands after the Summary was left is dropped', (
    t,
  ) async {
    final runner = _HeldListing();
    addListing(runner, [64 * gib]);
    CommandRunner.setInstance(runner);
    final client = MethodClient()
      ..identity = DeviceIdentity(
        path: '/dev/vda',
        majorMinor: '252:0',
        size: 65 * gib,
        diskSequence: 11,
      );
    final state = await pumpDiskStep(
      t,
      helper: client,
      disks: DiskService(commandRunner: runner),
      size: const Size(1600, 1000),
    );
    await chooseMethod(t, 'full');
    await tapKey(t, eraseCheck);
    runner.hold = Completer<void>();
    addListing(runner, const []);
    await t.tap(action);
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    // The reload is in flight and the user leaves the Summary. (Devam is off
    // while the list and the scan run, so a new Summary cannot open before
    // the result lands; the epoch check covers that case too.)
    await t.tap(summaryBack);
    await t.pumpAndSettle();
    runner.hold!.complete();
    await t.pumpAndSettle();
    // The late result belongs to the Summary that was left: it brings no
    // Summary and no "gone" note back; the user stays on the method question.
    expect(summaryAction, findsNothing);
    expect(find.text(state.t('summary_disk_gone_note')), findsNothing);
    expect(find.byKey(const ValueKey('disk-method')), findsOneWidget);
  });

  testWidgets('live disk -> red block, action disabled, no confirm*Plan', (
    t,
  ) async {
    final client = MethodClient();
    final state = await fullHost(t, client);
    await chooseMethod(t, 'full');
    // The selected disk turns out to be the live medium.
    state.selectedDiskDetails = {...state.selectedDiskDetails!, 'isLive': true};
    state.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text(state.t('disk_live_target_body')), findsOneWidget);
    expect(eraseCheck, findsNothing);
    expect(actionEnabled(t), isFalse);
    await t.tap(action, warnIfMissed: false);
    await t.pumpAndSettle();
    expect(client.probePaths, isEmpty);
    expect(state.confirmedPlan, isNull);
    expect(state.currentStep, 1);
  });

  bool dangerOf(WidgetTester t) => t.widget<RoMorphButton>(action).danger;

  testWidgets('the button is red only when something is erased', (t) async {
    // Full disk.
    await fullHost(t, MethodClient());
    await chooseMethod(t, 'full');
    expect(dangerOf(t), isTrue, reason: 'full');
  });

  testWidgets('free space and a manual plan of new partitions are not red', (
    t,
  ) async {
    final client = MethodClient()..freeValue = oneGapSnapshot();
    await pumpDiskStep(t, helper: client);
    await chooseMethod(t, 'free_space');
    expect(dangerOf(t), isFalse, reason: 'free space');
  });

  testWidgets('manual: new-only is not red, formatting a kept one is', (
    t,
  ) async {
    final probe = CountingManual();
    final state = await manualReady(t, probe);
    expect(
      state.selectedManualV2!.plan.request.operations.any(
        (o) => o.kind.name == 'format',
      ),
      isFalse,
    );
    await t.tap(primary);
    await t.pumpAndSettle();
    expect(eraseCheck, findsNothing);
    expect(dangerOf(t), isFalse, reason: 'manual new-only');
    await t.tap(summaryBack);
    await t.pumpAndSettle();
    await v2.formatEsp(t);
    await t.tap(primary);
    await t.pumpAndSettle();
    expect(eraseCheck, findsOneWidget);
    expect(dangerOf(t), isTrue, reason: 'manual formats a kept partition');
  });

  testWidgets('replace and shrink are red', (t) async {
    await pumpDiskStep(t, helper: rp.Probe(), size: const Size(1600, 1400));
    await chooseMethod(t, 'replace');
    await tapKey(t, find.byKey(const ValueKey('replace-row-2')));
    await t.tap(primary);
    await t.pumpAndSettle();
    expect(dangerOf(t), isTrue, reason: 'replace');
  });

  testWidgets('shrink is red', (t) async {
    await pumpDiskStep(t, helper: sp.Probe(), size: const Size(1600, 1400));
    await chooseMethod(t, 'shrink');
    await tapKey(t, find.byKey(const ValueKey('shrink-row-2')));
    await t.tap(primary);
    await t.pumpAndSettle();
    await t.tap(primary); // plan
    await t.pumpAndSettle();
    await t.tap(primary); // to the Summary
    await t.pumpAndSettle();
    expect(dangerOf(t), isTrue, reason: 'shrink');
  });

  testWidgets('manual: the ring centre equals the legend total', (t) async {
    final probe = CountingManual();
    await manualReady(t, probe);
    await t.tap(primary);
    await t.pumpAndSettle();
    final ring = t.widget<RoRing>(find.byType(RoRing));
    final centre = find.descendant(
      of: find.byType(RoRing),
      matching: find.byType(Text),
    );
    final legend = find.descendant(
      of: find.byType(LayoutLegend),
      matching: find.byType(Text),
    );
    final centreTexts = [
      for (final e in centre.evaluate()) (e.widget as Text).data,
    ];
    final legendTexts = [
      for (final e in legend.evaluate()) (e.widget as Text).data,
    ];
    expect(ring, isNotNull);
    final gb = RegExp(r'^[\d.]+ GB$');
    final c = centreTexts.whereType<String>().where(gb.hasMatch).toList();
    final l = legendTexts.whereType<String>().where(gb.hasMatch).toList();
    expect(c, hasLength(1));
    expect(l, hasLength(1), reason: 'one legend entry for a new-only plan');
    expect(c.single, l.single);
  });

  testWidgets('Arabic: device paths and sizes sit in LTR isolates', (t) async {
    final runner = oneDiskRunner(size: 64 * gib);
    CommandRunner.setInstance(runner);
    await pumpDiskStep(
      t,
      helper: MethodClient(),
      disks: DiskService(commandRunner: runner),
      size: const Size(1600, 1000),
      locale: const Locale('ar'),
    );
    await chooseMethod(t, 'full');
    expect(
      find.textContaining('\u2066/dev/vda (64.0 GiB)\u2069'),
      findsOneWidget,
    );
    // Left-to-right languages are left alone.
    expect(isolateLtr('/dev/vda', rtl: false), '/dev/vda');
    expect(
      isolateLtr('/boot: 2.0 GiB ext4', rtl: true),
      '\u2066/boot: 2.0 GiB ext4\u2069',
    );
    expect(
      isolateLtr('تثبيت (512 MiB) على /dev/vda.', rtl: true),
      'تثبيت \u2066(512 MiB)\u2069 على \u2066/dev/vda\u2069.',
    );
  });
}
