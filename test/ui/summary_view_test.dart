import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/approval.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import 'package:ro_installer/ui/flow/summary_view.dart';
import 'package:ro_installer/widgets/manual_plan_editor.dart';
import 'package:ro_installer/widgets/replace_partition_picker.dart';
import 'package:ro_installer/widgets/shrink_partition_picker.dart';

import 'disk_flow_controller_test.dart' as d;
import 'methods/harness.dart' as m;
import 'replace_flow_test.dart' as rf;
import 'shrink_flow_test.dart' as sf;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  Future<({InstallerState state, DiskFlowController flow})> make(
    HelperClient client,
    String method,
  ) async {
    final runner = d.lsblk([d.disk('vda'), d.disk('vdb')]);
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog)..nextStep();
    final flow = DiskFlowController(
      state: state,
      helperClient: client,
      diskService: DiskService(commandRunner: runner),
    );
    await flow.loadDisks();
    state.updatePartitionMethod(method);
    return (state: state, flow: flow);
  }

  Future<({InstallerState state, DiskFlowController flow})> full() async {
    final client = m.MethodClient(
      systems: [
        m.scanOf([
          m.systemJson('windows', 'Windows 11', '/dev/vda', 3),
          m.systemJson('linux', 'Other disk', '/dev/vdb', 2),
        ], fingerprint: 'cd'),
      ],
    );
    return make(client, 'full');
  }

  Future<({InstallerState state, DiskFlowController flow})> free() async {
    final t = await make(m.MethodClient(), 'free_space');
    expect(await t.flow.scanFreeSpace(), isNull);
    return t;
  }

  Future<({InstallerState state, DiskFlowController flow})> manual({
    required bool formatKept,
  }) async {
    final t = await free();
    final f = t.state.selectedFreeSpacePlan!;
    t.state.updatePartitionMethod('manual');
    final plan = formatKept
        ? ManualInstallationPlan.fromJson(
            jsonDecode(
              File(
                'test/fixtures/manual_installation_plan_v1.json',
              ).readAsStringSync(),
            ),
          )
        : ManualInstallationPlan.build(
            snapshot: f.snapshot,
            esp: ManualPartitionChoice.create(
              startSector: f.espStart,
              endSector: f.espEnd,
            ),
            boot: ManualPartitionChoice.create(
              startSector: f.bootStart,
              endSector: f.bootEnd,
            ),
            root: ManualPartitionChoice.create(
              startSector: f.rootStart,
              endSector: f.rootEnd,
            ),
          );
    expect(t.state.selectManualPlan(plan), isTrue);
    return t;
  }

  Future<({InstallerState state, DiskFlowController flow})> replace() async {
    final t = await make(rf.ReplaceClient(), 'replace');
    await t.flow.replaceFlow.scan();
    final candidate = t.flow.replaceFlow.candidates!.candidates.firstWhere(
      (c) => c.selectable,
    );
    expect(await t.flow.replaceFlow.choose(candidate), isNull);
    return t;
  }

  Future<({InstallerState state, DiskFlowController flow})> shrink() async {
    final t = await make(sf.ShrinkClient(), 'shrink');
    await t.flow.shrinkFlow.scan();
    t.flow.shrinkFlow.pick(t.flow.shrinkFlow.candidates!.candidates.first);
    expect(await t.flow.shrinkFlow.plan(), isNull);
    return t;
  }

  List<String> texts(SummaryView v) => [for (final l in v.lines) l.text];

  group('summary for each method has the dialog facts', () {
    test('full disk', () async {
      final t = await full();
      final v = summaryFor(t.state, t.flow)!;
      const disk = '/dev/vda (256.0 GiB)';
      expect(texts(v), [
        t.state.t('disk_danger_confirm_body', {'disk': disk}),
        t.state.t('disk_full_plan_summary'),
      ]);
      expect(v.erased.map((s) => s.label), ['Windows 11']);
      expect(v.diskBytes, 256 * d.gib);
      expect(v.systemsFingerprint, m.fp('cd'));
      expect(v.planRef, isNull);
      expect(v.actionKey, 'summary_action_erase');
      expect(v.tick, SummaryTick.erase);
    });

    test('free space', () async {
      final t = await free();
      final plan = t.state.selectedFreeSpacePlan!;
      final v = summaryFor(t.state, t.flow)!;
      final gib =
          ((plan.selectedExtent.endSector -
                      plan.selectedExtent.startSector +
                      1) *
                  plan.snapshot.logicalSectorBytes /
                  (1024 * 1024 * 1024))
              .toStringAsFixed(1);
      expect(texts(v), [
        t.state.t('disk_free_space_confirm_body', {
          'disk': plan.snapshot.device.path,
          'size': '$gib GiB',
          'efi': '512 MiB FAT32',
        }),
      ]);
      expect(v.actionKey, 'summary_action_install');
      expect(v.tick, isNull);
      expect(v.planRef, same(plan));
    });

    test('shrink', () async {
      final t = await shrink();
      final selection = t.flow.shrink!;
      final v = summaryFor(t.state, t.flow)!;
      expect(texts(v), [
        ...shrinkLayoutLines(t.state, selection.plan),
        ...shrinkNoteLines(t.state, selection),
      ]);
      expect(v.actionKey, 'shrink_install');
      expect(v.planRef, same(selection.plan));
    });

    test('replace', () async {
      final t = await replace();
      final selection = t.flow.replace!;
      final v = summaryFor(t.state, t.flow)!;
      expect(texts(v), [
        ...replaceLayoutLines(t.state, selection.plan),
        ...replaceSystemWarnings(t.state, selection.candidate),
        ...replaceNoteLines(t.state, selection),
        ...replaceLeftoverLines(t.state, selection.plan),
      ]);
      expect(v.actionKey, 'replace_install');
      expect(v.planRef, same(selection.plan));
    });

    test('shrink and replace open with the dialog body sentence', () async {
      final s = await shrink();
      final ssel = s.flow.shrink!;
      expect(
        summaryFor(s.state, s.flow)!.intro,
        s.state.t('shrink_confirm_body', {
          'disk': ssel.plan.snapshot.device.path,
          'label': shrinkLabel(ssel.candidate),
          'size': replaceSize(ssel.candidate.sizeBytes),
          'keep': replaceSize(ssel.plan.shrunk.targetBytes),
          'ro': replaceSize(ssel.roBytes),
        }),
      );
      final r = await replace();
      final rsel = r.flow.replace!;
      expect(
        summaryFor(r.state, r.flow)!.intro,
        r.state.t('replace_confirm_body', {
          'disk': rsel.plan.snapshot.device.path,
          'label': replaceLabel(rsel.candidate),
          'size': replaceSize(rsel.candidate.sizeBytes),
        }),
      );
      final f = await full();
      expect(summaryFor(f.state, f.flow)!.intro, isNull);
      final fr = await free();
      expect(summaryFor(fr.state, fr.flow)!.intro, isNull);
    });

    test('manual', () async {
      final t = await manual(formatKept: true);
      final plan = t.state.selectedManualPlan!;
      final v = summaryFor(t.state, t.flow)!;
      expect(texts(v), [
        plan.snapshot.device.path,
        'EFI: ${manualRoleLine(t.state, plan, plan.esp)}',
        '/boot: ${manualRoleLine(t.state, plan, plan.boot)}',
        'Root: ${manualRoleLine(t.state, plan, plan.root)}',
        ...manualPlanWarnings(plan).map(t.state.t),
      ]);
      expect(v.actionKey, 'manual_install');
      expect(v.planRef, same(plan));
    });
  });

  group('tick per method', () {
    test('full asks to erase', () async {
      final t = await full();
      expect(summaryFor(t.state, t.flow)!.tick, SummaryTick.erase);
    });
    test('free space asks nothing', () async {
      final t = await free();
      expect(summaryFor(t.state, t.flow)!.tick, isNull);
    });
    test('shrink asks the backup tick', () async {
      final t = await shrink();
      expect(summaryFor(t.state, t.flow)!.tick, SummaryTick.backup);
    });
    test('replace asks the replace tick', () async {
      final t = await replace();
      expect(summaryFor(t.state, t.flow)!.tick, SummaryTick.replace);
    });
    test('manual with only new partitions asks nothing', () async {
      final t = await manual(formatKept: false);
      final v = summaryFor(t.state, t.flow)!;
      expect(v.tick, isNull);
      expect(v.actionKey, 'summary_action_install');
    });
    test('manual formatting a kept partition asks to erase', () async {
      final t = await manual(formatKept: true);
      expect(summaryFor(t.state, t.flow)!.tick, SummaryTick.erase);
    });
  });

  group('readiness', () {
    test(
      'ignores the replace and shrink ticks, as the controller says',
      () async {
        final r = await replace();
        expect(r.flow.canContinue, isFalse);
        expect(summaryFor(r.state, r.flow), isNotNull);
        final s = await shrink();
        expect(s.flow.canContinue, isFalse);
        expect(summaryFor(s.state, s.flow), isNotNull);
      },
    );

    test('is null before a plan is selected and while scanning', () async {
      final t = await make(m.MethodClient(), 'manual');
      expect(summaryFor(t.state, t.flow), isNull);
      final r = await make(rf.ReplaceClient(), 'replace');
      expect(summaryFor(r.state, r.flow), isNull);
      final s = await make(sf.ShrinkClient(), 'shrink');
      expect(summaryFor(s.state, s.flow), isNull);
    });

    test('is null once a systems rescan dropped the pick', () async {
      final t = await replace();
      await t.flow.probeSystems();
      expect(summaryFor(t.state, t.flow), isNull);
    });

    test('a ready flow is summarised whenever it could continue', () async {
      final t = await full();
      expect(t.flow.canContinue, isTrue);
      expect(summaryFor(t.state, t.flow), isNotNull);
    });
  });

  group('matches', () {
    DeviceIdentity identity(int size) => DeviceIdentity(
      path: '/dev/vda',
      majorMinor: '252:0',
      size: size,
      diskSequence: 11,
    );

    test('full disk: same size and erased systems', () async {
      final t = await full();
      final v = summaryFor(t.state, t.flow)!;
      FullDiskApproval req(int size, List<DetectedSystem> erased) =>
          FullDiskApproval(
            identity: identity(size),
            isSafe: false,
            erasedSystems: erased,
          );
      expect(
        v.matches(req(256 * d.gib, t.flow.erasedSystems(t.flow.systems!))),
        isTrue,
      );
      expect(v.matches(req(128 * d.gib, v.erased)), isFalse);
      expect(v.matches(req(256 * d.gib, const [])), isFalse);
      expect(
        v.matches(req(256 * d.gib, [...v.erased, ...t.flow.systems!.systems])),
        isFalse,
      );
      expect(v.matches(const LiveTargetNotice()), isFalse);
    });

    test('plans match by identity only', () async {
      final f = await free();
      final fv = summaryFor(f.state, f.flow)!;
      final fp = f.state.selectedFreeSpacePlan!;
      expect(fv.matches(FreeSpaceApproval(fp)), isTrue);
      expect(fv.matches(const LiveTargetNotice()), isFalse);

      final r = await replace();
      final rv = summaryFor(r.state, r.flow)!;
      final sel = r.flow.replace!;
      expect(rv.matches(ReplaceApproval(sel, sel.plan)), isTrue);
      expect(rv.matches(ReplaceApproval(sel, sel.plan)), isTrue);

      final s = await shrink();
      final sv = summaryFor(s.state, s.flow)!;
      final ssel = s.flow.shrink!;
      expect(sv.matches(ShrinkApproval(ssel, ssel.plan)), isTrue);

      final mn = await manual(formatKept: true);
      final mv = summaryFor(mn.state, mn.flow)!;
      expect(mv.matches(ManualApproval(mn.state.selectedManualPlan!)), isTrue);

      // Another plan object, even an equal one, is not what was shown.
      final other = await free();
      expect(
        fv.matches(FreeSpaceApproval(other.state.selectedFreeSpacePlan!)),
        isFalse,
      );
      final otherManual = await manual(formatKept: true);
      expect(
        mv.matches(ManualApproval(otherManual.state.selectedManualPlan!)),
        isFalse,
      );
      final otherReplace = await replace();
      expect(
        rv.matches(
          ReplaceApproval(
            otherReplace.flow.replace!,
            otherReplace.flow.replace!.plan,
          ),
        ),
        isFalse,
      );
      final otherShrink = await shrink();
      expect(
        sv.matches(
          ShrinkApproval(
            otherShrink.flow.shrink!,
            otherShrink.flow.shrink!.plan,
          ),
        ),
        isFalse,
      );
      // And a request of another kind is never a match.
      expect(sv.matches(ReplaceApproval(sel, sel.plan)), isFalse);
      expect(rv.matches(ShrinkApproval(ssel, ssel.plan)), isFalse);
    });
  });

  test('a live disk is blocked', () async {
    final t = await full();
    expect(summaryFor(t.state, t.flow)!.liveBlocked, isFalse);
    t.state.selectedDiskDetails!['isLive'] = true;
    final v = summaryFor(t.state, t.flow)!;
    expect(v.liveBlocked, isTrue);
    expect(v.matches(const LiveTargetNotice()), isFalse);
  });
}
