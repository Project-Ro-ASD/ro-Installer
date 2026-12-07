import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/shrink_candidate.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import '../models/shrink_installation_plan_test.dart' as s;
import '../services/shrink_helper_client_test.dart' as h;
import 'disk_flow_controller_test.dart' as d;

/// [d.FakeClient] with the shrink calls answered from `shrink_plan_v1.json`;
/// a test can hold one back or make it fail first.
class ShrinkClient extends d.FakeClient {
  ShrinkClient() {
    freeValue = s.snapshotOf(fixture);
  }
  final fixture = s.fixture();
  final describeErrors = <HelperException>[];
  int describeCalls = 0;
  Completer<void>? validateGate;
  final sizes = <int>[];

  @override
  Future<ShrinkCandidates> describeShrinkCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    describeCalls++;
    if (describeErrors.isNotEmpty) throw describeErrors.removeAt(0);
    final v = h.description();
    return ShrinkCandidates.fromJson(
      v['candidates'],
      v['esp'],
      v['espReason'],
      snapshot,
    );
  }

  @override
  Future<ShrinkInstallationPlan> validateShrinkPlan(
    GptDiskSnapshot snapshot,
    ShrinkCandidate candidate,
    int roBytes, {
    required String systemsFingerprint,
  }) async {
    sizes.add(roBytes);
    await validateGate?.future;
    return ShrinkInstallationPlan.fromHelper(fixture['plan'], snapshot);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  Future<({InstallerState state, DiskFlowController flow, ShrinkClient client})>
  make() async {
    final FakeCommandRunner r = d.lsblk([d.disk('vda'), d.disk('vdb')]);
    CommandRunner.setInstance(r);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = ShrinkClient();
    final flow = DiskFlowController(
      state: state,
      helperClient: client,
      diskService: DiskService(commandRunner: r),
    );
    await flow.loadDisks();
    state.updatePartitionMethod('shrink');
    return (state: state, flow: flow, client: client);
  }

  test('a scan answered after a disk switch is dropped', () async {
    final t = await make();
    t.client.freeAnswer = Completer();
    final scan = t.flow.shrinkFlow.scan();
    expect(t.flow.shrinkFlow.loading, isTrue);
    t.state.selectDisk(t.flow.disks[1]);
    t.client.freeAnswer!.complete(t.client.freeValue);
    expect(await scan, isNull);
    expect(t.flow.shrinkFlow.candidates, isNull);
    expect(t.flow.shrinkFlow.snapshot, isNull);
    expect(t.flow.shrinkFlow.loading, isFalse);
  });

  test(
    'a scan answered after leaving and re-entering shrink is dropped',
    () async {
      final t = await make();
      t.client.freeAnswer = Completer();
      final scan = t.flow.shrinkFlow.scan();
      t.state.updatePartitionMethod('full');
      t.state.updatePartitionMethod('shrink');
      t.client.freeAnswer!.complete(t.client.freeValue);
      expect(await scan, isNull);
      expect(t.flow.shrinkFlow.candidates, isNull);
      expect(t.flow.shrinkFlow.loading, isFalse);
    },
  );

  test('an old scan does not end the loading of the next one', () async {
    final t = await make();
    final first = Completer<GptDiskSnapshot>();
    t.client.freeAnswer = first;
    final a = t.flow.shrinkFlow.scan();
    t.state.updatePartitionMethod('full');
    t.state.updatePartitionMethod('shrink');
    final second = Completer<GptDiskSnapshot>();
    t.client.freeAnswer = second;
    final b = t.flow.shrinkFlow.scan();
    expect(t.flow.shrinkFlow.loading, isTrue);
    first.complete(t.client.freeValue);
    await a;
    expect(t.flow.shrinkFlow.loading, isTrue);
    second.complete(t.client.freeValue);
    await b;
    expect(t.flow.shrinkFlow.loading, isFalse);
    expect(t.flow.shrinkFlow.candidates, isNotNull);
  });

  test('a BUSY describe is retried', () async {
    final t = await make();
    t.client.describeErrors.add(const HelperException('BUSY'));
    expect(await t.flow.shrinkFlow.scan(), isNull);
    expect(t.flow.shrinkFlow.candidates, isNotNull);
    expect(t.client.describeCalls, 2);
  });

  test('a failed scan returns the error for the same revision', () async {
    final t = await make();
    t.client.describeErrors.add(const HelperException('NOT_GPT'));
    final error = await t.flow.shrinkFlow.scan();
    expect(error?.code, 'NOT_GPT');
    expect(t.flow.shrinkFlow.candidates, isNull);
    expect(t.flow.shrinkFlow.loading, isFalse);
  });

  test('pick, plan and acknowledge make the flow ready', () async {
    final t = await make();
    await t.flow.shrinkFlow.scan();
    final candidate = t.flow.shrinkFlow.candidates!.candidates.first;
    expect(t.flow.shrinkFlow.pick(candidate), isTrue);
    expect(t.flow.shrinkFlow.picked, same(candidate));
    expect(t.flow.shrinkFlow.roBytes, 45 * d.gib);
    expect(await t.flow.shrinkFlow.plan(), isNull);
    expect(t.client.sizes, [45 * d.gib]);
    expect(t.flow.shrink?.plan, same(t.state.selectedShrinkPlan));
    expect(t.flow.shrinkReady, isFalse);
    t.flow.shrinkFlow.acknowledge(true);
    expect(t.flow.shrinkReady, isTrue);
    // A new size voids the plan and the tick.
    expect(t.flow.shrinkFlow.setSize(44 * d.gib), isTrue);
    expect(t.flow.shrink, isNull);
    expect(t.state.selectedShrinkPlan, isNull);
  });

  test('a validation answered after a size change keeps no plan', () async {
    final t = await make();
    await t.flow.shrinkFlow.scan();
    t.flow.shrinkFlow.pick(t.flow.shrinkFlow.candidates!.candidates.first);
    t.client.validateGate = Completer();
    final plan = t.flow.shrinkFlow.plan();
    expect(t.flow.shrinkFlow.validating, isTrue);
    t.flow.shrinkFlow.setSize(44 * d.gib);
    t.client.validateGate!.complete();
    expect(await plan, isNull);
    expect(t.state.selectedShrinkPlan, isNull);
    expect(t.flow.shrink, isNull);
    expect(t.flow.shrinkFlow.validating, isFalse);
    expect(t.flow.shrinkFlow.roBytes, 44 * d.gib);
  });

  test('a validation answered after leaving shrink keeps no plan', () async {
    final t = await make();
    await t.flow.shrinkFlow.scan();
    t.flow.shrinkFlow.pick(t.flow.shrinkFlow.candidates!.candidates.first);
    t.client.validateGate = Completer();
    final plan = t.flow.shrinkFlow.plan();
    t.state.updatePartitionMethod('full');
    t.state.updatePartitionMethod('shrink');
    t.client.validateGate!.complete();
    expect(await plan, isNull);
    expect(t.state.selectedShrinkPlan, isNull);
    expect(t.flow.shrink, isNull);
    expect(t.flow.shrinkFlow.validating, isFalse);
    expect(t.flow.shrinkFlow.picked, isNull);
  });

  test('a systems rescan drops the plan and the tick', () async {
    final t = await make();
    await t.flow.shrinkFlow.scan();
    expect(
      t.flow.shrinkFlow.pick(t.flow.shrinkFlow.candidates!.candidates.first),
      isTrue,
    );
    expect(await t.flow.shrinkFlow.plan(), isNull);
    t.flow.shrinkFlow.acknowledge(true);
    expect(t.flow.shrinkReady, isTrue);
    await t.flow.probeSystems();
    expect(t.state.selectedShrinkPlan, isNull);
    expect(t.flow.shrink, isNull);
    expect(t.flow.shrinkReady, isFalse);
  });
}
