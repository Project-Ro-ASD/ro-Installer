import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_selection.dart';
import 'package:ro_installer/models/manual_v2_validation.dart';
import 'package:ro_installer/ui/tokens.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_log_export_service.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';
import 'package:ro_installer/ui/format.dart';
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
    'Manual plan refused: lvm_raid 2': 'm2_refuse_lvm_raid',
    'Manual plan refused: kept_not_empty 2': 'm2_refuse_kept_not_empty',
    'Manual plan refused: kept_uuid_duplicate 2':
        'm2_refuse_kept_uuid_duplicate',
    'Manual plan refused: kept_features 2': 'm2_refuse_kept_features',
    'Manual plan refused: kept_in_use 2': 'm2_refuse_kept_in_use',
    'Manual plan refused: kept_resized 2': 'm2_refuse_kept_resized',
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

  testWidgets('three roles in one gap default to ESP, /boot, rest = root', (
    tester,
  ) async {
    final state = await showManual(tester, emptyProbe());
    await fill(tester);
    final plan = state.selectedManualV2!.plan;
    final ops = plan.request.operations;
    expect(ops.every((o) => o.isCreate), isTrue);
    expect(ops.map((o) => o.mountPoint), ['/boot/efi', '/boot', '/']);
    expect(ops.map((o) => o.sizeMiB).take(2), [600, manualV2BootMiB]);
    expect(ops[0].flags, ['esp']);
    expect(ops[2].fileSystem, 'btrfs');
    final p = plan.partitions;
    expect(p[1].startSector, p[0].endSector + 1);
    expect(p[2].startSector, p[1].endSector + 1);
    // The root takes the rest of the gap.
    expect(plan.lastUsableSector - p[2].endSector, lessThan(2048));
  });

  testWidgets('with no free space boot and root stay unselected', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe(value: fullDisk()));
    await fill(tester);
    expect(state.selectedManualV2, isNull);
    expect(find.text(state.t('m2_note_nospace')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('m2-req-m2_req_root_err')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('m2-req-m2_req_esp_err')), findsOneWidget);
  });

  testWidgets('a partition chosen for one role is not offered to another', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    await selectRow(tester, 4);
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/');
    await saveSheet(tester);
    // The root already has the place: the plan is refused and says which.
    expect(state.selectedManualV2, isNull);
    expect(reqText(tester, 'm2_req_dup_err'), contains('/'));
    expect(
      state.t('m2_req_dup_err_d', {'mounts': '/'}),
      contains('only one partition'),
    );
  });

  testWidgets('existing candidates show filesystem and label', (tester) async {
    final probe = V2Probe(value: linuxDisk());
    probe.content = {
      1: {'label': 'SYSTEM'},
      2: {'label': 'old-root'},
    };
    await showManual(tester, probe);
    expect(rowText(tester, 1), contains('FAT32'));
    expect(rowText(tester, 1), contains('EFI'));
    expect(rowText(tester, 2), contains('ext4'));
    expect(rowText(tester, 2), contains('old root'));
    expect(rowText(tester, 4), contains('swap'));
  });

  testWidgets('a target the helper would refuse is explained, not offered', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    // The protected MSR can neither be deleted nor edited into a system path.
    await selectRow(tester, 2);
    expect(tester.widget<OutlinedButton>(key('m2-delete')).onPressed, isNull);
    expect(rowText(tester, 2), contains(state.t('m2_badge_locked')));
    // An NTFS partition cannot be /home as it is: it is formatted, and the
    // sheet says so; the switch cannot be turned off.
    await selectRow(tester, 3);
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/home');
    expect(find.text(state.t('m2_panel_format_forced')), findsOneWidget);
    expect(find.byKey(const ValueKey('m2-format-note')), findsOneWidget);
    await tester.tap(key('m2-format'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('m2-format-note')), findsOneWidget);
    // Windows' MSR offers no way to set a mount point either.
    await tapKey(tester, 'm2-cancel');
  });

  for (final stateName in ['unrecognized', 'unknown', 'busy']) {
    testWidgets('an ESP that is $stateName is shown, the choice is left open', (
      tester,
    ) async {
      final probe = V2Probe()
        ..content = {
          1: {
            'state': stateName,
            'fileSystem': null,
            'label': null,
            'usable': false,
          },
        };
      final state = await showManual(tester, probe);
      // Shown, protected: neither deleted nor formatted.
      expect(rowText(tester, 1), contains(state.t('m2_badge_locked')));
      await selectRow(tester, 1);
      expect(tester.widget<OutlinedButton>(key('m2-delete')).onPressed, isNull);
      // Nothing is chosen for the user; the suggestion makes a new one.
      expect(state.selectedManualV2, isNull);
      await fill(tester);
      final ops = state.selectedManualV2!.plan.request.operations;
      expect(
        ops.firstWhere((o) => o.mountPoint == '/boot/efi').isCreate,
        isTrue,
      );
    });
  }

  testWidgets('a readable ESP that is no FAT32 still allows a new one', (
    tester,
  ) async {
    final probe = V2Probe()
      ..content = {
        1: {'fileSystem': 'ext4', 'usable': false},
      };
    final state = await showManual(tester, probe);
    await fill(tester);
    final efi = state.selectedManualV2!.plan.request.operations.firstWhere(
      (o) => o.mountPoint == '/boot/efi',
    );
    expect(efi.isCreate, isTrue);
    expect(efi.sizeMiB, 600);
  });

  testWidgets('without one usable target the hint is shown as well', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe(value: fullDisk()));
    await fill(tester);
    expect(find.byKey(const ValueKey('m2-note')), findsOneWidget);
    expect(state.selectedManualV2, isNull);
    expect(find.byKey(const ValueKey('m2-free-0')), findsNothing);
  });

  testWidgets('warnings name exactly what happens to existing partitions', (
    tester,
  ) async {
    final probe = V2Probe(value: linuxDisk())
      ..erased = [
        {'number': 2, 'kind': 'linux'},
      ];
    final state = await showManual(tester, probe);
    // Reusing nothing and erasing nothing: no red.
    expect(find.byKey(const ValueKey('m2-risk')), findsNothing);
    await selectRow(tester, 2);
    await tapKey(tester, 'm2-delete');
    expect(find.byKey(const ValueKey('m2-risk')), findsOneWidget);
    await fill(tester);
    await devam(tester);
    // The helper said the old Linux root is erased: asked again with the
    // confirmation flag, and the Summary lists it.
    expect(probe.erasedFlags, [false, true]);
    // One red line for the partition: it deletes /dev/vda2 and says a Linux
    // system is on it (UI fixes V10; it used to be a second line).
    expect(find.textContaining(state.t('m2_sum_os_linux')), findsOneWidget);
    expect(find.textContaining('/dev/vda2'), findsWidgets);
    expect(find.byKey(const ValueKey('summary-erase-check')), findsOneWidget);
    // The consent is a tick; without it nothing is confirmed.
    expect(summaryAction, findsOneWidget);
    expect(tester.widget<RoMorphButton>(summaryAction).onPressed, isNull);
    await approveSummary(tester);
    expect(state.currentStep, 2);
    expect(state.confirmedManualV2!.eraseSystems, isTrue);
    expect(state.confirmedManualV2!.erasedSystems.single.number, 2);
  });

  testWidgets('a small EFI partition is shown with the reason, never chosen', (
    tester,
  ) async {
    final small = GptDiskSnapshot.fromJson(
      snapshotV2([(1, 1, 50, espType, 'EFI'), (2, 51, 1000, dataType, 'data')]),
    );
    final probe = V2Probe(value: small)
      ..content = {
        1: {'fileSystem': 'vfat'},
      };
    final state = await showManual(tester, probe);
    await fill(tester);
    final ops = state.selectedManualV2!.plan.request.operations;
    final efi = ops.firstWhere((o) => o.mountPoint == '/boot/efi');
    expect(efi.isCreate, isTrue, reason: 'the 50 MB EFI is not chosen');
    // Chosen by hand it is allowed, with the reason beside it.
    await selectRow(tester, 1);
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/boot/efi');
    await saveSheet(tester);
    expect(
      reqText(tester, 'm2_req_espfree_warn'),
      contains(state.t('m2_req_espfree_warn')),
    );
    expect(reqText(tester, 'm2_req_espfree_warn'), contains('50 MB'));
  });

  testWidgets('a disk without possible targets needs no second helper call', (
    tester,
  ) async {
    final empty = emptyProbe();
    final state = await showManual(tester, empty);
    expect(empty.calls, ['probe']);
    expect(empty.calls, isNot(contains('describe')));
    await fill(tester);
    expect(state.selectedManualV2, isNotNull);
  });

  testWidgets('a failed or outdated description offers nothing', (
    tester,
  ) async {
    final probe = V2Probe()
      ..describeError = const HelperException('DEVICE_CHANGED');
    final state = await showManual(tester, probe);
    // Display only: the screen opens, but the EFI partition is not trusted.
    expect(find.byKey(const ValueKey('m2-requirements')), findsOneWidget);
    expect(rowText(tester, 1), contains(state.t('m2_badge_locked')));
    await fill(tester);
    expect(
      state.selectedManualV2!.plan.request.operations
          .firstWhere((o) => o.mountPoint == '/boot/efi')
          .isCreate,
      isTrue,
    );
  });

  testWidgets('an outdated description shows nothing', (tester) async {
    final late = V2Probe(), gate = Completer<void>();
    late.describing = gate.future;
    final other = await pumpDiskStep(tester, helper: late);
    await openMethods(tester);
    await pickMethod(tester, 'manual');
    await tester.tap(primary);
    await tester.pump();
    other.updatePartitionMethod('full');
    other.updatePartitionMethod('manual');
    gate.complete();
    await tester.pumpAndSettle();
    expect(other.selectedManualV2, isNull);
    expect(find.byKey(const ValueKey('m2-requirements')), findsNothing);
  });

  testWidgets('the description never enters the plan', (tester) async {
    final plans = <String>[];
    for (final label in ['alpha', 'beta\u202E<script>']) {
      final probe = V2Probe()
        ..content = {
          1: {'label': label.length > 24 ? null : label},
        };
      final state = await showManual(tester, probe);
      await fill(tester);
      plans.add(jsonEncode(state.selectedManualV2!.plan.request.json));
      await tester.pumpWidget(const SizedBox());
    }
    expect(plans[0], plans[1]);
    expect(plans[0], isNot(contains('alpha')));
  });

  testWidgets('moving one role keeps the values typed for the others', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    int sizeOf(String mount) => state.selectedManualV2!.plan.request.operations
        .firstWhere((o) => o.isCreate && o.mountPoint == mount)
        .sizeMiB!;
    // Type a smaller root.
    await selectRow(tester, 5);
    await openEdit(tester);
    await typeSize(tester, '60');
    await saveSheet(tester);
    expect(sizeOf('/'), 61440);
    // Editing /boot afterwards leaves the typed root alone.
    await selectRow(tester, 4);
    await openEdit(tester);
    await tapKey(tester, 'm2-advanced');
    await tapKey(tester, 'm2-opt-noatime');
    await saveSheet(tester);
    expect(sizeOf('/'), 61440);
    expect(sizeOf('/boot'), manualV2BootMiB);
    expect(
      state.selectedManualV2!.plan.request.operations
          .firstWhere((o) => o.mountPoint == '/boot')
          .mountOptions,
      ['noatime'],
    );
  });

  testWidgets('values that would overlap are laid out again', (tester) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    // The root has nothing behind it: asking for more than the free space
    // right behind a partition is refused, with the range.
    await selectRow(tester, 5);
    await openEdit(tester);
    await typeSize(tester, '999');
    expect(find.text(state.t('m2_panel_err_size')), findsWidgets);
    expect(tester.widget<FilledButton>(key('m2-save')).onPressed, isNull);
    await tapKey(tester, 'm2-size-max');
    expect(tester.widget<FilledButton>(key('m2-save')).onPressed, isNotNull);
    await tapKey(tester, 'm2-cancel');
    // The plan is as it was: the neighbours were never moved.
    final plan = state.selectedManualV2!.plan;
    expect(plan.partitions[2].startSector, plan.partitions[1].endSector + 1);
  });

  testWidgets('a small role takes the smallest piece beside typed ranges', (
    tester,
  ) async {
    // A 300 MB gap between two partitions.
    final tight = GptDiskSnapshot.fromJson(
      snapshotV2([
        (1, 1, 100, espType, 'EFI'),
        (2, 401, 5000, dataType, 'data'),
      ]),
    );
    final state = await showManual(tester, V2Probe(value: tight));
    await selectRow(tester, 1);
    final gap = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey &&
          '${(w.key! as ValueKey).value}'.startsWith('m2-free-'),
    );
    await tester.ensureVisible(gap.first);
    await tester.tap(gap.first);
    await tester.pumpAndSettle();
    await tapKey(tester, 'm2-add');
    // The EFI default is 600 MB; the gap only has 300: the field says so.
    final field = tester.widget<TextField>(key('m2-size'));
    expect(field.controller!.text, '0.29');
    await saveSheet(tester);
    expect(state.selectedManualV2, isNull);
    final op = find.textContaining('300 MB');
    expect(op, findsWidgets);
  });

  testWidgets('a new scan forgets typed values', (tester) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    expect(state.selectedManualV2, isNotNull);
    // Back to the method question and Devam again: the disk is read afresh.
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(state.selectedManualV2, isNull);
    expect(find.byKey(const ValueKey('m2-row-4')), findsNothing);
    expect(
      find.byKey(const ValueKey('m2-req-m2_req_root_err')),
      findsOneWidget,
    );
  });

  testWidgets('choosing a gap lays out every role in it again', (tester) async {
    final state = await showManual(tester, V2Probe());
    await selectRow(tester, 3);
    await tapKey(tester, 'm2-delete');
    // Windows' C: is free now: one big gap, the suggestion uses all of it.
    await fill(tester);
    final plan = state.selectedManualV2!.plan;
    final root = plan.partitions.last;
    expect(
      (root.endSector - root.startSector + 1) * 512,
      greaterThan(250 * gibBytes),
    );
    expect(plan.removed.single.number, 3);
    // Suggesting again after manual edits lays it out again, deletion kept.
    await fill(tester);
    expect(state.selectedManualV2!.plan.removed.single.number, 3);
    expect(state.selectedManualV2!.plan.partitions.length, 3);
  });

  testWidgets('the layout guidance is shown above the roles, without hover', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    expect(find.byKey(const ValueKey('m2-requirements')), findsOneWidget);
    for (final k in const [
      'm2_req_root_err',
      'm2_req_esp_err',
      'm2_req_dup_ok',
      'm2_req_btrfs_idle',
    ]) {
      expect(find.byKey(ValueKey('m2-req-$k')), findsOneWidget, reason: k);
    }
    expect(find.text(state.t('m2_req_root_err')), findsOneWidget);
    expect(find.text(state.t('m2_req_root_err_d')), findsOneWidget);
    // After the list, in the left region.
    expect(
      tester.getTopLeft(key('m2-requirements')).dy,
      greaterThan(tester.getTopLeft(key('m2-row-3')).dy),
    );
  });

  // The requirement texts are never scaled down, in every language, and the
  // question stays inside the window: Devam on screen, the block under the
  // ring inside its room.
  for (final locale in v2Locales) {
    for (final size in const [Size(1280, 720), Size(1600, 1000)]) {
      testWidgets('guidance fits $locale at ${size.width}x${size.height}', (
        tester,
      ) async {
        await loadRealFonts();
        final state = await showManual(
          tester,
          V2Probe(),
          viewport: size,
          locale: locale,
        );
        // Right-to-left screens isolate the Latin runs of their texts.
        String shown(String text) =>
            isolateLtr(text, rtl: locale == 'ar' || locale == 'fa');
        expect(tester.takeException(), isNull);
        final view = Offset.zero & size;
        for (final k in const [
          'm2_req_root_err',
          'm2_req_root_err_d',
          'm2_req_esp_err_d',
        ]) {
          final text = find.text(shown(state.t(k)));
          expect(text, findsOneWidget, reason: k);
          expect(tester.getRect(text).height, greaterThanOrEqualTo(13));
          expectNaturalSize(tester, text, k);
        }
        expect(view.expandToInclude(tester.getRect(primary)), view);
        expectUnderRingInside(tester);
        // The suggestion and the warnings after it.
        await fill(tester);
        expect(tester.takeException(), isNull);
        for (final k in const ['m2_req_boot_ok', 'm2_req_btrfs_ok']) {
          final text = find.text(shown(state.t(k)));
          expect(text, findsOneWidget, reason: k);
          expectNaturalSize(tester, text, k);
        }
        expect(view.expandToInclude(tester.getRect(primary)), view);
        expectUnderRingInside(tester);
      }, skip: !realFontsInstalled);
    }
  }

  testWidgets('a role without any candidate shows the hint', (tester) async {
    final state = await showManual(tester, emptyProbe());
    expect(find.text(state.t('m2_row_unused')), findsOneWidget);
    expect(find.text(state.t('m2_row_free')), findsWidgets);
    expect(tester.widget<OutlinedButton>(key('m2-add')).onPressed, isNotNull);
    expect(state.selectedManualV2, isNull);
  });

  testWidgets('/boot below 2 GiB revokes the proposal', (tester) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    expect(state.selectedManualV2, isNotNull);
    // /boot made the root's place: the root floor is 10 GB, the partition has 1.
    await selectRow(tester, 4);
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/');
    await saveSheet(tester);
    expect(state.selectedManualV2, isNull);
    expect(
      find.byKey(const ValueKey('m2-req-m2_req_small_err')),
      findsOneWidget,
    );
    // And the sheet itself refuses a /boot below its floor.
    await selectRow(tester, 4);
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/boot');
    await typeSize(tester, '0.25');
    expect(find.byKey(const ValueKey('m2-size-error')), findsOneWidget);
    expect(tester.widget<FilledButton>(key('m2-save')).onPressed, isNull);
    await tapKey(tester, 'm2-cancel');
  });

  testWidgets('the confirmation names /boot and its partition', (tester) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    await devam(tester);
    expect(summaryAction, findsOneWidget);
    expect(
      find.textContaining(
        state.t('m2_sum_create', {
          'part': state.t('m2_sum_newpart', {'short': 'vda4'}),
          'size': '2.0 GB',
          'fs': 'ext4',
          'mount': '/boot',
        }),
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        state.t('m2_sum_keep', {
          'part': '/dev/vda1',
          'fs': 'FAT32',
          'mount': '/boot/efi',
        }),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a changed selection cannot accept an already open dialog', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    await devam(tester);
    expect(summaryAction, findsOneWidget);
    state.updatePartitionMethod('full');
    state.updatePartitionMethod('manual');
    await tester.pumpAndSettle();
    // The Summary left with the method: no button is left to press.
    expect(summaryAction, findsNothing);
    expect(state.currentStep, 1);
    expect(state.confirmedManualV2, isNull);
  });

  for (final locale in v2Locales) {
    testWidgets('manual editor and confirmation fit $locale at 1600x1000', (
      tester,
    ) async {
      await loadRealFonts();
      final probe = V2Probe(value: linuxDisk());
      await showManual(
        tester,
        probe,
        viewport: const Size(1600, 1000),
        locale: locale,
      );
      await selectRow(tester, 2);
      await tapKey(tester, 'm2-delete');
      await fill(tester);
      // The edit sheet, in this language.
      await selectRow(tester, 1);
      await openEdit(tester);
      expect(tester.takeException(), isNull);
      await tapKey(tester, 'm2-advanced');
      expect(tester.takeException(), isNull);
      await tapKey(tester, 'm2-cancel');
      await devam(tester);
      expect(summaryAction, findsOneWidget);
      await leaveSummary(tester);
      expect(tester.takeException(), isNull);
    }, skip: !realFontsInstalled);
  }

  for (final installed in [true, false]) {
    testWidgets(
      'install screen requires manual terminal installed=$installed',
      (tester) async {
        tester.view.physicalSize = const Size(1600, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final state = InstallerState(translations: catalog)
          ..selectedLanguage = 'en'
          ..selectedDisk = '/dev/vda'
          ..partitionMethod = 'manual';
        final draft = ManualV2Draft(snapshot: windowsDisk());
        draft.fillRecommended(newEsp: true);
        final selection = ManualV2Selection(draft.build().plan!);
        state.selectManualV2(selection);
        final erased = [const ManualV2ErasedSystem(3, 'windows')];
        selection.validation = ManualV2Validation.fromHelper(
          selection.plan.intentJson,
          const [],
          selection.plan,
          eraseSystems: false,
        );
        state.confirmManualV2(selection, state.diskSelectionRevision);
        state.confirmedSystemsFingerprint = 'ab' * 32;
        expect(erased.single.json, {'number': 3, 'kind': 'windows'});
        final process = f.FakeHelperProcess(
          f.messages([
            {
              'protocolVersion': 2,
              'type': 'result',
              'operation': 'install-manual',
              'ok': true,
              'installed': installed,
            },
          ]),
        );
        bool? exported;
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: state,
            child: MaterialApp(
              theme: AppTheme.darkTheme,
              home: Scaffold(
                body: InstallStep(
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
                        exported = success;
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
        expect(exported, installed);
        final request = jsonDecode(process.sent);
        expect(request['operation'], 'install-manual');
        expect(request['manual'], selection.plan.request.json);
        expect(request['tableFingerprint'], windowsDisk().tableFingerprint);
        // The confirmed list travels with the install (empty here).
        expect(request['confirmedErasedSystems'], isEmpty);
        expect(request['confirmedReusesEspFedora'], isFalse);
        expect(request.containsKey('eraseSystems'), false);
        expect(request['confirmedSystemsFingerprint'], 'ab' * 32);
        expect(request.containsKey('confirmedPlan'), false);
        expect(request.containsKey('manualPartitions'), false);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10));
      },
    );
  }

  testWidgets('compact manual controls remain usable at 1000x800', (
    tester,
  ) async {
    final state = await showManual(
      tester,
      V2Probe(),
      viewport: const Size(1000, 800),
    );
    await fill(tester);
    expect(state.selectedManualV2, isNotNull);
    await devam(tester);
    await approveSummary(tester);
    expect(state.confirmedManualV2, isNotNull);
  });

  test('no signature is never called empty, unconfirmed never damaged', () {
    const words = {
      'en': (['empty', 'blank'], ['damaged', 'spans']),
      'tr': (['boş'], ['hasarlı', 'yayılmış']),
      'de': (['leer'], ['beschädigt']),
    };
    for (final MapEntry(key: code, value: (empty, damaged)) in words.entries) {
      for (final word in empty) {
        expect(
          catalog.translate(code, 'manual_fs_none'),
          isNot(contains(word)),
        );
      }
      for (final word in damaged) {
        expect(
          catalog.translate(code, 'manual_fs_btrfs'),
          isNot(contains(word)),
        );
      }
    }
    for (final locale in catalog.locales) {
      expect(
        catalog.translate(locale.code, 'manual_fs_btrfs'),
        contains('Btrfs'),
      );
    }
  });

  test('the guidance states the limits the planner enforces', () {
    const mib = 1048576;
    final limits = {
      for (final role in ManualPartitionRole.values)
        role: ManualInstallationPlan.minimumBytesOf(role),
    };
    expect(limits[ManualPartitionRole.esp], 512 * mib);
    expect(limits[ManualPartitionRole.boot], 2 * 1024 * mib);
    expect(limits[ManualPartitionRole.root], 40 * 1024 * mib);
    // The v2 screen's floors, as the requirement box states them.
    expect(ManualPlanV2Rules.roleMinimumMib['/'], 10240);
    expect(ManualPlanV2Rules.roleMinimumMib['/boot'], 512);
    for (final locale in catalog.locales.map((l) => l.code)) {
      expect(
        catalog.translate(locale, 'manual_q_title'),
        isNotEmpty,
        reason: locale,
      );
      if (locale != 'en') {
        expect(
          catalog.translate(locale, 'manual_q_title'),
          isNot(catalog.translate('en', 'manual_q_title')),
          reason: locale,
        );
      }
    }
  });

  // ---- new with the v2 screen ----

  testWidgets('the ring colours each partition by its role', (tester) async {
    final state = await showManual(tester, V2Probe());
    await fill(tester);
    RoRing ring() => tester.widget<RoRing>(find.byType(RoRing));
    final colours = ring().segments.map((s) => s.color).toSet();
    expect(colours, containsAll([RoColors.accent, RoColors.warn]));
    expect(colours, contains(RoColors.accent2));
    expect(state.selectedManualV2, isNotNull);
  });

  testWidgets('a failed scan shows its error and can be tried again', (
    tester,
  ) async {
    final probe = V2Probe()
      ..probeError = const HelperException('DEVICE_CHANGED');
    final state = await showManual(tester, probe);
    expect(find.textContaining('DEVICE_CHANGED'), findsOneWidget);
    expect(find.byKey(const ValueKey('m2-requirements')), findsNothing);
    probe.probeError = null;
    await tester.tap(find.byKey(const ValueKey('m2-rescan')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('m2-requirements')), findsOneWidget);
    expect(state.selectedManualV2, isNull);
  });

  testWidgets('Devam needs a plan and the way back is the method question', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    expect(state.selectedManualV2, isNull);
    expect(
      tester.widget<RoMorphButton>(primary).onPressed,
      isNull,
      reason: 'blocking requirements: no Devam',
    );
    await fill(tester);
    expect(tester.widget<RoMorphButton>(primary).onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('method-manual')), findsOneWidget);
  });

  testWidgets('an old /home is offered and reused only when you say yes', (
    tester,
  ) async {
    final state = await showManual(
      tester,
      V2Probe(value: linuxDisk()),
      home: null,
    );
    expect(find.byKey(const ValueKey('m2-home-dialog')), findsOneWidget);
    expect(find.textContaining('/dev/vda3'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('m2-home-yes')));
    await tester.pumpAndSettle();
    expect(rowText(tester, 3), contains('/home'));
    expect(rowText(tester, 3), contains(state.t('m2_badge_keep')));
    // Answering no leaves it alone.
    await tester.pumpWidget(const SizedBox());
    final second = await showManual(
      tester,
      V2Probe(value: linuxDisk()),
      home: null,
    );
    await tester.tap(find.byKey(const ValueKey('m2-home-no')));
    await tester.pumpAndSettle();
    expect(rowText(tester, 3), isNot(contains('/home ')));
    expect(second.selectedManualV2, isNull);
  });

  testWidgets('"Tüm bölümleri sil" starts a new table and Başa al returns', (
    tester,
  ) async {
    final state = await showManual(tester, V2Probe());
    await tapKey(tester, 'm2-wipe');
    expect(find.byKey(const ValueKey('m2-wipe-dialog')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('m2-wipe-yes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('m2-wiped-banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('m2-row-1')), findsNothing);
    await fill(tester);
    expect(state.selectedManualV2!.plan.newTable, isTrue);
    expect(state.selectedManualV2!.plan.removed.length, 3);
    await tapKey(tester, 'm2-reset');
    await tester.tap(find.byKey(const ValueKey('m2-reset-yes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('m2-row-1')), findsOneWidget);
    expect(state.selectedManualV2, isNull);
  });

  testWidgets('shrinking a partition is a red, risky operation', (
    tester,
  ) async {
    final probe = V2Probe();
    final state = await showManual(tester, probe);
    await selectRow(tester, 3);
    await openEdit(tester);
    await typeSize(tester, '60');
    expect(find.byKey(const ValueKey('m2-shrink-note')), findsOneWidget);
    await saveSheet(tester);
    expect(
      rowText(tester, 3),
      contains(state.t('m2_badge_shrink', {'from': '100 GB', 'to': '60.0 GB'})),
    );
    expect(find.byKey(const ValueKey('m2-risk')), findsOneWidget);
    await fill(tester);
    expect(
      state.selectedManualV2!.plan.request.operations.any(
        (o) => o.kind.name == 'resize',
      ),
      isFalse,
      reason: 'the suggestion starts from the scanned partitions',
    );
    // By hand: shrink, then fill the gap behind it.
    await selectRow(tester, 3);
    await openEdit(tester);
    await typeSize(tester, '60');
    await saveSheet(tester);
    await devam(tester);
    expect(find.byKey(const ValueKey('summary-erase-check')), findsOneWidget);
    expect(
      find.textContaining(
        state.t('m2_sum_shrink', {
          'part': '/dev/vda3',
          'from': '100 GB',
          'to': '60.0 GB',
        }),
      ),
      findsOneWidget,
    );
    await approveSummary(tester);
    expect(state.confirmedManualV2, isNotNull);
  });

  testWidgets('an edit after the admission asks the helper again', (
    tester,
  ) async {
    final probe = V2Probe();
    final state = await showManual(tester, probe);
    await fill(tester);
    await devam(tester);
    expect(probe.validated.length, 1);
    await leaveSummary(tester);
    // Same plan: the helper admitted it already, but any edit starts over.
    await selectRow(tester, 5);
    await openEdit(tester);
    await typeSize(tester, '60');
    await saveSheet(tester);
    expect(state.selectedManualV2!.validation, isNull);
    await devam(tester);
    expect(probe.validated.length, 2);
  });

  testWidgets(
    // Phase 2a / C: no separate /boot warns (it blocked in phase 1); a
    // small root still blocks.
    'no separate /boot warns with the honest reason; a small root blocks',
    (tester) async {
      final state = await showManual(tester, V2Probe());
      await fill(tester);
      expect(state.selectedManualV2, isNotNull);
      await selectRow(tester, 4);
      await tapKey(tester, 'm2-delete');
      expect(state.selectedManualV2, isNotNull);
      expect(
        find.byKey(const ValueKey('m2-req-m2_req_boot_warn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('m2-req-m2_req_boot_err')),
        findsNothing,
      );
      expect(find.text(state.t('m2_req_boot_warn_d')), findsOneWidget);
      expect(tester.widget<RoMorphButton>(primary).onPressed, isNotNull);
      // A root below the preflight floor blocks too.
      await tapKey(tester, 'm2-reset');
      await tester.tap(find.byKey(const ValueKey('m2-reset-yes')));
      await tester.pumpAndSettle();
      await fill(tester);
      await selectRow(tester, 5);
      await openEdit(tester);
      await typeSize(tester, '12');
      await saveSheet(tester);
      expect(state.selectedManualV2, isNull);
      expect(
        find.byKey(const ValueKey('m2-req-m2_req_rootfloor_err')),
        findsOneWidget,
      );
    },
  );

  // Phase 2a / D: kept unformatted as / only warns (the helper admits it
  // only when it proves it empty); resized there it blocks (was: blocks).
  testWidgets('an old partition kept unformatted as / warns; resized it '
      'blocks', (tester) async {
    final state = await showManual(tester, V2Probe(value: linuxDisk()));
    await selectRow(tester, 2);
    await openEdit(tester);
    await tapKey(tester, 'm2-mount-/');
    // Formatting is the way out; the switch is off by default for a kept ext4.
    await tester.tap(key('m2-format'));
    await tester.pumpAndSettle();
    await tester.tap(key('m2-format'));
    await tester.pumpAndSettle();
    expect(
      find.text(state.t('m2_panel_kept_empty_note', {'mount': '/'})),
      findsOneWidget,
    );
    await saveSheet(tester);
    expect(find.byKey(const ValueKey('m2-req-m2_req_kept_err')), findsNothing);
    expect(
      find.byKey(const ValueKey('m2-req-m2_req_keptsys_warn')),
      findsOneWidget,
    );
    await selectRow(tester, 2);
    await openEdit(tester);
    await typeSize(tester, '30');
    await saveSheet(tester);
    expect(
      find.byKey(const ValueKey('m2-req-m2_req_kept_err')),
      findsOneWidget,
    );
    expect(state.selectedManualV2, isNull);
  });
}
