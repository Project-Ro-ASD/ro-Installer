import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/disk_flow_controller.dart';
import 'package:ro_installer/ui/flow/manual_flow.dart';
import 'package:ro_installer/widgets/manual_plan_editor.dart';
import 'disk_flow_controller_test.dart' as d;

/// A snapshot with an existing ESP, /boot and root candidates.
GptDiskSnapshot planSnapshot() => GptDiskSnapshot.fromJson(
  (jsonDecode(
            File(
              'test/fixtures/manual_installation_plan_v1.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>)['snapshot']
      as Map<String, dynamic>,
);

/// [d.FakeClient] with the manual description of the manual screen test's
/// probe: every possible partition is a usable, unlabelled filesystem. A
/// probe can fail first.
class ManualClient extends d.FakeClient {
  final probeErrors = <HelperException>[];
  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) {
    if (probeErrors.isNotEmpty) {
      freeCalls++;
      return Future.error(probeErrors.removeAt(0));
    }
    return super.probeFreeSpace(disk);
  }

  int describeCalls = 0;
  @override
  Future<Map<int, ManualCandidate>> describeManualCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    describeCalls++;
    final parts = snapshot.partitions.where(ManualCandidate.possible).toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    return ManualCandidate.listFromJson([
      for (final p in parts)
        {
          'number': p.number,
          'state': 'known',
          'fileSystem': p.typeGuid == ManualInstallationPlan.espTypeGuid
              ? 'vfat'
              : 'ext4',
          'label': null,
          'usable': true,
        },
    ], snapshot);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  Future<({InstallerState state, DiskFlowController flow, ManualClient client})>
  make() async {
    final FakeCommandRunner r = d.lsblk([d.disk('vda'), d.disk('vdb')]);
    CommandRunner.setInstance(r);
    final state = InstallerState(translations: catalog)..nextStep();
    final client = ManualClient();
    final flow = DiskFlowController(
      state: state,
      helperClient: client,
      diskService: DiskService(commandRunner: r),
    );
    await flow.loadDisks();
    state.updatePartitionMethod('manual');
    return (state: state, flow: flow, client: client);
  }

  test(
    'defaults: three roles in one gap are ESP, /boot, rest = root',
    () async {
      final t = await make();
      final m = t.flow.manualFlow;
      expect(await m.scan(), isNull);
      expect(m.snapshot, isNotNull);
      expect(m.loading, isFalse);
      expect(m.invalid, isFalse);
      // This fixture's ESP has attributes set: nothing existing is possible.
      expect(t.client.describeCalls, 0);
      final gap = m.selected('esp')!;
      expect(gap, startsWith('gap:'));
      expect(m.selected('boot'), gap);
      expect(m.selected('root'), gap);
      for (final role in ManualFlow.roles) {
        expect(m.typed(role), isFalse);
      }
      int n(String text) => int.parse(text);
      expect(m.size('esp'), '512');
      expect(m.size('boot'), '2048');
      expect(n(m.start('boot')), n(m.start('esp')) + 512);
      expect(n(m.start('root')), n(m.start('boot')) + 2048);
      // Root takes the rest of the gap, to the last whole MiB.
      final extent = m.snapshot!.freeExtents[int.parse(gap.split(':').last)];
      final gapEnd = (extent.endSector + 1) ~/ 2048;
      expect(n(m.start('root')) + n(m.size('root')), gapEnd);
      // The state holds the same plan.
      final plan = t.state.selectedManualPlan!;
      expect(plan.parts.every((p) => p.isNew), isTrue);
      expect(plan.esp.startSector, n(m.start('esp')) * 2048);
      expect(plan.root.endSector, gapEnd * 2048 - 1);
    },
  );

  test('a typed range survives choosing another role\'s target', () async {
    final t = await make();
    t.client.freeValue = planSnapshot();
    final m = t.flow.manualFlow;
    expect(await m.scan(), isNull);
    expect(t.client.describeCalls, 1);
    // The readable ESP is kept, not formatted.
    expect(m.selected('esp'), 'existing:1');
    expect(m.formatEsp, isFalse);
    final gap = m.selected('root')!;
    m.choose('boot', 'existing:8');
    final start = int.parse(m.start('root'));
    // Leaves 3000 MiB free before the root partition.
    m.type('root', 'start', '${start + 3000}');
    m.type('root', 'size', '41000');
    expect(m.typed('root'), isTrue);
    expect(t.state.selectedManualPlan, isNotNull);
    m.choose('boot', gap);
    expect(m.start('root'), '${start + 3000}');
    expect(m.size('root'), '41000');
    expect(m.start('boot'), isNot('${start + 3000}'));
    expect(m.typed('boot'), isFalse);
    expect(t.state.selectedManualPlan!.boot.isNew, isTrue);
    // Away again: still kept.
    m.choose('boot', 'existing:8');
    expect(m.size('root'), '41000');
    // The same choice once more is no move at all.
    m.choose('root', gap);
    expect(m.size('root'), '41000');
    expect(m.typed('root'), isTrue);
  });

  test('typing nonsense voids the plan and marks it invalid', () async {
    final t = await make();
    final m = t.flow.manualFlow;
    await m.scan();
    m.type('root', 'size', '1');
    expect(m.invalid, isTrue);
    expect(t.state.selectedManualPlan, isNull);
    m.type('root', 'size', '40960');
    expect(m.invalid, isFalse);
    expect(t.state.selectedManualPlan, isNotNull);
  });

  test('formatting the kept ESP is explicit', () async {
    final t = await make();
    t.client.freeValue = planSnapshot();
    final m = t.flow.manualFlow;
    await m.scan();
    expect(t.state.selectedManualPlan!.esp.formatOnInstall, isFalse);
    m.setFormatEsp(true);
    expect(m.formatEsp, isTrue);
    expect(t.state.selectedManualPlan!.esp.formatOnInstall, isTrue);
    // Another ESP target forgets the tick.
    m.choose('esp', 'existing:1');
    expect(m.formatEsp, isTrue);
    m.choose('esp', null);
    expect(m.formatEsp, isFalse);
  });

  test('a scan answered after a disk switch is dropped', () async {
    final t = await make();
    final m = t.flow.manualFlow;
    t.client.freeAnswer = Completer();
    final scan = m.scan();
    expect(m.loading, isTrue);
    t.state.selectDisk(t.flow.disks[1]);
    t.client.freeAnswer!.complete(t.client.freeValue);
    expect(await scan, isNull);
    expect(m.snapshot, isNull);
    expect(m.loading, isFalse);
    expect(m.selected('root'), isNull);
    expect(t.state.selectedManualPlan, isNull);
  });

  test(
    'a scan answered after leaving and re-entering manual is dropped',
    () async {
      final t = await make();
      final m = t.flow.manualFlow;
      t.client.freeAnswer = Completer();
      final scan = m.scan();
      t.state.updatePartitionMethod('full');
      t.state.updatePartitionMethod('manual');
      t.client.freeAnswer!.complete(t.client.freeValue);
      expect(await scan, isNull);
      expect(m.snapshot, isNull);
      expect(m.loading, isFalse);
      expect(m.selected('root'), isNull);
      expect(t.state.selectedManualPlan, isNull);
    },
  );

  test('an old scan does not end the loading of the next one', () async {
    final t = await make();
    final m = t.flow.manualFlow;
    final first = Completer<GptDiskSnapshot>();
    t.client.freeAnswer = first;
    final a = m.scan();
    t.state.updatePartitionMethod('full');
    t.state.updatePartitionMethod('manual');
    final second = Completer<GptDiskSnapshot>();
    t.client.freeAnswer = second;
    final b = m.scan();
    expect(m.loading, isTrue);
    first.complete(t.client.freeValue);
    await a;
    expect(m.loading, isTrue);
    second.complete(t.client.freeValue);
    await b;
    expect(m.loading, isFalse);
    expect(m.snapshot, isNotNull);
  });

  test('leaving manual forgets typed values and choices', () async {
    final t = await make();
    final m = t.flow.manualFlow;
    await m.scan();
    m.type('root', 'size', '41000');
    t.state.updatePartitionMethod('full');
    expect(m.snapshot, isNull);
    expect(m.typed('root'), isFalse);
    expect(m.size('root'), '');
    expect(m.selected('root'), isNull);
  });

  test('a BUSY probe is retried', () async {
    final t = await make();
    final m = t.flow.manualFlow;
    t.client.probeErrors.add(const HelperException('BUSY'));
    final calls = t.client.freeCalls;
    expect(await m.scan(), isNull);
    expect(t.client.freeCalls - calls, 2);
    expect(m.snapshot, isNotNull);
    expect(t.state.selectedManualPlan, isNotNull);
  });

  test('a failed scan returns the error for the same revision', () async {
    final t = await make();
    final m = t.flow.manualFlow;
    t.client.probeErrors.add(const HelperException('NOT_GPT'));
    final error = await m.scan();
    expect(error?.code, 'NOT_GPT');
    expect(m.snapshot, isNull);
    expect(m.loading, isFalse);
  });

  testWidgets('the editor shows the flow\'s ranges and keeps the caret', (
    tester,
  ) async {
    final t = await tester.runAsync(make);
    final m = t!.flow.manualFlow;
    await tester.runAsync(m.scan);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ManualPlanEditor(flow: t.flow, showGuide: false),
          ),
        ),
      ),
    );
    TextEditingController field(String key) => tester
        .widget<TextField>(find.byKey(ValueKey('manual-$key')))
        .controller!;
    expect(find.text(t.state.t('disk_free_space_probe')), findsNothing);
    expect(field('root-start').text, m.start('root'));
    expect(field('root-size').text, m.size('root'));
    await tester.enterText(
      find.byKey(const ValueKey('manual-root-size')),
      '41000',
    );
    await tester.pump();
    expect(m.size('root'), '41000');
    expect(m.typed('root'), isTrue);
    // Not written back: a rewrite would collapse the caret to -1.
    expect(
      field('root-size').selection,
      const TextSelection.collapsed(offset: 5),
    );
    // The field follows the flow without the page rebuilding it: a new
    // scan forgets the typed size.
    final before = m.size('boot');
    await tester.runAsync(m.scan);
    await tester.pump();
    expect(m.typed('root'), isFalse);
    expect(field('root-size').text, isNot('41000'));
    expect(field('root-size').text, m.size('root'));
    expect(field('boot-size').text, before);
  });
}
