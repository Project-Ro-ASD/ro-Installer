import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/screens/disk_selection_screen.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';

const gib = 1024 * 1024 * 1024;

Map<String, dynamic> readJson(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

class FakeClient extends HelperClient {
  FakeClient() : super(protocolVersion: 2);
  final identity = DeviceIdentity(
    path: '/dev/vda',
    majorMinor: '252:0',
    size: 256 * gib,
    diskSequence: 11,
  );
  Completer<DeviceIdentity>? probeAnswer;

  @override
  Future<DetectedSystems> probeSystems() => Future.value(
    DetectedSystems.fromJson({
      'systems': [],
      'unreadable': [],
      'systemsFingerprint': 'ab' * 32,
    }),
  );

  @override
  Future<DeviceIdentity> probe(String disk) =>
      probeAnswer?.future ?? Future.value(identity);

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) => Future.value(
    GptDiskSnapshot.fromJson(readJson('gpt_probe_snapshot_v1.json')),
  );
}

FakeCommandRunner oneDisk() {
  final runner = FakeCommandRunner();
  // The discovery's own read, twice: a Summary whose probe disagrees with
  // the list reads it again (a disk's analysis keeps the default answer).
  for (var read = 0; read < 2; read++) {
    runner.addResponse(
      'lsblk',
      const ['-J', '-b', '-o', 'NAME,MODEL,SIZE,TYPE,RM,MOUNTPOINTS'],
      stdout: jsonEncode({
        'blockdevices': [
          {
            'name': 'vda',
            'type': 'disk',
            'model': 'Fixture SSD',
            'size': 256 * gib,
            'rm': false,
            'mountpoints': [null],
          },
        ],
      }),
    );
  }
  return runner;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  void bigView(WidgetTester tester) {
    tester.view.physicalSize = const Size(1600, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<({InstallerState state, FakeClient client})> host(
    WidgetTester tester,
  ) async {
    final runner = oneDisk();
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = FakeClient();
    bigView(tester);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: DiskStep(
              diskService: DiskService(commandRunner: runner),
              helperClient: client,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (state: state, client: client);
  }

  final devamFinder = find.byKey(const ValueKey('rehber-primary'));
  final summaryAction = find.byKey(const ValueKey('summary-action'));
  final summaryBackFinder = find.byKey(const ValueKey('summary-back'));
  TextButton summaryBackButton(WidgetTester tester) =>
      tester.widget<TextButton>(summaryBackFinder);
  RoMorphButton devam(WidgetTester tester) => tester.widget<RoMorphButton>(
    find.byKey(const ValueKey('rehber-primary')),
  );

  group('C2: back during a confirmation', () {
    testWidgets('back is off while the fresh probe runs', (tester) async {
      final h = await host(tester);
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('method-full')));
      await tester.pumpAndSettle();
      await tester.tap(devamFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('summary-erase-check')));
      await tester.pumpAndSettle();
      h.client.probeAnswer = Completer();
      await tester.tap(summaryAction);
      await tester.pump();
      expect(summaryBackButton(tester).onPressed, isNull);
      await tester.tap(summaryBackFinder, warnIfMissed: false);
      // The button's spinner runs while the probe is held: pump, do not
      // settle.
      await tester.pump(const Duration(milliseconds: 100));
      // Still on the Summary: the confirmation belongs to this page.
      expect(summaryAction, findsOneWidget);
      // A probe that differs from the Summary is declined (the dialog's
      // cancel).
      h.client.probeAnswer!.complete(
        DeviceIdentity(
          path: '/dev/vda',
          majorMinor: '252:0',
          size: 128 * gib,
          diskSequence: 11,
        ),
      );
      await tester.pumpAndSettle();
      expect(h.state.confirmedDevice, isNull);
      expect(summaryBackButton(tester).onPressed, isNotNull);
      // The disk list was read again after the mismatch: Back goes straight
      // to the disk question, and the disk is not chosen until tapped.
      await tester.tap(summaryBackFinder);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('disk-question')), findsOneWidget);
      expect(find.byKey(const ValueKey('disk-/dev/vda')), findsOneWidget);
      expect(h.state.selectedDisk, isEmpty);
      expect(devam(tester).onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('disk-/dev/vda')));
      await tester.pumpAndSettle();
      expect(devam(tester).onPressed, isNotNull);
      expect(h.state.currentStep, 1);
    });

    testWidgets('back to the disk question invalidates a pending confirm', (
      tester,
    ) async {
      final h = await host(tester);
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      final revision = h.state.diskSelectionRevision;
      await tester.tap(find.byKey(const ValueKey('rehber-back')));
      await tester.pumpAndSettle();
      expect(h.state.diskSelectionRevision, greaterThan(revision));
    });

    testWidgets('an approval asked after the page left resolves to no', (
      tester,
    ) async {
      final runner = oneDisk();
      CommandRunner.setInstance(runner);
      final state = InstallerState(translations: catalog)..nextStep();
      final client = FakeClient();
      final flow = DiskFlowController(
        state: state,
        helperClient: client,
        diskService: DiskService(commandRunner: runner),
      );
      addTearDown(flow.dispose);
      await flow.loadDisks();
      final show = ValueNotifier(true);
      bigView(tester);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: show,
                builder: (_, visible, _) => visible
                    ? DiskSelectionScreen(
                        flow: flow,
                        showInventory: false,
                        onBack: () {},
                        helperClient: client,
                      )
                    : const SizedBox(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      client.probeAnswer = Completer();
      await tester.tap(find.text(state.t('next')));
      await tester.pump();
      expect(flow.isConfirming, isTrue);
      show.value = false;
      await tester.pumpAndSettle();
      client.probeAnswer!.complete(client.identity);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text(state.t('disk_danger_confirm_action')), findsNothing);
      expect(flow.isConfirming, isFalse);
      expect(state.confirmedDevice, isNull);
      expect(state.currentStep, 1);
    });
  });

  test(
    'C2: an approval prompt that throws does not leave confirming on',
    () async {
      final runner = oneDisk();
      CommandRunner.setInstance(runner);
      final state = InstallerState(translations: catalog)..nextStep();
      final flow = DiskFlowController(
        state: state,
        helperClient: FakeClient(),
        diskService: DiskService(commandRunner: runner),
      );
      await flow.loadDisks();
      await expectLater(
        flow.confirm((_) async => throw StateError('gone')),
        throwsStateError,
      );
      expect(flow.isConfirming, isFalse);
      expect(state.confirmedPlan, isNull);
      expect(state.currentStep, 1);
    },
  );

  group('I1: back drops proposals that are no longer on screen', () {
    testWidgets('manual plan', (tester) async {
      final h = await host(tester);
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      h.state.updatePartitionMethod('manual');
      expect(
        h.state.selectManualPlan(
          ManualInstallationPlan.fromJson(
            readJson('manual_installation_plan_v1.json'),
          ),
        ),
        isTrue,
      );
      await tester.pumpAndSettle();
      expect(h.state.selectedManualPlan, isNotNull);
      await tester.tap(find.byKey(const ValueKey('rehber-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      expect(h.state.selectedManualPlan, isNull);
    });

    testWidgets('free-space plan', (tester) async {
      final h = await host(tester);
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('method-free_space')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      expect(h.state.selectedFreeSpacePlan, isNotNull);
      expect(devam(tester).onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('rehber-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rehber-back')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rehber-primary')));
      await tester.pumpAndSettle();
      expect(h.state.selectedFreeSpacePlan, isNull);
    });
  });
}
