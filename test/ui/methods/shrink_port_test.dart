import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/shrink_candidate.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';
import 'package:ro_installer/widgets/replace_partition_picker.dart';

import '../../models/shrink_installation_plan_test.dart' as s;
import '../../services/shrink_helper_client_test.dart' as h;
import 'harness.dart';

/// The old test's `Probe`: the shrink fixture disk and its helper answers.
class Probe extends MethodClient {
  Probe({
    this.twoEsps = false,
    this.recovery = false,
    this.resumable = false,
    this.failValidate = false,
    this.firstRow = const {},
    this.refused = const {'reason': 'hibernated'},
  }) : super(systems: [scanOf([], fingerprint: 'ab')]);
  final bool twoEsps, recovery, resumable, failValidate;

  /// Changes to the first (shrinkable) row, and to the refused second one.
  final Map<String, dynamic> firstRow, refused;
  final calls = <String>[];
  final sizes = <int>[];
  Completer<void>? hold;
  late final Map<String, dynamic> fixture = () {
    final v = s.fixture();
    final p = (v['snapshot']['partitions'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((p) => p['number'] == 7);
    if (twoEsps) p['typeGuid'] = ManualInstallationPlan.espTypeGuid;
    if (recovery) p['typeGuid'] = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac';
    return v;
  }();
  GptDiskSnapshot get snapshot => s.snapshotOf(fixture);

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) async {
    calls.add('probe');
    return snapshot;
  }

  @override
  Future<ShrinkCandidates> describeShrinkCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    calls.add('describe');
    final first = twoEsps
        ? h.row(changes: _refused('two_esps'))
        : resumable
        ? h.row(
            changes: {
              'state': 'resumable',
              'roMinBytes': 47 * gib,
              'roMaxBytes': 47 * gib,
              'roDefaultBytes': 47 * gib,
            },
          )
        : h.row(changes: firstRow);
    final rows = [
      first,
      if (!twoEsps && !recovery)
        h.row(
          changes: {
            'number': 7,
            'sizeBytes': (356515839 - 335544320 + 1) * 512,
            'label': 'Data',
            'system': null,
            ..._refused(refused['reason'] as String),
            ...refused,
          },
        ),
    ];
    final d = h.description(
      candidates: rows,
      esp: twoEsps ? null : 'default',
      espReason: twoEsps ? 'two_esps' : null,
    );
    return ShrinkCandidates.fromJson(
      d['candidates'],
      d['esp'],
      d['espReason'],
      snapshot,
    );
  }

  Map<String, dynamic> _refused(String reason) => {
    'shrinkable': false,
    'reason': reason,
    'state': null,
    'usedBytes': null,
    'minimumBytes': null,
    'keepFloorBytes': null,
    'roMinBytes': null,
    'roMaxBytes': null,
    'roDefaultBytes': null,
    'inspectionFingerprint': null,
  };

  @override
  Future<ShrinkInstallationPlan> validateShrinkPlan(
    GptDiskSnapshot snapshot,
    ShrinkCandidate candidate,
    int roBytes, {
    required String systemsFingerprint,
  }) async {
    calls.add('validate:${candidate.number}');
    sizes.add(roBytes);
    await hold?.future;
    if (failValidate) throw const HelperException('DEVICE_CHANGED');
    return ShrinkInstallationPlan.fromHelper(fixture['plan'], snapshot);
  }
}

void main() {
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });

  /// The shrink question (the method's Devam has scanned the disk): the
  /// partition question, or the size question when one row is on offer.
  Future<InstallerState> show(WidgetTester tester, Probe probe) async {
    final state = await pumpDiskStep(
      tester,
      helper: probe,
      size: const Size(1600, 1400),
    );
    await chooseMethod(tester, 'shrink');
    return state;
  }

  Finder next(InstallerState state) => primary;
  bool nextEnabled(WidgetTester tester, InstallerState state) =>
      tester.widget<RoMorphButton>(primary).onPressed != null;
  bool summaryEnabled(WidgetTester tester) =>
      tester.widget<RoMorphButton>(summaryAction).onPressed != null;

  Future<void> tapKey(WidgetTester tester, String key) async {
    final f = find.byKey(ValueKey(key));
    await tester.ensureVisible(f);
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  /// Picks the row on the partition question and goes on to the size
  /// question (already there when the disk offered one row).
  Future<void> pick(WidgetTester tester, int number) async {
    final row = find.byKey(ValueKey('shrink-row-$number'));
    if (row.evaluate().isNotEmpty) {
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(primary);
      await tester.pumpAndSettle();
    }
    expect(find.byKey(const ValueKey('shrink-slider')), findsOneWidget);
  }

  Slider slider(WidgetTester tester) =>
      tester.widget<Slider>(find.byKey(const ValueKey('shrink-slider')));

  RoRing ring(WidgetTester tester) =>
      tester.widget<RoRing>(find.byType(RoRing));

  /// Plans the chosen size (Devam on the size question).
  Future<void> prepare(WidgetTester tester) async {
    await tester.tap(primary);
    await tester.pumpAndSettle();
  }

  /// Devam to the Summary, where the backup tick is, and the tick.
  Future<void> tick(WidgetTester tester) async {
    await tester.tap(primary);
    await tester.pumpAndSettle();
    await tapKey(tester, 'shrink-backup-check');
  }

  Future<void> focusRing(WidgetTester tester) async {
    tester
        .widget<Focus>(
          find
              .descendant(
                of: find.byKey(const ValueKey('ro-ring-dial')),
                matching: find.byType(Focus),
              )
              .first,
        )
        .focusNode!
        .requestFocus();
    await tester.pump();
  }

  Future<void> press(
    WidgetTester tester,
    LogicalKeyboardKey key, [
    int times = 1,
  ]) async {
    for (var i = 0; i < times; i++) {
      await tester.sendKeyEvent(key);
    }
    await tester.pumpAndSettle();
  }

  testWidgets('rows that cannot be shrunk are greyed with what to do', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    expect(state.partitionMethod, 'shrink');
    expect(
      find.text(state.t('shrink_reason_hibernated')),
      findsOneWidget,
      reason: 'the refused row says why and what to do',
    );
    expect(find.byKey(const ValueKey('shrink-reason-2')), findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('shrink-row-7')));
    await tester.tap(find.byKey(const ValueKey('shrink-row-7')));
    await tester.pumpAndSettle();
    // Still the partition question: nothing is chosen, nothing planned.
    expect(find.byKey(const ValueKey('shrink-slider')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
    expect(probe.calls.where((c) => c.startsWith('validate')), isEmpty);
    expect(state.selectedShrinkPlan, isNull);
  });

  for (final fs in ['ntfs', 'ext4', 'btrfs']) {
    testWidgets('a $fs row shows its file system', (tester) async {
      await show(
        tester,
        Probe(
          firstRow: {'fileSystem': fs},
          refused: {'reason': 'cannot_shrink', 'fileSystem': 'xfs'},
        ),
      );
      expect(find.textContaining('${fs.toUpperCase()} · '), findsOneWidget);
      expect(find.textContaining('XFS · '), findsOneWidget);
    });
  }

  for (final reason in ['cannot_shrink', 'multi_device', 'busy_fs']) {
    testWidgets('the $reason row says what to do', (tester) async {
      final state = await show(
        tester,
        Probe(
          refused: {
            'reason': reason,
            'fileSystem': reason == 'cannot_shrink' ? 'xfs' : 'btrfs',
          },
        ),
      );
      expect(find.text(state.t('shrink_reason_$reason')), findsOneWidget);
      if (reason != 'busy_fs') {
        expect(state.t('shrink_reason_$reason'), contains('mode'));
      }
    });
  }

  testWidgets('shares_boot_dir is shown on the shrinkable-looking system row', (
    tester,
  ) async {
    final state = await show(
      tester,
      Probe(
        firstRow: {
          'fileSystem': 'btrfs',
          'system': {'kind': 'linux', 'name': 'Fedora'},
          'shrinkable': false,
          'reason': 'shares_boot_dir',
          'state': null,
          'usedBytes': null,
          'minimumBytes': null,
          'keepFloorBytes': null,
          'roMinBytes': null,
          'roMaxBytes': null,
          'roDefaultBytes': null,
          'inspectionFingerprint': null,
        },
      ),
    );
    expect(find.text(state.t('shrink_reason_shares_boot_dir')), findsOneWidget);
  });

  for (final fs in ['ntfs', 'ext4', 'btrfs']) {
    for (final reason in ['dirty', 'hibernated']) {
      testWidgets('$fs $reason row uses its own wording', (tester) async {
        final state = await show(
          tester,
          Probe(refused: {'reason': reason, 'fileSystem': fs}),
        );
        final key = 'shrink_reason_$reason${fs == 'ntfs' ? '' : '_linux'}';
        final other = 'shrink_reason_$reason${fs == 'ntfs' ? '_linux' : ''}';
        expect(find.text(state.t(key)), findsOneWidget);
        expect(find.text(state.t(other)), findsNothing);
        expect(state.t(key), isNot(key));
      });
    }
  }

  testWidgets('Windows lines stay off a Linux row', (tester) async {
    final state = await show(
      tester,
      Probe(
        recovery: true,
        firstRow: {
          'fileSystem': 'ext4',
          'system': {'kind': 'linux', 'name': 'Fedora'},
        },
      ),
    );
    await pick(tester, 2);
    await prepare(tester);
    expect(find.byKey(const ValueKey('shrink-summary')), findsOneWidget);
    expect(find.text(state.t('shrink_chkdsk_note')), findsNothing);
    expect(find.text(state.t('shrink_recovery_note')), findsNothing);
    // Hibernation the probe cannot see: the user is asked to make sure.
    expect(find.text(state.t('shrink_linux_hibernation_check')), findsWidgets);
  });

  testWidgets('neutral texts name no single system in any language', (
    tester,
  ) async {
    for (final code in ['en', 'tr', 'de', 'es', 'fr']) {
      for (final key in ['shrink_option', 'shrink_guide']) {
        final text = catalog.translate(code, key);
        expect(text.contains('Windows'), isFalse, reason: '$code $key');
        expect(text.contains('NTFS'), isFalse, reason: '$code $key');
      }
    }
    expect(
      catalog.translate('tr', 'shrink_option'),
      'Bir bölümü küçült ve yanına kur',
    );
  });

  testWidgets('every reason has a text in every language', (tester) async {
    for (final reason in ShrinkReason.values) {
      for (final code in [
        'tr',
        'en',
        'de',
        'es',
        'fr',
        'it',
        'pt_BR',
        'ru',
        'ja',
        'zh_CN',
        'ar',
        'fa',
      ]) {
        final text = catalog.translate(code, 'shrink_reason_${reason.wire}');
        expect(text, isNot(startsWith('shrink_reason_')), reason: code);
      }
    }
  });

  testWidgets('the slider spans the row bounds and starts at the default', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    final value = slider(tester);
    expect(value.min, 42 * gib);
    expect(value.max, 49 * gib);
    expect(value.value, 45 * gib);
    // The three presets show the bounds and the default; the default is on.
    for (final (key, bytes) in [
      ('min', 42 * gib),
      ('default', 45 * gib),
      ('max', 49 * gib),
    ]) {
      expect(
        find.descendant(
          of: find.byKey(ValueKey('shrink-preset-$key')),
          matching: find.text(formatGb(bytes)),
        ),
        findsOneWidget,
        reason: key,
      );
    }
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('shrink-preset-default')),
        matching: find.text(state.t('size_default')),
      ),
      findsOneWidget,
    );
    expect(find.text(formatGb(45 * gib)), findsWidgets);
  });

  testWidgets('the field clamps to the bounds and moves the slider', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    // The presets, the slider and the dial keys all stay in [min, max].
    await tapKey(tester, 'shrink-preset-max');
    expect(slider(tester).value, 49 * gib);
    expect(
      find.text(state.t('shrink_ro_size', {'size': replaceSize(49 * gib)})),
      findsOneWidget,
    );
    slider(tester).onChanged!(1000.0 * gib);
    await tester.pumpAndSettle();
    expect(slider(tester).value, 49 * gib);
    slider(tester).onChanged!(1.0 * gib);
    await tester.pumpAndSettle();
    expect(slider(tester).value, 42 * gib);
    slider(tester).onChanged!(44.4 * gib);
    await tester.pumpAndSettle();
    expect(slider(tester).value, 44 * gib, reason: 'whole GiB');
    await tapKey(tester, 'shrink-preset-min');
    expect(slider(tester).value, 42 * gib);
    await focusRing(tester);
    await press(tester, LogicalKeyboardKey.arrowDown, 5);
    expect(slider(tester).value, 42 * gib);
    await press(tester, LogicalKeyboardKey.pageUp);
    expect(slider(tester).value, 49 * gib, reason: '+10 stops at max');
    // Both sizes are shown.
    expect(
      find.textContaining(state.t('shrink_ro_size', {'size': ''})),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        state.t('shrink_keep_size', {'label': 'Windows 11 #2', 'size': ''}),
      ),
      findsOneWidget,
    );
  });

  testWidgets('the helper gets the clamped size; the tick gates next', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    await pick(tester, 2);
    slider(tester).onChanged!(1000.0 * gib);
    await tester.pumpAndSettle();
    // Nothing planned yet: Devam makes the plan, it does not install.
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-backup-check')), findsNothing);
    await prepare(tester);
    expect(probe.calls, contains('validate:2'));
    expect(probe.sizes.single, 49 * gib);
    expect(state.selectedShrinkPlan, isNotNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsOneWidget);
    expect(find.text(state.t('shrink_chkdsk_note')), findsOneWidget);
    expect(find.text(state.t('shrink_recovery_note')), findsNothing);
    expect(find.text(state.t('shrink_linux_hibernation_check')), findsNothing);
    expect(
      find.text(state.t('replace_layout_boot', {'size': '2.0 GiB'})),
      findsOneWidget,
    );
    // Planned but not ticked: still no way on (the tick is on the Summary).
    await tester.tap(next(state));
    await tester.pumpAndSettle();
    expect(summaryEnabled(tester), isFalse);
    await tapKey(tester, 'shrink-backup-check');
    expect(summaryEnabled(tester), isTrue);
    expect(state.confirmedShrinkPlan, isNull);
    await tester.tap(summaryAction);
    await tester.pumpAndSettle();
    expect(
      identical(state.confirmedShrinkPlan, state.selectedShrinkPlan),
      isTrue,
    );
    expect(state.currentStep, 2);
  });

  testWidgets('changing the size or the row takes the plan and tick away', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tick(tester);
    expect(summaryEnabled(tester), isTrue);
    await leaveSummary(tester);
    await tapKey(tester, 'shrink-preset-min');
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(find.byKey(const ValueKey('shrink-backup-check')), findsNothing);
    await prepare(tester);
    await tick(tester);
    expect(summaryEnabled(tester), isTrue);
    // The row: back to the partition question, choose it again.
    await leaveSummary(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    await tester.tap(find.byKey(const ValueKey('shrink-row-2')));
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(slider(tester).value, 45 * gib, reason: 'back at the default');
  });

  testWidgets('cancelling the dialog confirms nothing', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tick(tester);
    await leaveSummary(tester);
    expect(state.confirmedShrinkPlan, isNull);
    expect(state.currentStep, 1);
  });

  testWidgets('a resumable row has one size and says so', (tester) async {
    final state = await show(tester, Probe(resumable: true));
    await pick(tester, 2);
    expect(find.text(state.t('shrink_resume_note')), findsOneWidget);
    expect(slider(tester).onChanged, isNull);
    // The presets do nothing and the ring has no knob.
    await tester.tap(find.byKey(const ValueKey('shrink-preset-max')));
    await tester.pumpAndSettle();
    expect(slider(tester).value, 47 * gib);
    expect(ring(tester).dial, isNull);
    expect(find.text(formatGb(47 * gib)), findsWidgets);
  });

  testWidgets('a recovery partition right after N is said to stay as it is', (
    tester,
  ) async {
    final state = await show(tester, Probe(recovery: true));
    await pick(tester, 2);
    await prepare(tester);
    expect(find.text(state.t('shrink_recovery_note')), findsOneWidget);
  });

  testWidgets('two ESPs make the whole option unavailable with its text', (
    tester,
  ) async {
    final state = await show(tester, Probe(twoEsps: true));
    expect(find.byKey(const ValueKey('shrink-esp-two')), findsOneWidget);
    expect(find.byKey(const ValueKey('shrink-row-2')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('a refused validation leaves nothing selected', (tester) async {
    final state = await show(tester, Probe(failValidate: true));
    await pick(tester, 2);
    await prepare(tester);
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(find.byKey(const ValueKey('shrink-backup-check')), findsNothing);
    // The error stays on the question; Devam can try again.
    expect(find.byKey(const ValueKey('shrink-error')), findsOneWidget);
  });

  testWidgets('a systems rescan drops the plan and the tick', (tester) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tick(tester);
    expect(summaryEnabled(tester), isTrue);
    // The rescan lives on the method question: back to it, rescan, ask again.
    await leaveSummary(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    final rescan = find.text(state.t('systems_rescan'));
    await tester.ensureVisible(rescan);
    await tester.tap(rescan);
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shrink-row-2')), findsOneWidget);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('leaving the method and coming back leaves next disabled', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    await tick(tester);
    state.updatePartitionMethod('full');
    await tester.pumpAndSettle();
    state.updatePartitionMethod('shrink');
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-summary')), findsNothing);
    expect(find.byKey(const ValueKey('shrink-backup-check')), findsNothing);
  });

  // New in the redesign.

  testWidgets('the partition question goes on only once a row is chosen', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    expect(find.text(state.t('shrink_q_title')), findsOneWidget);
    expect(nextEnabled(tester, state), isFalse);
    await tester.tap(find.byKey(const ValueKey('shrink-row-2')));
    await tester.pumpAndSettle();
    expect(nextEnabled(tester, state), isTrue);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.text(state.t('size_q_title')), findsOneWidget);
  });

  testWidgets('one shrinkable row goes straight to the size question', (
    tester,
  ) async {
    final state = await show(tester, Probe(recovery: true));
    expect(find.text(state.t('size_q_title')), findsOneWidget);
    expect(
      find.text(
        state.t('size_q_sub', {
          'label': 'Windows 11 #2',
          'size': formatGb(166721536 * 512),
        }),
      ),
      findsOneWidget,
    );
  });

  testWidgets('tapping an unusable slice explains it and selects nothing', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    final why = find.byKey(const ValueKey('ring-why'));
    expect(why, findsNothing);
    expect(find.text(state.t('ring_hint_tap')), findsOneWidget);
    // Slices: efi (1, no row), windows (2), free, data (7, hibernated), free.
    ring(tester).onSegmentTap!(3);
    await tester.pumpAndSettle();
    expect(why, findsOneWidget);
    expect(tester.widget<Text>(why).data, state.t('shrink_reason_hibernated'));
    expect(tester.widget<Text>(why).style!.color, RoColors.warn);
    expect(nextEnabled(tester, state), isFalse);
    // The ESP and a free slice: nothing is chosen and the explanation goes.
    ring(tester).onSegmentTap!(0);
    await tester.pumpAndSettle();
    expect(why, findsNothing);
    expect(nextEnabled(tester, state), isFalse);
    ring(tester).onSegmentTap!(2);
    await tester.pumpAndSettle();
    expect(nextEnabled(tester, state), isFalse);
  });

  testWidgets('tapping a usable slice chooses it and marks it', (tester) async {
    final state = await show(tester, Probe());
    ring(tester).onSegmentTap!(1);
    await tester.pumpAndSettle();
    expect(nextEnabled(tester, state), isTrue);
    final marked = ring(tester).segments.where((s) => s.emphasized);
    expect(marked, hasLength(1));
    expect(marked.single.color, RoColors.accent);
    expect(marked.single.hatched, isFalse, reason: 'it is shrunk, not erased');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('shrink-row-2')),
        matching: find.text('#2 · Windows 11'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('the Ro-ASD part is the tail of the partition on the ring', (
    tester,
  ) async {
    await show(tester, Probe());
    await pick(tester, 2);
    RingSegment tail() =>
        ring(tester).segments.singleWhere((s) => s.emphasized);
    expect(tail().color, RoColors.accent);
    expect(tail().value, 45 * gib);
    // The knob sits where the Ro part starts.
    double before() {
      var sum = 0.0, total = 0.0;
      var seen = false;
      for (final segment in ring(tester).segments) {
        if (segment.emphasized) seen = true;
        if (!seen) sum += segment.value;
        total += segment.value;
      }
      return sum / total;
    }

    expect(ring(tester).dial!.fraction, closeTo(before(), 1e-9));
    await tapKey(tester, 'shrink-preset-max');
    expect(tail().value, 49 * gib);
    expect(ring(tester).dial!.fraction, closeTo(before(), 1e-9));
  });

  testWidgets('back to the partitions drops the plan but keeps the rows', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    await pick(tester, 2);
    await prepare(tester);
    await tick(tester);
    expect(summaryEnabled(tester), isTrue);
    await leaveSummary(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNull);
    expect(find.byKey(const ValueKey('shrink-row-2')), findsOneWidget);
    expect(find.byKey(const ValueKey('shrink-row-7')), findsOneWidget);
    expect(probe.calls.where((c) => c == 'describe'), hasLength(1));
    // The earlier choice is still the chosen row; Devam goes on to its size
    // without a plan or a tick.
    expect(nextEnabled(tester, state), isTrue);
    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shrink-backup-check')), findsNothing);
    expect(state.confirmedShrinkPlan, isNull);
    // The answer row of the partition does the same.
    await prepare(tester);
    await tick(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-answer-3')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shrink-row-2')), findsOneWidget);
    expect(state.selectedShrinkPlan, isNull);
  });

  testWidgets('the dial moves one GiB per arrow key and stops at the bounds', (
    tester,
  ) async {
    final probe = Probe();
    final state = await show(tester, probe);
    await pick(tester, 2);
    await prepare(tester);
    expect(state.selectedShrinkPlan, isNotNull);
    await focusRing(tester);
    await press(tester, LogicalKeyboardKey.arrowUp, 3);
    expect(slider(tester).value, 48 * gib);
    expect(state.selectedShrinkPlan, isNull, reason: 'a new size voids it');
    await press(tester, LogicalKeyboardKey.arrowUp, 12);
    expect(slider(tester).value, 49 * gib);
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(slider(tester).value, 48 * gib);
    await press(tester, LogicalKeyboardKey.pageDown);
    expect(slider(tester).value, 42 * gib, reason: '-10 stops at min');
    await press(tester, LogicalKeyboardKey.arrowLeft, 20);
    expect(slider(tester).value, 42 * gib);
    expect(
      find.byKey(const ValueKey('ro-ring-dial')),
      findsOneWidget,
      reason: 'labelled for screen readers',
    );
  });

  testWidgets('a drag previews the size and commits it on release', (
    tester,
  ) async {
    final state = await show(tester, Probe());
    await pick(tester, 2);
    await prepare(tester);
    expect(state.selectedShrinkPlan, isNotNull);
    var dial = ring(tester).dial!;
    final start = dial.fraction;
    dial.onDragStart!();
    // The disk is about 256 GiB round: a GiB is about 1/256 of the ring, and
    // a bigger Ro-ASD part starts earlier.
    dial.onFraction(start - 3 / 256);
    await tester.pump();
    expect(find.text(formatGb(48 * gib)), findsWidgets, reason: 'the preview');
    expect(
      state.selectedShrinkPlan,
      isNotNull,
      reason: 'nothing is committed while the knob is held',
    );
    dial.onFraction(start - 100 / 256);
    await tester.pump();
    expect(find.text(formatGb(49 * gib)), findsWidgets, reason: 'clamped');
    dial.onFraction(start + 100 / 256);
    await tester.pump();
    expect(find.text(formatGb(42 * gib)), findsWidgets, reason: 'clamped');
    dial.onFraction(start - 4 / 256);
    await tester.pump();
    dial = ring(tester).dial!;
    dial.onDragEnd!();
    await tester.pumpAndSettle();
    expect(slider(tester).value, 49 * gib, reason: 'the last preview');
    expect(state.selectedShrinkPlan, isNull, reason: 'a new size');
    // A tap on the ring is not a drag: it commits at once.
    ring(tester).dial!.onFraction(start - 1 / 256);
    await tester.pumpAndSettle();
    expect(slider(tester).value, 46 * gib);
  });

  testWidgets('the validation spinner shows on Devam and the controls wait', (
    tester,
  ) async {
    final probe = Probe()..hold = Completer<void>();
    final state = await show(tester, probe);
    await pick(tester, 2);
    await tester.tap(primary);
    await tester.pump();
    expect(probe.calls, contains('validate:2'));
    expect(nextEnabled(tester, state), isFalse);
    expect(slider(tester).onChanged, isNull);
    await tester.tap(find.byKey(const ValueKey('shrink-preset-max')));
    await tester.pump();
    expect(slider(tester).value, 45 * gib);
    final back = tester.widget<TextButton>(
      find.byKey(const ValueKey('rehber-back')),
    );
    expect(back.onPressed, isNull, reason: 'no jump while validating');
    probe.hold!.complete();
    await tester.pumpAndSettle();
    expect(state.selectedShrinkPlan, isNotNull);
  });
}
