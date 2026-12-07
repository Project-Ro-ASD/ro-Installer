import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/free_space_installation_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/screens/installing_screen.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/ring/ring.dart';

import '../../services/helper_client_test.dart' as f;
import 'harness.dart';

const _firstGap = 167772160; // start sector of the fixture's first free gap
const _lastGap = 356515840; // ... and of its second

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  /// The method question with free space picked, Devam not pressed yet.
  Future<InstallerState> show(WidgetTester tester, MethodClient probe) async {
    final state = await pumpDiskStep(
      tester,
      helper: probe,
      size: const Size(1600, 1400),
    );
    await openMethods(tester);
    await pickMethod(tester, 'free_space');
    return state;
  }

  testWidgets('free-space scan, cancel and approval retain a typed proposal', (
    tester,
  ) async {
    final probe = MethodClient();
    final state = await show(tester, probe);
    expect(state.partitionMethod, 'free_space');
    expect(state.selectedFreeSpacePlan, isNull);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    // One read for the layout ring, one for the scan.
    expect(probe.freePaths, ['/dev/vda', '/dev/vda']);
    expect(state.selectedFreeSpacePlan, isNotNull);
    expect(find.byKey(const ValueKey('free-$_firstGap')), findsOneWidget);
    expect(find.byKey(const ValueKey('free-$_lastGap')), findsOneWidget);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.textContaining('512 MiB FAT32'), findsOneWidget);
    expect(state.confirmedFreeSpacePlan, isNull);
    await tester.tap(find.text(state.t('cancel')));
    await tester.pumpAndSettle();
    expect(state.currentStep, 1);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await tester.tap(find.text(state.t('disk_free_space_confirm_action')));
    await tester.pumpAndSettle();
    expect(state.currentStep, 2);
    expect(state.confirmedFreeSpacePlan, same(state.selectedFreeSpacePlan));
    expect(state.confirmedDevice!.json, probe.freeValue.device.json);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('stale scan cannot replace a selection changed away and back', (
    tester,
  ) async {
    final ready = Completer<GptDiskSnapshot>();
    final probe = MethodClient()..freePending = ready.future;
    final state = await show(tester, probe);
    await tester.tap(primary);
    await tester.pump();
    state.updateDiskParams('/dev/vdb', 'btrfs', 'free_space');
    state.updateDiskParams('/dev/vda', 'btrfs', 'free_space');
    ready.complete(probe.freeValue);
    await tester.pumpAndSettle();
    expect(state.selectedFreeSpacePlan, isNull);
    expect(state.confirmedFreeSpacePlan, isNull);
    expect(find.text(state.t('disk_free_space_empty')), findsNothing);
    expect(find.byKey(const ValueKey('method-free_space')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets('changed mode invalidates an open free-space confirmation', (
    tester,
  ) async {
    final state = await show(tester, MethodClient());
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await tester.tap(primary);
    await tester.pumpAndSettle();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('free_space');
    await tester.tap(find.text(state.t('disk_free_space_confirm_action')));
    await tester.pumpAndSettle();
    expect(state.currentStep, 1);
    expect(state.confirmedFreeSpacePlan, isNull);
    expect(state.confirmedDevice, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  testWidgets(
    'install screen sends a compact free-space request and requires terminal success',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1300);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final snapshot = GptDiskSnapshot.fromJson(snapshotJson());
      final plan = FreeSpaceInstallationPlan.build(
        snapshot,
        snapshot.freeExtents.first,
      );
      final state = InstallerState(translations: catalog)
        ..selectedLanguage = 'en';
      state.updateDiskParams('/dev/vda', 'btrfs', 'free_space');
      state.selectFreeSpacePlan(plan);
      state.confirmFreeSpacePlan(plan, state.diskSelectionRevision);
      state.confirmedSystemsFingerprint = 'ab' * 32;
      final process = f.FakeHelperProcess(
        f.messages([
          {
            'protocolVersion': 2,
            'type': 'result',
            'operation': 'install-free-space',
            'ok': true,
            'installed': true,
          },
        ]),
      );
      var exported = false;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: InstallingScreen(
                helperClient: HelperClient(
                  protocolVersion: 2,
                  start: (_, _) async => process,
                ),
                exportSession:
                    ({
                      required startedAt,
                      required finishedAt,
                      required success,
                      required finalStatus,
                      required statusHistory,
                      required technicalLogs,
                      required installContext,
                    }) async {
                      exported = true;
                      expect(success, true);
                      return const InstallLogExportResult(success: true);
                    },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(exported, true);
      expect(find.text(state.t('install_badge_success')), findsOneWidget);
      final request = jsonDecode(process.sent);
      expect(request['operation'], 'install-free-space');
      expect(request['confirmedPlan'], plan.intentJson);
      expect(request['confirmDestructive'], true);
      expect(request['confirmedSystemsFingerprint'], 'ab' * 32);
      expect(request.containsKey('sourceSnapshot'), false);
      expect(request.containsKey('allocationGuids'), false);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );

  testWidgets('the method question names the largest free gap', (tester) async {
    final state = await show(tester, MethodClient());
    const bytes = (536870878 - _lastGap + 1) * 512;
    expect(
      find.text(state.t('method_free_sub', {'size': formatGb(bytes)})),
      findsOneWidget,
    );
  });

  testWidgets('a scan that finds no usable gap says so and stays', (
    tester,
  ) async {
    final probe = MethodClient()
      ..freeQueue.add(GptDiskSnapshot.fromJson(snapshotJson()));
    final state = await show(tester, probe);
    probe.freeValue = fullSnapshot();
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.text(state.t('disk_free_space_empty')), findsOneWidget);
    expect(find.byKey(const ValueKey('method-free_space')), findsOneWidget);
    expect(state.currentStep, 1);
  });

  testWidgets('a scan failure is shown inline and the question stays', (
    tester,
  ) async {
    final probe = MethodClient();
    final state = await show(tester, probe);
    probe.freeError = const HelperException('TIMEOUT');
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.textContaining('TIMEOUT'), findsOneWidget);
    expect(find.byKey(const ValueKey('method-free_space')), findsOneWidget);
    expect(state.selectedFreeSpacePlan, isNull);
  });

  testWidgets('tapping a free slice of the ring picks its plan', (
    tester,
  ) async {
    final state = await show(tester, MethodClient());
    await tester.tap(primary);
    await tester.pumpAndSettle();
    // The larger gap (the last one) is offered first.
    expect(state.selectedFreeSpacePlan!.selectedExtent.startSector, _lastGap);
    final ring = tester.widget<RoRing>(find.byType(RoRing));
    // Slices: efi, windows, free, windows, free.
    ring.onSegmentTap!(0);
    await tester.pump();
    expect(
      state.selectedFreeSpacePlan!.selectedExtent.startSector,
      _lastGap,
      reason: 'a partition selects nothing',
    );
    ring.onSegmentTap!(2);
    await tester.pumpAndSettle();
    expect(state.selectedFreeSpacePlan!.selectedExtent.startSector, _firstGap);
    tester.widget<RoRing>(find.byType(RoRing)).onSegmentTap!(4);
    await tester.pumpAndSettle();
    expect(state.selectedFreeSpacePlan!.selectedExtent.startSector, _lastGap);
  });

  group('exactly one free gap goes straight to the approval', () {
    testWidgets('approving confirms the plan and moves on', (tester) async {
      final probe = MethodClient()..freeValue = oneGapSnapshot();
      final state = await show(tester, probe);
      await tester.tap(primary);
      await tester.pumpAndSettle();
      expect(find.textContaining('512 MiB FAT32'), findsOneWidget);
      expect(find.byKey(const ValueKey('free-$_firstGap')), findsNothing);
      expect(state.confirmedFreeSpacePlan, isNull);
      await tester.tap(find.text(state.t('disk_free_space_confirm_action')));
      await tester.pumpAndSettle();
      expect(state.confirmedFreeSpacePlan, isNotNull);
      expect(state.confirmedFreeSpacePlan, same(state.selectedFreeSpacePlan));
      expect(state.currentStep, 2);
    });

    testWidgets('declining leaves nothing confirmed on the method question', (
      tester,
    ) async {
      final probe = MethodClient()..freeValue = oneGapSnapshot();
      final state = await show(tester, probe);
      await tester.tap(primary);
      await tester.pumpAndSettle();
      expect(find.textContaining('512 MiB FAT32'), findsOneWidget);
      await tester.tap(find.text(state.t('cancel')));
      await tester.pumpAndSettle();
      expect(state.confirmedFreeSpacePlan, isNull);
      expect(state.confirmedDevice, isNull);
      expect(state.currentStep, 1);
      expect(find.byKey(const ValueKey('method-free_space')), findsOneWidget);
    });
  });
}
