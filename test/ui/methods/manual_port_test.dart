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
import 'package:ro_installer/ui/controls/morph_button.dart';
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

  testWidgets('three roles in one gap default to ESP, /boot, rest = root', (
    tester,
  ) async {
    final state = await showManual(tester, emptyProbe());
    await fill(tester);
    final plan = state.selectedManualV2!.plan;
    final ops = plan.request.operations;
    expect(ops.every((o) => o.isCreate), isTrue);
    expect(ops.map((o) => o.mountPoint), ['/boot/efi', '/boot', '/']);
    expect(ops.map((o) => o.sizeMiB).take(2), [600, 1024]);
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
    expect(
      find.textContaining(
        state.t('m2_sum_erased_linux', {'part': '/dev/vda2'}),
      ),
      findsOneWidget,
    );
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
    for (final label in ['alpha', 'beta‮<script>']) {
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
    expect(sizeOf('/boot'), 1024);
    expect(
      state.selectedManualV2!.plan.request.operations
          .firstWhere((o) => o.mountPoint == '/boot')
          .mountOptions,
      ['noatime'],
    );
  });
}
