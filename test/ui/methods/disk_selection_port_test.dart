import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';

import 'harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'confirmation uses fresh helper identity and never probes listing',
    (tester) async {
      final runner = FakeCommandRunner();
      runner.addResponseForCommand(
        'lsblk',
        stdout: jsonEncode({
          'blockdevices': [
            {
              'name': 'vda',
              'model': null,
              'type': 'disk',
              // The listing and the fresh probe agree (64 GiB): the
              // Summary declines a probe that differs from what it showed.
              'size': 68719476736,
              'rm': false,
              'mountpoints': [null],
            },
          ],
        }),
      );
      CommandRunner.setInstance(runner);
      final client = MethodClient();
      final state = await pumpDiskStep(
        tester,
        helper: client,
        disks: DiskService(commandRunner: runner),
        size: const Size(1600, 1000),
      );
      expect(state.selectedDisk, '/dev/vda');
      expect(client.probePaths, isEmpty);
      await openMethods(tester);
      await pickMethod(tester, 'full');
      expect(client.probePaths, isEmpty);
      await tester.tap(primary);
      await tester.pumpAndSettle();
      // The Summary shows the plan; the fresh probe runs on its button.
      expect(client.probePaths, isEmpty);
      expect(find.textContaining('/dev/vda (64.0 GiB)'), findsOneWidget);
      expect(
        find.textContaining(state.t('disk_full_plan_summary')),
        findsOneWidget,
      );
      expect(state.confirmedDevice, isNull);
      await leaveSummary(tester);
      expect(state.currentStep, 1);
      expect(state.confirmedDevice, isNull);
      await tester.tap(primary);
      await tester.pumpAndSettle();
      await approveSummary(tester);
      expect(client.probePaths, ['/dev/vda']);
      expect(state.confirmedDevice!.json, client.identity.json);
      expect(state.confirmedPlan!.device.json, client.identity.json);
      expect(state.currentStep, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );

  testWidgets('a dialog cannot approve a selection changed away and back', (
    tester,
  ) async {
    final client = MethodClient();
    final state = await pumpDiskStep(
      tester,
      helper: client,
      size: const Size(1600, 1000),
    );
    await openMethods(tester);
    await pickMethod(tester, 'full');
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('summary-erase-check')));
    await tester.pumpAndSettle();
    state.updateDiskParams('/dev/vdb', 'btrfs', 'full');
    state.updateDiskParams('/dev/vda', 'btrfs', 'full');
    await tester.tap(summaryAction, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(state.currentStep, 1);
    expect(state.confirmedPlan, isNull);
    expect(state.confirmedDevice, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  for (final failure in [false, true]) {
    testWidgets(
      'discovery error=$failure is distinct from successful empty inventory',
      (tester) async {
        final runner = FakeCommandRunner();
        runner.addResponseForCommand(
          'lsblk',
          exitCode: failure ? 1 : 0,
          stdout: '{"blockdevices":[]}',
          stderr: 'secret',
        );
        CommandRunner.setInstance(runner);
        final state = await pumpDiskStep(
          tester,
          helper: MethodClient(),
          disks: DiskService(commandRunner: runner),
          size: const Size(1600, 1000),
          prepare: (state) {
            state.selectedDisk = '/dev/stale';
            state.selectedDiskDetails = {'name': '/dev/stale'};
          },
        );
        expect(
          find.byKey(const ValueKey('disk-discovery-error')),
          failure ? findsOneWidget : findsNothing,
        );
        expect(
          find.text(state.t('disk_q_none')),
          failure ? findsNothing : findsOneWidget,
        );
        expect(find.textContaining('secret'), findsNothing);
        expect(state.selectedDisk, isEmpty);
        expect(state.confirmedDevice, isNull);
        state.beginInstallation();
        state.nextStep();
        state.nextStep();
        final step = state.currentStep;
        state.previousStep();
        state.goToStep(0);
        expect(state.currentStep, step);
        await tester.pumpWidget(const SizedBox.shrink());
        state.dispose();
      },
    );
  }

  testWidgets('back and answer rows are disabled while confirming', (
    tester,
  ) async {
    final client = MethodClient()..probeAnswer = Completer();
    // The list says 256 GiB, the probe 64 GiB; read again, the list agrees.
    final runner = FakeCommandRunner();
    addListing(runner, [256 * gib]);
    addListing(runner, [64 * gib]);
    CommandRunner.setInstance(runner);
    final state = await pumpDiskStep(
      tester,
      helper: client,
      disks: DiskService(commandRunner: runner),
    );
    await openMethods(tester);
    await pickMethod(tester, 'full');
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('summary-erase-check')));
    await tester.pumpAndSettle();
    await tester.tap(summaryAction);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    TextButton back() => tester.widget<TextButton>(summaryBack);
    expect(back().onPressed, isNull);
    for (var i = 0; i < 3; i++) {
      final row = find.byKey(ValueKey('rehber-answer-$i'));
      if (row.evaluate().isEmpty) continue;
      expect(
        find.descendant(of: row, matching: find.byType(GestureDetector)),
        findsNothing,
        reason: 'answer row $i takes taps',
      );
    }
    expect(find.byKey(const ValueKey('rehber-answer-1')), findsOneWidget);
    // The listing says 256 GiB, the probe 64 GiB: the Summary declines,
    // as the dialog's cancel did.
    client.probeAnswer!.complete(client.identity);
    await tester.pumpAndSettle();
    expect(state.confirmedDevice, isNull);
    expect(back().onPressed, isNotNull);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('rehber-answer-1')),
        matching: find.byType(GestureDetector),
      ),
      findsOneWidget,
    );
    // After a declined confirmation the tick is asked again; with it the
    // button works.
    await tester.tap(find.byKey(const ValueKey('summary-erase-check')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<RoMorphButton>(summaryAction).onPressed,
      isNotNull,
      reason: 'Devam is back after a declined dialog',
    );
  });

  testWidgets('going back and choosing another method drops the old proposal', (
    tester,
  ) async {
    final client = MethodClient();
    final state = await pumpDiskStep(tester, helper: client);
    await chooseMethod(tester, 'free_space');
    expect(state.selectedFreeSpacePlan, isNotNull);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('method-full')), findsOneWidget);
    await pickMethod(tester, 'full');
    expect(state.partitionMethod, 'full');
    expect(state.selectedFreeSpacePlan, isNull);
  });

  testWidgets('free space is offered off when the disk has none', (
    tester,
  ) async {
    final client = MethodClient()..freeValue = fullSnapshot();
    final state = await pumpDiskStep(tester, helper: client);
    await openMethods(tester);
    expect(find.text(state.t('method_free_none')), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('method-free_space')),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(state.partitionMethod, isNot('free_space'));
  });
}
