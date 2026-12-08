import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/manual_v2_selection.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/steps/install_step.dart';

import '../../services/helper_client_test.dart' as f;
import '../real_fonts.dart';
import 'harness.dart';
import 'manual_v2_harness.dart';

/// The old manual page's tests, ported to the manual v2 screen (list, edit
/// sheet, requirement box, ring). The role pickers (EFI, /boot, root) are
/// gone: the same ideas are asserted on partitions, mount points and the
/// "Öneri ile doldur" suggestion. See outputs/ui-review/manual-v2/progress.md
/// (Task 8) for which assertions changed and why.

/// The left region's own scroll position.
ScrollableState leftScroll(WidgetTester tester) =>
    tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('rehber-left')),
            matching: find.byType(Scrollable),
          )
          .first,
    );

/// An empty GPT disk (one big free range).
V2Probe emptyProbe() =>
    V2Probe(value: GptDiskSnapshot.fromJson(snapshotV2([])));

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  String rowText(WidgetTester tester, int id) => tester
      .widgetList<Text>(
        find.descendant(of: key('m2-row-$id'), matching: find.byType(Text)),
      )
      .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
      .join(' | ');

  testWidgets(
    'manual proposal validates before confirmation and sends only typed intent',
    (tester) async {
      final probe = V2Probe();
      final state = await showManual(tester, probe);
      expect(state.partitionMethod, 'manual');
      // The question scans as it opens; nothing is chosen yet.
      expect(probe.calls, ['probe', 'describe']);
      expect(state.selectedManualV2, isNull);
      await fill(tester);
      final selection = state.selectedManualV2!;
      expect(state.confirmedManualV2, isNull);
      await devam(tester);
      // The helper admitted the plan on Devam, before the Summary; it was
      // sent the typed request only (the snapshot travels separately).
      expect(probe.calls.last, 'validate');
      expect(probe.validated.single.request.json, selection.plan.request.json);
      expect(probe.validated.single.request.json.keys, {
        'schemaVersion',
        'mode',
        'newTable',
        'operations',
      });
      expect(find.byKey(const ValueKey('summary-erase-check')), findsNothing);
      await leaveSummary(tester);
      expect(state.currentStep, 1);
      expect(state.confirmedManualV2, isNull);
      await devam(tester);
      await approveSummary(tester);
      expect(state.currentStep, 2);
      expect(identical(state.confirmedManualV2, state.selectedManualV2), true);
      expect(state.confirmedManualV2!.validation, isNotNull);
    },
  );

  testWidgets('invalid or overlapping new ranges revoke the proposal', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    expect(state.selectedManualV2, isNotNull);
    // Give /boot the root's mount point: the same place twice.
    await tapKey(tester, 'm2-row-4');
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/');
    await saveSheet(tester);
    expect(state.selectedManualV2, isNull);
    expect(state.confirmedManualV2, isNull);
    expect(find.byKey(const ValueKey('m2-req-m2_req_dup_err')), findsOneWidget);
    expect(find.text(state.t('m2_req_dup_ok')), findsNothing);
    // Putting it back repairs the plan.
    await tapKey(tester, 'm2-row-4');
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/boot');
    await saveSheet(tester);
    expect(state.selectedManualV2, isNotNull);
  });

  testWidgets('pending inventory cannot survive a mode revision', (
    tester,
  ) async {
    final probe = V2Probe(), pending = Completer<DiskTableSnapshot>();
    final state = await pumpDiskStep(tester, helper: probe);
    await openMethods(tester);
    await pickMethod(tester, 'manual');
    probe.pending = pending.future;
    // Devam opens the question, which starts the scan.
    await tester.tap(primary);
    await tester.pump();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    pending.complete(probe.value);
    await tester.pumpAndSettle();
    expect(state.selectedManualV2, isNull);
    expect(find.byKey(const ValueKey('m2-requirements')), findsNothing);
  });

  testWidgets('helper refusal never opens an approval dialog', (tester) async {
    final probe = V2Probe()
      ..validationError = const HelperException(
        'INVALID_REQUEST',
        'Manual plan refused: dirty 3',
      );
    final state = await showManual(tester, probe);
    await fill(tester);
    await devam(tester);
    // The press reached the helper's admission, which refused.
    expect(probe.calls.last, 'validate');
    expect(state.currentStep, 1);
    expect(state.confirmedManualV2, isNull);
    expect(summaryAction, findsNothing);
    expect(find.byKey(const ValueKey('m2-error')), findsOneWidget);
  });

  for (final entry in {
    'Manual plan refused: occupied_esp 1': 'm2_refuse_occupied_esp',
    'Manual plan refused: esp_space 1': 'm2_refuse_esp_space',
    'Manual plan refused: esp_unusable 1': 'm2_refuse_esp_unusable',
    'Manual plan refused: other_os 3': 'm2_refuse_other_os',
    'Manual plan refused: hibernated 3': 'm2_refuse_hibernated',
    'Manual plan refused: shares_boot_dir 1': 'm2_refuse_shares_boot_dir',
    'Manual plan refused: dirty 3': 'm2_refuse_dirty',
    'Manual plan refused: inuse_unknown 2': 'm2_refuse_other',
  }.entries) {
    testWidgets('manual ESP refusal "${entry.value}" is explained', (
      tester,
    ) async {
      final probe = V2Probe()
        ..validationError = HelperException('INVALID_REQUEST', entry.key);
      final state = await showManual(tester, probe);
      await fill(tester);
      await devam(tester);
      final number = RegExp(r' (\d+)$').firstMatch(entry.key)!.group(1);
      final text = tester.widget<Text>(find.byKey(const ValueKey('m2-error')));
      if (entry.value == 'm2_refuse_other') {
        // Unknown codes are the generic helper error, with the code.
        expect(text.data, contains('INVALID_REQUEST'));
      } else {
        expect(text.data, state.t(entry.value, {'part': '/dev/vda$number'}));
      }
      expect(find.text(state.t('manual_confirm')), findsNothing);
      expect(state.currentStep, 1);
    });
  }

  testWidgets('away and back invalidates a pending manual validation', (
    tester,
  ) async {
    final probe = V2Probe(), pending = Completer<void>();
    final state = await showManual(tester, probe);
    await fill(tester);
    probe.validating = pending.future;
    await tester.tap(primary);
    await tester.pump();
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text(state.t('manual_confirm')), findsNothing);
    expect(summaryAction, findsNothing);
    expect(state.confirmedManualV2, isNull);
    expect(state.selectedManualV2?.validation, isNull);
  });

  testWidgets(
    'existing EFI defaults to preservation and formatting is explicit',
    (tester) async {
      final probe = V2Probe(value: linuxDisk());
      final state = await showManual(tester, probe);
      // The old system's root goes (marked deleted) so there is room.
      await selectRow(tester, 2);
      await tapKey(tester, 'm2-delete');
      await selectRow(tester, 3);
      await tapKey(tester, 'm2-delete');
      await fill(tester);
      final ops = state.selectedManualV2!.plan.request.operations;
      final efi = ops.firstWhere((o) => o.mountPoint == '/boot/efi');
      expect(efi.kind.name, 'keep', reason: 'the EFI partition is reused');
      expect(rowText(tester, 1), contains(state.t('m2_badge_keep')));
      // Erasing an existing partition is never a default.
      expect(ops.where((o) => o.kind.name == 'format'), isEmpty);
      final revision = state.diskSelectionRevision;
      await selectRow(tester, 1);
      await openEdit(tester);
      await tapKey(tester, 'm2-format');
      expect(find.byKey(const ValueKey('m2-format-note')), findsOneWidget);
      await saveSheet(tester);
      final after = state.selectedManualV2!.plan.request.operations;
      expect(
        after.firstWhere((o) => o.mountPoint == '/boot/efi').kind.name,
        'format',
      );
      expect(state.diskSelectionRevision, greaterThan(revision));
      expect(state.confirmedManualV2, isNull);
    },
  );
}
