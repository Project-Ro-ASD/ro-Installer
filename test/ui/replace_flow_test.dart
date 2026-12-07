import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/replace_candidate.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import '../models/replace_installation_plan_test.dart' as r;
import '../services/replace_helper_client_test.dart' as h;
import 'disk_flow_controller_test.dart' as d;

/// [d.FakeClient] with the replace calls answered from
/// `replace_plan_v1.json`; a test can hold one back or make it fail first.
class ReplaceClient extends d.FakeClient {
  ReplaceClient() {
    freeValue = r.snapshotOf(fixture);
  }
  final fixture = r.fixture();
  final describeErrors = <HelperException>[];
  int describeCalls = 0;
  Completer<void>? validateGate;

  @override
  Future<ReplaceCandidates> describeReplaceCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    describeCalls++;
    if (describeErrors.isNotEmpty) throw describeErrors.removeAt(0);
    final v = h.description();
    return ReplaceCandidates.fromJson(
      v['candidates'],
      v['esp'],
      v['espReason'],
      snapshot,
    );
  }

  @override
  Future<ReplaceInstallationPlan> validateReplacePlan(
    GptDiskSnapshot snapshot,
    ReplaceCandidate candidate, {
    required String systemsFingerprint,
  }) async {
    await validateGate?.future;
    return ReplaceInstallationPlan.fromHelper(fixture['plan'], snapshot);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  Future<
    ({InstallerState state, DiskFlowController flow, ReplaceClient client})
  >
  make() async {
    final FakeCommandRunner runner = d.lsblk([d.disk('vda'), d.disk('vdb')]);
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = ReplaceClient();
    final flow = DiskFlowController(
      state: state,
      helperClient: client,
      diskService: DiskService(commandRunner: runner),
    );
    await flow.loadDisks();
    state.updatePartitionMethod('replace');
    return (state: state, flow: flow, client: client);
  }

  ReplaceCandidate selectable(DiskFlowController flow) =>
      flow.replaceFlow.candidates!.candidates.firstWhere((c) => c.selectable);

  test('a scan answered after a disk switch is dropped', () async {
    final t = await make();
    t.client.freeAnswer = Completer();
    final scan = t.flow.replaceFlow.scan();
    expect(t.flow.replaceFlow.loading, isTrue);
    t.state.selectDisk(t.flow.disks[1]);
    t.client.freeAnswer!.complete(t.client.freeValue);
    expect(await scan, isNull);
    expect(t.flow.replaceFlow.candidates, isNull);
    expect(t.flow.replaceFlow.snapshot, isNull);
    expect(t.flow.replaceFlow.loading, isFalse);
  });

  test(
    'a scan answered after leaving and re-entering replace is dropped',
    () async {
      final t = await make();
      t.client.freeAnswer = Completer();
      final scan = t.flow.replaceFlow.scan();
      t.state.updatePartitionMethod('full');
      t.state.updatePartitionMethod('replace');
      t.client.freeAnswer!.complete(t.client.freeValue);
      expect(await scan, isNull);
      expect(t.flow.replaceFlow.candidates, isNull);
      expect(t.flow.replaceFlow.loading, isFalse);
    },
  );

  test('an old scan does not end the loading of the next one', () async {
    final t = await make();
    final first = Completer<GptDiskSnapshot>();
    t.client.freeAnswer = first;
    final a = t.flow.replaceFlow.scan();
    t.state.updatePartitionMethod('full');
    t.state.updatePartitionMethod('replace');
    final second = Completer<GptDiskSnapshot>();
    t.client.freeAnswer = second;
    final b = t.flow.replaceFlow.scan();
    first.complete(t.client.freeValue);
    await a;
    expect(t.flow.replaceFlow.loading, isTrue);
    second.complete(t.client.freeValue);
    await b;
    expect(t.flow.replaceFlow.loading, isFalse);
    expect(t.flow.replaceFlow.candidates, isNotNull);
  });

  test('a BUSY describe is retried', () async {
    final t = await make();
    t.client.describeErrors.add(const HelperException('BUSY'));
    expect(await t.flow.replaceFlow.scan(), isNull);
    expect(t.flow.replaceFlow.candidates, isNotNull);
    expect(t.client.describeCalls, 2);
  });

  test('a choice answered after a disk switch is dropped', () async {
    final t = await make();
    await t.flow.replaceFlow.scan();
    final candidate = selectable(t.flow);
    t.client.validateGate = Completer();
    final choose = t.flow.replaceFlow.choose(candidate);
    expect(t.flow.replaceFlow.validating, candidate.number);
    t.state.selectDisk(t.flow.disks[1]);
    t.client.validateGate!.complete();
    expect(await choose, isNull);
    expect(t.state.selectedReplacePlan, isNull);
    expect(t.flow.replace, isNull);
    expect(t.flow.replaceFlow.validating, isNull);
    expect(t.flow.replaceFlow.candidates, isNull);
  });

  test(
    'a choice answered after leaving and re-entering replace is dropped',
    () async {
      final t = await make();
      await t.flow.replaceFlow.scan();
      t.client.validateGate = Completer();
      final choose = t.flow.replaceFlow.choose(selectable(t.flow));
      t.state.updatePartitionMethod('full');
      t.state.updatePartitionMethod('replace');
      t.client.validateGate!.complete();
      expect(await choose, isNull);
      expect(t.state.selectedReplacePlan, isNull);
      expect(t.flow.replace, isNull);
      expect(t.flow.replaceFlow.validating, isNull);
    },
  );

  test('a systems rescan drops the pick and the tick', () async {
    final t = await make();
    await t.flow.replaceFlow.scan();
    expect(await t.flow.replaceFlow.choose(selectable(t.flow)), isNull);
    expect(t.flow.replace?.plan, same(t.state.selectedReplacePlan));
    t.flow.replaceFlow.acknowledge(true);
    expect(t.flow.replaceReady, isTrue);
    await t.flow.probeSystems();
    expect(t.flow.replace, isNull);
    expect(t.state.selectedReplacePlan, isNull);
    expect(t.flow.replaceReady, isFalse);
  });
}
