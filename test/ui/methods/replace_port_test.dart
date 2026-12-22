import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/replace_candidate.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/methods/summary_question.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';
import 'package:ro_installer/widgets/replace_partition_picker.dart';

import '../../models/replace_installation_plan_test.dart' as r;
import '../../services/replace_helper_client_test.dart' as h;
import 'harness.dart';

/// The old test's `Probe`: the replace fixture disk and its helper answers.
class Probe extends MethodClient {
  Probe({
    this.leftovers,
    this.twoEsps = false,
    this.rows,
    this.failValidate = false,
  }) : super(systems: [scanOf([], fingerprint: 'ab')]);
  final List<Map<String, dynamic>>? leftovers;
  final bool twoEsps;
  final bool failValidate;
  final List<Map<String, dynamic>>? rows;
  final calls = <String>[];
  Completer<void>? hold;
  late final Map<String, dynamic> fixture = () {
    final v = r.fixture();
    if (twoEsps) {
      r.partition(v, 7)['typeGuid'] = ManualInstallationPlan.espTypeGuid;
    }
    if (leftovers != null) {
      v['plan']['leftovers'] = leftovers;
      v['plan']['leftoverBytes'] = 0;
    }
    return v;
  }();
  GptDiskSnapshot get snapshot => r.snapshotOf(fixture);

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) async {
    calls.add('probe');
    return snapshot;
  }

  @override
  Future<ReplaceCandidates> describeReplaceCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    calls.add('describe');
    if (twoEsps) {
      final parts = [...snapshot.partitions]
        ..sort((a, b) => a.number.compareTo(b.number));
      final base = h.rows();
      return ReplaceCandidates.fromJson(
        [
          for (var i = 0; i < parts.length; i++)
            {
              ...base[i],
              'typeGuid': parts[i].typeGuid,
              'replaceable': false,
              'reason': 'esp',
            },
        ],
        null,
        'two_esps',
        snapshot,
      );
    }
    final d = h.description(candidates: rows);
    return ReplaceCandidates.fromJson(
      d['candidates'],
      d['esp'],
      d['espReason'],
      snapshot,
    );
  }

  @override
  Future<ReplaceInstallationPlan> validateReplacePlan(
    GptDiskSnapshot snapshot,
    ReplaceCandidate candidate, {
    required String systemsFingerprint,
  }) async {
    calls.add('validate:${candidate.number}');
    await hold?.future;
    if (failValidate) throw const HelperException('DEVICE_CHANGED');
    return ReplaceInstallationPlan.fromHelper(fixture['plan'], snapshot);
  }
}

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  /// The replace question (the method's Devam has scanned the disk).
  Future<InstallerState> show(WidgetTester tester, Probe probe) async {
    final state = await pumpDiskStep(
      tester,
      helper: probe,
      size: const Size(1600, 1400),
    );
    await chooseMethod(tester, 'replace');
    return state;
  }

  Finder next(InstallerState state) => primary;
  bool nextEnabled(WidgetTester tester, InstallerState state) =>
      tester.widget<RoMorphButton>(primary).onPressed != null;
  bool summaryEnabled(WidgetTester tester) =>
      tester.widget<RoMorphButton>(summaryAction).onPressed != null;

  Future<void> pick(WidgetTester tester, int number) async {
    final row = find.byKey(ValueKey('replace-row-$number'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
  }

  testWidgets('rows that cannot be replaced are greyed with their reason', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    expect(state.partitionMethod, 'replace');
    expect(
      find.text(state.t('replace_reason_esp')),
      findsOneWidget,
      reason: 'ESP row names why',
    );
    expect(find.byKey(const ValueKey('replace-reason-2')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('replace-row-1')));
    await tester.pumpAndSettle();
    expect(probe.calls.where((c) => c.startsWith('validate')), isEmpty);
    expect(state.selectedReplacePlan, isNull);
    // Unread used space is said, not shown as zero.
    expect(
      find.textContaining(state.t('replace_used_unreadable')),
      findsWidgets,
    );
  });

  testWidgets('every reason has a text in every language', (tester) async {
    for (final reason in ReplaceReason.values) {
      for (final code in ['tr', 'en', 'de', 'ja']) {
        final text = catalog.translate(code, 'replace_reason_${reason.wire}');
        expect(text, isNot(startsWith('replace_reason_')), reason: code);
      }
    }
  });

  testWidgets(
    'picking shows layout, leftovers and warnings; the tick gates next',
    (tester) async {
      final probe = Probe();
      final state = await show(tester, probe);
      await pick(tester, 2);
      expect(probe.calls, contains('validate:2'));
      expect(state.selectedReplacePlan, isNotNull);
      expect(find.byKey(const ValueKey('replace-summary')), findsOneWidget);
      expect(
        find.text(state.t('replace_leftover_delete', {'name': 'ubuntu'})),
        findsOneWidget,
      );
      expect(
        find.text(state.t('replace_os_warning', {'system': 'Windows 11'})),
        findsOneWidget,
      );
      expect(
        find.text(state.t('replace_windows_firmware_note')),
        findsOneWidget,
      );
      expect(
        find.text(state.t('replace_layout_boot', {'size': '2.0 GiB'})),
        findsOneWidget,
      );
      // The tick is on the Summary: its button waits for it.
      await tester.tap(next(state));
      await tester.pumpAndSettle();
      expect(summaryEnabled(tester), isFalse);
      final check = find.byKey(const ValueKey('replace-confirm-check'));
      await tester.ensureVisible(check);
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(summaryEnabled(tester), isTrue);
      // Choosing again (even the same row) takes the tick away.
      await leaveSummary(tester);
      await pick(tester, 2);
      await tester.tap(next(state));
      await tester.pumpAndSettle();
      expect(summaryEnabled(tester), isFalse);
      await tester.ensureVisible(check);
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(state.confirmedReplacePlan, isNull);
      await tester.tap(summaryAction);
      await tester.pumpAndSettle();
      expect(
        identical(state.confirmedReplacePlan, state.selectedReplacePlan),
        isTrue,
      );
      expect(state.currentStep, 2);
    },
  );

  testWidgets('cancelling the dialog confirms nothing', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    await leaveSummary(tester);
    expect(state.confirmedReplacePlan, isNull);
    expect(state.currentStep, 1);
  });

  testWidgets('an EFI/fedora that is not provably ours blocks the install', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe(
        leftovers: [
          {'action': 'keep', 'directory': 'Fedora', 'kind': 'linux'},
        ],
      ),
    );
    await pick(tester, 2);
    expect(find.byKey(const ValueKey('replace-fedora-taken')), findsOneWidget);
    // No Summary (and so no tick) for this plan.
    expect(find.byKey(const ValueKey('replace-confirm-check')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('two ESPs make the whole option unavailable with its text', (
    tester,
  ) async {
    final state = await show(tester, Probe(twoEsps: true));
    expect(find.byKey(const ValueKey('replace-esp-two')), findsOneWidget);
    expect(find.byKey(const ValueKey('replace-row-2')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a systems rescan drops the pick and the tick', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(summaryEnabled(tester), isTrue);
    // The rescan lives on the method question: go back to it, rescan, and
    // ask again; the earlier pick and tick are gone.
    await leaveSummary(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    final rescan = find.text(state.t('systems_rescan'));
    await tester.ensureVisible(rescan);
    await tester.tap(rescan);
    await tester.pumpAndSettle();
    expect(state.selectedReplacePlan, isNull);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('replace-row-2')), findsOneWidget);
    expect(find.byKey(const ValueKey('replace-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a refused validation leaves nothing selected', (tester) async {
    final state = await show(tester, Probe(failValidate: true));
    await pick(tester, 2);
    expect(state.selectedReplacePlan, isNull);
    expect(find.byKey(const ValueKey('replace-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('leaving the method and coming back leaves next disabled', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    final check = find.byKey(const ValueKey('replace-confirm-check'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(summaryEnabled(tester), isTrue);
    state.updatePartitionMethod('full');
    await tester.pumpAndSettle();
    state.updatePartitionMethod('replace');
    await tester.pumpAndSettle();
    expect(state.selectedReplacePlan, isNull);
    // The method changed under the question: it went back to the method
    // question, whose Devam scans again.
    expect(find.byKey(const ValueKey('disk-method')), findsOneWidget);
    expect(find.byKey(const ValueKey('replace-row-2')), findsNothing);
    // Nothing is picked there on a disk with partitions.
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets(
    'the dialog names label, size, leftovers, linked /boot and old Ro-ASD',
    (tester) async {
      final state = await show(
        tester,
        Probe(
          rows: h.rows(
            changes: {
              2: {'linkedBoot': 'abcd-1234'},
              7: {'label': 'RoASD_Root'},
            },
          ),
        ),
      );
      await pick(tester, 2);
      final linked = state.t('replace_linked_boot', {'n': '1'});
      final old = state.t('replace_kept_roasd', {'list': '#7 RoASD_Root'});
      expect(find.text(linked), findsOneWidget);
      expect(find.text(old), findsOneWidget);
      await tester.tap(next(state));
      await tester.pumpAndSettle();
      // What the dialog said is on the Summary now.
      final dialog = find.byType(SummaryQuestion);
      String inDialog() => tester
          .widgetList<Text>(
            find.descendant(of: dialog, matching: find.byType(Text)),
          )
          .map((t) => t.data ?? '')
          .join('\n');
      final text = inDialog();
      final size = replaceSize(166721536 * 512);
      expect(text, contains('Windows 11 #2'));
      expect(
        text,
        contains(state.t('replace_leftover_delete', {'name': 'ubuntu'})),
      );
      expect(text, contains(linked));
      expect(text, contains(old));
      expect(text, contains(size));
    },
  );

  testWidgets('an old Ro-ASD: its proven boot folder is reused, its /boot '
      'stays and is named once', (tester) async {
    final state = await show(
      tester,
      Probe(
        rows: h.rows(
          changes: {
            2: {'linkedBoot': '0b0b0b0b-1111-4222-8333-444455556666'},
            7: {
              'label': 'RoASD_Boot',
              'fsUuid': '0b0b0b0b-1111-4222-8333-444455556666',
            },
          },
        ),
        leftovers: [
          {'action': 'hide', 'directory': 'fedora', 'kind': 'linux'},
        ],
      ),
    );
    await pick(tester, 2);
    expect(
      find.text(state.t('replace_leftover_reuse', {'name': 'fedora'})),
      findsOneWidget,
    );
    expect(
      find.text(state.t('replace_linked_boot', {'n': '7'})),
      findsOneWidget,
    );
    // Not again in the list of kept Ro-ASD partitions.
    expect(
      find.text(state.t('replace_kept_roasd', {'list': '#7 RoASD_Boot'})),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('replace-fedora-taken')), findsNothing);
    expect(nextEnabled(tester, state), isTrue);
  });

  testWidgets('a /boot partition that is not on this disk is said so', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe(
        rows: h.rows(
          changes: {
            2: {'linkedBoot': 'ffff-0000'},
          },
        ),
      ),
    );
    await pick(tester, 2);
    expect(find.text(state.t('replace_linked_boot_missing')), findsOneWidget);
  });

  testWidgets('tapping an unusable slice explains it and selects nothing', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    RoRing ring() => tester.widget<RoRing>(find.byType(RoRing));
    final why = find.byKey(const ValueKey('ring-why'));
    expect(why, findsNothing);
    expect(
      find.text(state.t('ring_hint_tap')),
      findsOneWidget,
      reason: 'the hint under the ring',
    );
    // Slices: efi (1, the ESP), windows (2), free, windows (7), free.
    ring().onSegmentTap!(0);
    await tester.pumpAndSettle();
    expect(why, findsOneWidget);
    expect(
      tester.widget<Text>(why).data,
      state.t('replace_reason_esp'),
      reason: 'the reason of the ESP',
    );
    expect(tester.widget<Text>(why).style!.color, RoColors.warn);
    expect(probe.calls.where((c) => c.startsWith('validate')), isEmpty);
    expect(state.selectedReplacePlan, isNull);
    // A free slice: nothing is chosen and the explanation goes.
    ring().onSegmentTap!(2);
    await tester.pumpAndSettle();
    expect(why, findsNothing);
    expect(probe.calls.where((c) => c.startsWith('validate')), isEmpty);
    expect(state.selectedReplacePlan, isNull);
  });

  testWidgets('tapping a usable slice chooses it and marks it', (tester) async {
    final probe = Probe();
    final state = await show(tester, probe);
    tester.widget<RoRing>(find.byType(RoRing)).onSegmentTap!(1);
    await tester.pumpAndSettle();
    expect(probe.calls, contains('validate:2'));
    expect(state.selectedReplacePlan, isNotNull);
    expect(find.byKey(const ValueKey('replace-summary')), findsOneWidget);
    final marked = tester
        .widget<RoRing>(find.byType(RoRing))
        .segments
        .where((s) => s.hatched);
    expect(marked, hasLength(1));
    expect(marked.single.color, RoColors.danger);
    expect(marked.single.emphasized, isTrue);
  });

  testWidgets('the validation spinner sits in the chosen option', (
    tester,
  ) async {
    final probe = Probe()..hold = Completer<void>();
    final state = await show(tester, probe);
    final row = find.byKey(const ValueKey('replace-row-2'));
    await tester.tap(row);
    await tester.pump();
    expect(
      find.descendant(
        of: row,
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('replace-row-7')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsNothing,
    );
    expect(nextEnabled(tester, state), isFalse);
    probe.hold!.complete();
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: row,
        matching: find.byType(CircularProgressIndicator),
      ),
      findsNothing,
    );
    expect(state.selectedReplacePlan, isNotNull);
  });
}
