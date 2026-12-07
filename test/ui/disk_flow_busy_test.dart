import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/disk/disk_layout.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';

const gib = 1024 * 1024 * 1024;

GptDiskSnapshot snapshot() => GptDiskSnapshot.fromJson(
  jsonDecode(
        File('test/fixtures/gpt_probe_snapshot_v1.json').readAsStringSync(),
      )
      as Map<String, dynamic>,
);

/// Behaves like the real helper's non-blocking lock: a call that starts while
/// another one is still running fails with BUSY.
class LockingClient extends HelperClient {
  LockingClient() : super(protocolVersion: 2);

  Duration systemsTime = const Duration(milliseconds: 500);
  Duration freeTime = const Duration(milliseconds: 100);
  int inFlight = 0;
  int busy = 0;
  int systemsCalls = 0;
  final freePaths = <String>[];

  /// Codes thrown by the next free-space calls instead of answering.
  final freeFailures = <Object>[];

  Future<T> _locked<T>(Duration time, T Function() answer) async {
    if (inFlight > 0) {
      busy++;
      throw const HelperException('BUSY', 'lock held');
    }
    inFlight++;
    try {
      await Future<void>.delayed(time);
      return answer();
    } finally {
      inFlight--;
    }
  }

  @override
  Future<DetectedSystems> probeSystems() {
    systemsCalls++;
    return _locked(
      systemsTime,
      () => DetectedSystems.fromJson({
        'systems': [],
        'unreadable': [],
        'systemsFingerprint': 'ab' * 32,
      }),
    );
  }

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) {
    freePaths.add(disk);
    if (freeFailures.isNotEmpty) {
      final failure = freeFailures.removeAt(0);
      return _locked(freeTime, () => throw failure);
    }
    return _locked(freeTime, snapshot);
  }
}

FakeCommandRunner lsblk(List<String> names) {
  final runner = FakeCommandRunner();
  runner.addResponseForCommand(
    'lsblk',
    stdout: jsonEncode({
      'blockdevices': [
        for (final name in names)
          {
            'name': name,
            'type': 'disk',
            'model': 'Fixture $name',
            'size': 256 * gib,
            'rm': false,
            'mountpoints': [null],
          },
      ],
    }),
  );
  return runner;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  ({InstallerState state, DiskFlowController flow, LockingClient client}) make({
    List<String> disks = const ['vda'],
  }) {
    final runner = lsblk(disks);
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = LockingClient();
    final flow = DiskFlowController(
      state: state,
      helperClient: client,
      diskService: DiskService(commandRunner: runner),
    );
    // What the disk question does on every controller change.
    flow.addListener(() {
      if (state.selectedDisk.isNotEmpty) flow.loadLayout(state.selectedDisk);
    });
    return (state: state, flow: flow, client: client);
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 1500));

  group('C1: one helper call at a time', () {
    test('entering the disk step neither fails the systems scan nor the '
        'layout', () async {
      final t = make();
      await t.flow.loadDisks();
      await settle();
      expect(t.flow.systemsFailed, isFalse);
      expect(t.flow.systems?.fingerprint, 'ab' * 32);
      expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.ready);
      expect(t.client.busy, 0);
      expect(t.flow.canContinue, isTrue);
    });

    test('a disk picked during the systems scan loads after it', () async {
      final t = make(disks: ['vda', 'vdb']);
      final pending = t.flow.loadDisks();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(t.flow.systemsLoading, isTrue);
      t.state.selectDisk(t.flow.disks[1]);
      await t.flow.loadLayout('/dev/vdb', retry: true);
      await pending;
      await settle();
      expect(t.flow.systemsFailed, isFalse);
      expect(t.flow.layoutOf('/dev/vdb')!.status, LayoutStatus.ready);
      expect(t.client.busy, 0);
    });

    test('a lost race with another process is retried, not reported', () async {
      final t = make();
      t.client.inFlight = 1; // someone else holds the lock
      final scan = t.flow.probeSystems();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      t.client.inFlight = 0;
      await scan;
      expect(t.client.busy, greaterThan(0));
      expect(t.flow.systemsFailed, isFalse);
      expect(t.flow.systems, isNotNull);
    });

    test(
      'a transient failure is not cached: picking the disk retries',
      () async {
        final t = make();
        t.client.freeFailures.add(const HelperException('TIMEOUT'));
        await t.flow.loadDisks();
        await settle();
        expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.unavailable);
        // Controller changes alone do not hammer the helper again.
        t.flow.replace = null;
        await settle();
        expect(t.client.freePaths, ['/dev/vda']);
        // Picking the disk again asks once more.
        await t.flow.loadLayout('/dev/vda', retry: true);
        expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.ready);
        expect(t.client.freePaths, ['/dev/vda', '/dev/vda']);
      },
    );

    test('a permanent failure stays cached', () async {
      final t = make();
      t.client.freeFailures.add(const HelperException('NOT_GPT'));
      await t.flow.loadDisks();
      await settle();
      await t.flow.loadLayout('/dev/vda', retry: true);
      expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.unavailable);
      expect(t.client.freePaths, ['/dev/vda']);
    });
  });

  test('M1: any error reading the layout marks it unavailable', () async {
    final t = make();
    t.client.freeFailures.add(StateError('unexpected'));
    await t.flow.loadDisks();
    await settle();
    expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.unavailable);
  });

  testWidgets('C1: the disk step entry shows the layout and allows Next', (
    tester,
  ) async {
    final runner = lsblk(['vda']);
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = LockingClient();
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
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
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
    expect(client.busy, 0);
    expect(find.text(state.t('layout_free')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('method-full')));
    await tester.pumpAndSettle();
    final devam = tester.widget<RoMorphButton>(
      find.byKey(const ValueKey('rehber-primary')),
    );
    expect(find.byKey(const ValueKey('method-full')), findsOneWidget);
    expect(devam.onPressed, isNotNull);
  });
}
