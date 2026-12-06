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
  GptDiskSnapshot freeValue = GptDiskSnapshot.fromJson(snapshotJson());

  @override
  Future<DetectedSystems> probeSystems() {
    systemsCalls++;
    if (systemsAnswers.isNotEmpty) return systemsAnswers.removeAt(0).future;
    return Future.value(systems('ab' * 32));
  }

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) =>
      freeAnswer?.future ?? Future.value(freeValue);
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
}
