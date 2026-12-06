import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/ui/flow/approval.dart';
import 'package:ro_installer/ui/disk/disk_layout.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';

const gib = 1024 * 1024 * 1024;

Map<String, dynamic> snapshotJson() =>
    jsonDecode(
          File('test/fixtures/gpt_probe_snapshot_v1.json').readAsStringSync(),
        )
        as Map<String, dynamic>;

DetectedSystems systems(String fp) => DetectedSystems.fromJson({
  'systems': [],
  'unreadable': [],
  'systemsFingerprint': fp,
});

/// Answers are queued per call so a test can hold one back.
class FakeClient extends HelperClient {
  FakeClient() : super(protocolVersion: 2);
  final systemsAnswers = <Completer<DetectedSystems>>[];
  int systemsCalls = 0;
  Completer<GptDiskSnapshot>? freeAnswer;
  final freeAnswers = <String, Completer<GptDiskSnapshot>>{};
  final freeValues = <String, GptDiskSnapshot>{};
  HelperException? freeError;
  int freeCalls = 0;
  GptDiskSnapshot freeValue = GptDiskSnapshot.fromJson(snapshotJson());

  @override
  Future<DetectedSystems> probeSystems() {
    systemsCalls++;
    if (systemsAnswers.isNotEmpty) return systemsAnswers.removeAt(0).future;
    return Future.value(systems('ab' * 32));
  }

  final identity = DeviceIdentity(
    path: '/dev/vda',
    majorMinor: '252:0',
    size: 256 * gib,
    diskSequence: 11,
  );
  final probed = <String>[];
  Completer<DeviceIdentity>? probeAnswer;
  @override
  Future<DeviceIdentity> probe(String disk) {
    probed.add(disk);
    return probeAnswer?.future ?? Future.value(identity);
  }

  HelperException? manualError;
  @override
  Future<ManualInstallationPlan> validateManualPlan(
    ManualInstallationPlan proposed,
  ) async {
    if (manualError != null) throw manualError!;
    return proposed;
  }

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) {
    freeCalls++;
    if (freeError != null) return Future.error(freeError!);
    return freeAnswers[disk]?.future ??
        freeAnswer?.future ??
        Future.value(freeValues[disk] ?? freeValue);
  }
}

FakeCommandRunner lsblk(List<Map<String, dynamic>> devices) {
  final runner = FakeCommandRunner();
  runner.addResponseForCommand(
    'lsblk',
    stdout: jsonEncode({'blockdevices': devices}),
  );
  return runner;
}

Map<String, dynamic> disk(String name, {bool rm = false}) => {
  'name': name,
  'type': 'disk',
  'model': 'Fixture',
  'size': 256 * gib,
  'rm': rm,
  'mountpoints': [null],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  ({InstallerState state, DiskFlowController flow, FakeClient client}) make({
    FakeCommandRunner? runner,
  }) {
    final r = runner ?? lsblk([disk('vda')]);
    CommandRunner.setInstance(r);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = FakeClient();
    final flow = DiskFlowController(
      state: state,
      helperClient: client,
      diskService: DiskService(commandRunner: r),
    );
    return (state: state, flow: flow, client: client);
  }

  test('loadDisks selects the first disk then probes systems once', () async {
    final t = make();
    await t.flow.loadDisks();
    expect(t.flow.isLoading, isFalse);
    expect(t.flow.disks, hasLength(1));
    expect(t.state.selectedDisk, '/dev/vda');
    expect(t.client.systemsCalls, 1);
    expect(t.flow.systems?.fingerprint, 'ab' * 32);
    expect(t.flow.canContinue, isTrue);
  });

  test('a stale systems scan is dropped', () async {
    final t = make();
    final first = Completer<DetectedSystems>();
    final second = Completer<DetectedSystems>();
    t.client.systemsAnswers.addAll([first, second]);
    final a = t.flow.probeSystems();
    final b = t.flow.probeSystems();
    second.complete(systems('cd' * 32));
    await b;
    first.complete(systems('ef' * 32));
    await a;
    expect(t.flow.systems?.fingerprint, 'cd' * 32);
    expect(t.flow.systemsLoading, isFalse);
  });

  test('probeSystems clears a shrink selection and its confirmation', () async {
    final t = make();
    await t.flow.loadDisks();
    t.state.updatePartitionMethod('shrink');
    t.state.confirmedSystemsFingerprint = 'ab' * 32;
    await t.flow.probeSystems();
    expect(t.flow.shrink, isNull);
    expect(t.state.confirmedSystemsFingerprint, isNull);
  });

  test('scanFreeSpace ignores a result after the disk changed', () async {
    final t = make(runner: lsblk([disk('vda'), disk('vdb')]));
    await t.flow.loadDisks();
    t.state.updatePartitionMethod('free_space');
    t.client.freeAnswer = Completer();
    final scan = t.flow.scanFreeSpace();
    expect(t.flow.scanningFree, isTrue);
    t.state.selectDisk(t.flow.disks[1]);
    t.client.freeAnswer!.complete(t.client.freeValue);
    expect(await scan, isNull);
    expect(t.flow.freePlans, isEmpty);
    expect(t.flow.freeRevision, isNull);
    expect(t.flow.scanningFree, isFalse);
  });

  test('scanFreeSpace offers plans and selects the first', () async {
    final t = make();
    await t.flow.loadDisks();
    t.state.updatePartitionMethod('free_space');
    expect(await t.flow.scanFreeSpace(), isNull);
    expect(t.flow.freePlans, isNotEmpty);
    expect(t.state.selectedFreeSpacePlan, same(t.flow.freePlans.first));
    expect(t.flow.freeRevision, t.state.diskSelectionRevision);
  });

  test('scanFreeSpace refuses tables over 30 partitions', () async {
    final t = make();
    await t.flow.loadDisks();
    t.state.updatePartitionMethod('free_space');
    final json = snapshotJson();
    final parts = (json['partitions'] as List).cast<Map<String, dynamic>>();
    final template = parts.first;
    json['partitions'] = [
      for (var i = 0; i < 31; i++)
        {
          ...template,
          'number': i + 1,
          'startSector': 2048 + i * 4096,
          'endSector': 2048 + i * 4096 + 2047,
          'partitionGuid':
              '00000000-0000-4000-8000-${(i + 1).toString().padLeft(12, '0')}',
        },
    ];
    t.client.freeValue = GptDiskSnapshot.fromJson(json);
    await t.flow.scanFreeSpace();
    expect(t.flow.freeLimit, isTrue);
    expect(t.flow.freePlans, isEmpty);
  });

  test('dispose during probeSystems neither throws nor notifies', () async {
    final t = make();
    final held = Completer<DetectedSystems>();
    t.client.systemsAnswers.add(held);
    var notified = 0;
    final pending = t.flow.probeSystems();
    t.flow.addListener(() => notified++);
    t.flow.dispose();
    held.complete(systems('ab' * 32));
    await pending;
    expect(notified, 0);
  });

  group('confirm', () {
    test('full disk approves the fresh probe identity', () async {
      final t = make();
      await t.flow.loadDisks();
      expect(t.client.probed, isEmpty, reason: 'listing never probes');
      final requests = <ApprovalRequest>[];
      final result = await t.flow.confirm((r) async {
        requests.add(r);
        return true;
      });
      expect(result.outcome, ConfirmOutcome.confirmed);
      expect(t.client.probed, ['/dev/vda']);
      expect(requests.single, isA<FullDiskApproval>());
      expect(
        (requests.single as FullDiskApproval).identity.json,
        t.client.identity.json,
      );
      expect(t.state.confirmedPlan!.device.json, t.client.identity.json);
      expect(t.state.confirmedSystemsFingerprint, 'ab' * 32);
      expect(t.state.currentStep, 2);
    });

    test('a disk change during the fresh probe makes it stale', () async {
      final t = make(runner: lsblk([disk('vda'), disk('vdb')]));
      await t.flow.loadDisks();
      t.client.probeAnswer = Completer();
      var asked = false;
      final pending = t.flow.confirm((_) async => asked = true);
      t.state.selectDisk(t.flow.disks[1]);
      t.client.probeAnswer!.complete(t.client.identity);
      final result = await pending;
      expect(result.outcome, ConfirmOutcome.stale);
      expect(asked, isFalse);
      expect(t.state.confirmedPlan, isNull);
      expect(t.state.currentStep, 1);
    });

    test('a declined approval confirms nothing', () async {
      final t = make();
      await t.flow.loadDisks();
      final result = await t.flow.confirm((_) async => false);
      expect(result.outcome, ConfirmOutcome.declined);
      expect(t.state.confirmedPlan, isNull);
      expect(t.state.confirmedSystemsFingerprint, isNull);
      expect(t.state.currentStep, 1);
      expect(t.flow.isConfirming, isFalse);
    });

    test('the live boot disk is blocked after a notice', () async {
      final t = make(
        runner: lsblk([
          {
            ...disk('sdb', rm: true),
            'mountpoints': ['/run/initramfs/live'],
          },
        ]),
      );
      await t.flow.loadDisks();
      t.state.selectDisk(t.flow.disks.single);
      await t.flow.probeSystems();
      final requests = <ApprovalRequest>[];
      final result = await t.flow.confirm((r) async {
        requests.add(r);
        return true;
      });
      expect(result.outcome, ConfirmOutcome.blocked);
      expect(requests.single, isA<LiveTargetNotice>());
      expect(t.client.probed, isEmpty);
      expect(t.state.confirmedPlan, isNull);
    });

    test('systems rescanned while asking means nothing is confirmed', () async {
      final t = make();
      await t.flow.loadDisks();
      final result = await t.flow.confirm((_) async {
        t.client.systemsAnswers.add(Completer()..complete(systems('cd' * 32)));
        await t.flow.probeSystems();
        return true;
      });
      expect(result.outcome, ConfirmOutcome.stale);
      expect(t.state.confirmedPlan, isNull);
      expect(t.state.currentStep, 1);
    });

    test('replace without an acknowledged selection is not ready', () async {
      final t = make();
      await t.flow.loadDisks();
      t.state.updatePartitionMethod('replace');
      var asked = false;
      final result = await t.flow.confirm((_) async => asked = true);
      expect(result.outcome, ConfirmOutcome.notReady);
      expect(asked, isFalse);
    });

    test('a missing target is not ready', () async {
      final t = make(runner: lsblk([]));
      await t.flow.loadDisks();
      final result = await t.flow.confirm((_) async => true);
      expect(result.outcome, ConfirmOutcome.notReady);
    });
  });

  group('layout', () {
    GptDiskSnapshot smallDisk() {
      final json = snapshotJson();
      (json['partitions'] as List).removeRange(1, 3);
      return GptDiskSnapshot.fromJson(json);
    }

    test('loads once per disk and caches', () async {
      final t = make();
      await t.flow.loadLayout('/dev/vda');
      await t.flow.loadLayout('/dev/vda');
      expect(t.client.freeCalls, 1);
      expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.ready);
      expect(t.flow.layoutOf('/dev/vda')!.layout!.hasPartitions, isTrue);
    });

    test('a late answer for another disk does not leak', () async {
      final t = make();
      t.client.freeAnswers['/dev/vda'] = Completer();
      t.client.freeValues['/dev/vdb'] = smallDisk();
      final a = t.flow.loadLayout('/dev/vda');
      await t.flow.loadLayout('/dev/vdb');
      expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.loading);
      t.client.freeAnswers['/dev/vda']!.complete(
        GptDiskSnapshot.fromJson(snapshotJson()),
      );
      await a;
      expect(t.flow.layoutOf('/dev/vda')!.layout!.slices.length, 5);
      expect(t.flow.layoutOf('/dev/vdb')!.layout!.slices.length, 2);
    });

    test('helper error marks unavailable', () async {
      final t = make();
      t.client.freeError = const HelperException('NOT_GPT');
      await t.flow.loadLayout('/dev/vda');
      expect(t.flow.layoutOf('/dev/vda')!.status, LayoutStatus.unavailable);
      expect(t.flow.layoutOf('/dev/vda')!.layout, isNull);
    });

    test('rescan drops in-flight results', () async {
      final t = make();
      t.client.freeAnswers['/dev/vda'] = Completer();
      final a = t.flow.loadLayout('/dev/vda');
      await t.flow.loadDisks();
      t.client.freeAnswers['/dev/vda']!.complete(
        GptDiskSnapshot.fromJson(snapshotJson()),
      );
      await a;
      expect(t.flow.layoutOf('/dev/vda'), isNull);
    });

    test('dispose during layout probe is quiet', () async {
      final t = make();
      t.client.freeAnswers['/dev/vda'] = Completer();
      final a = t.flow.loadLayout('/dev/vda');
      t.flow.dispose();
      t.client.freeAnswers['/dev/vda']!.complete(
        GptDiskSnapshot.fromJson(snapshotJson()),
      );
      await a;
    });

    test('canLeaveDiskQuestion', () async {
      final t = make();
      expect(t.flow.canLeaveDiskQuestion, isFalse);
      await t.flow.loadDisks();
      expect(t.flow.canLeaveDiskQuestion, isTrue);
      t.state.selectedDiskDetails = {'isLive': true};
      expect(t.flow.canLeaveDiskQuestion, isFalse);
    });
  });
}
