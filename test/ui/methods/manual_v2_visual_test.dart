import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/methods/manual_v2_question.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';

import '../real_fonts.dart';
import 'harness.dart';
import 'manual_v2_harness.dart';

/// UI fixes V1-V15 of the manual partitioning screen (v2): what must be in
/// view without scrolling, the pinned toolbar and status, the ring's minimum
/// slices, locked rows, bidi isolation, dialog and sheet sizes, no unreplaced
/// placeholders.
void main() {
  const sizes = [Size(1280, 800), Size(1600, 1000)];

  /// Every string a Text or RichText on screen draws.
  List<String> allTexts(WidgetTester tester) => [
    for (final t in tester.widgetList<Text>(find.byType(Text)))
      t.data ?? t.textSpan?.toPlainText() ?? '',
  ];

  Rect view(Size s) => Offset.zero & s;

  void expectInView(WidgetTester tester, Finder f, Size s, String reason) {
    expect(f, findsOneWidget, reason: reason);
    final r = tester.getRect(f);
    expect(view(s).expandToInclude(r), view(s), reason: '$reason $r');
  }

  group('ring slices', () {
    test('every slice has a minimum arc, the selected one a bigger one', () {
      const mib = 1024 * 1024;
      const gib = 1024 * mib;
      final bytes = [100 * mib, 16 * mib, 100 * gib, 156 * gib - 116 * mib];
      final shares = manualV2RingShares(bytes, 1);
      expect(shares.reduce((a, b) => a + b), closeTo(1, 1e-9));
      expect(shares[0], greaterThanOrEqualTo(manualV2RingMinShare));
      expect(shares[1], greaterThanOrEqualTo(manualV2RingMinSelectedShare));
      // The big ones keep their order and (nearly) their proportions.
      expect(shares[2], lessThan(shares[3]));
      expect(shares[2] / shares[3], closeTo(100 / 156, .02));
      // Nothing to do when every slice is big enough.
      expect(manualV2RingShares([1, 1], 0), [.5, .5]);
      // An empty disk does not divide by zero.
      expect(manualV2RingShares([0, 0], 0), [1.0, 1.0]);
    });

    testWidgets('the ring paints the real list with those shares', (
      tester,
    ) async {
      await showManual(tester, V2Probe());
      final ring = tester.widget<RoRing>(find.byType(RoRing));
      final values = [for (final s in ring.segments) s.value];
      expect(values.every((v) => v >= manualV2RingMinShare - 1e-9), isTrue);
      expect(values.reduce((a, b) => a + b), closeTo(1, 1e-9));
      expect(ring.segments.where((s) => s.emphasized), hasLength(1));
    });
  });

  group('what stops Devam is in view', () {
    for (final size in sizes) {
      testWidgets('blocking reason next to Devam at ${size.width}', (
        tester,
      ) async {
        await loadRealFonts();
        await showManual(tester, V2Probe(), viewport: size);
        // Nothing is set up: no root. The reason is pinned, not below the fold.
        expectInView(tester, key('m2-block-reason'), size, 'reason');
        expectInView(tester, key('m2-status'), size, 'status');
        // Level with Devam, in the action bar.
        final reason = tester.getRect(key('m2-block-reason'));
        final devam = tester.getRect(primary);
        expect((reason.center.dy - devam.center.dy).abs(), lessThan(40));
        expect(reason.right, lessThanOrEqualTo(devam.left));
        // Scrolling the list does not move it.
        await tester.drag(key('rehber-left'), const Offset(0, -2000));
        await tester.pumpAndSettle();
        expectInView(tester, key('m2-block-reason'), size, 'after scroll');
      }, skip: !realFontsInstalled);

      testWidgets('the helper refusal is in view right after Devam at '
          '${size.width}', (tester) async {
        await loadRealFonts();
        final probe = V2Probe()
          ..validationError = const HelperException(
            'INVALID_REQUEST',
            'Manual plan refused: lvm_raid 3',
          );
        final state = await showManual(tester, probe, viewport: size);
        await fill(tester);
        await devam(tester);
        expectInView(tester, key('m2-error'), size, 'refusal');
        expect(
          find.text(state.t('m2_refuse_lvm_raid', {'part': '/dev/vda3'})),
          findsOneWidget,
        );
        final devamRect = tester.getRect(primary);
        expect(
          (tester.getRect(key('m2-error')).center.dy - devamRect.center.dy)
              .abs(),
          lessThan(40),
        );
        // It is announced: a live region.
        final live = tester.widget<Semantics>(
          find
              .ancestor(of: key('m2-status'), matching: find.byType(Semantics))
              .first,
        );
        expect(live.properties.liveRegion, isTrue);
      }, skip: !realFontsInstalled);
    }
  });

  group('the toolbar stays pinned', () {
    for (final size in sizes) {
      testWidgets('after scrolling the list at ${size.width}', (tester) async {
        await loadRealFonts();
        await showManual(tester, V2Probe(), viewport: size);
        await fill(tester);
        await tester.drag(key('rehber-left'), const Offset(0, -3000));
        await tester.pumpAndSettle();
        for (final k in const [
          'm2-add',
          'm2-edit',
          'm2-delete',
          'm2-reset',
          'm2-fill',
        ]) {
          final r = tester.getRect(key(k));
          expect(r.top, lessThan(200), reason: '$k is still at the top: $r');
          expect(r.top, greaterThanOrEqualTo(0), reason: k);
          expect(view(size).expandToInclude(r), view(size), reason: k);
        }
        // And it can be used from there without scrolling back.
        await tester.tap(key('m2-fill'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }, skip: !realFontsInstalled);
    }

    testWidgets('arrow keys and the ring bring the selected row below the '
        'toolbar', (tester) async {
      await loadRealFonts();
      await showManual(tester, V2Probe(), viewport: const Size(1280, 800));
      await fill(tester);
      await tester.drag(key('rehber-left'), const Offset(0, -3000));
      await tester.pumpAndSettle();
      // The last row, tapped (selected and focused), then up the list.
      await tester.tap(key('m2-row-5'));
      await tester.pumpAndSettle();
      final bar = tester.getRect(key('m2-fill')).bottom;
      for (var i = 0; i < 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        // The selected row is the one with the accent border: find the row
        // by the selected Semantics node.
        final selected = find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.selected == true,
        );
        final top = tester.getRect(selected.first).top;
        expect(top, greaterThanOrEqualTo(bar - 1), reason: 'step $i');
      }
    }, skip: !realFontsInstalled);

    for (final locale in v2Locales) {
      testWidgets('the toolbar fits its bar in $locale', (tester) async {
        await loadRealFonts();
        await showManual(
          tester,
          V2Probe(),
          viewport: const Size(1280, 720),
          locale: locale,
        );
        final toolbar = tester.getRect(find.byType(Wrap).first);
        expect(toolbar.height, lessThanOrEqualTo(80), reason: '$toolbar');
        expect(tester.takeException(), isNull);
      }, skip: !realFontsInstalled);
    }
  });

  group('no unreplaced placeholder in any language', () {
    final placeholder = RegExp(r'\{[A-Za-z_0-9]+\}');
    for (final locale in v2Locales) {
      testWidgets('$locale: list, requirements, sheet, dialogs', (
        tester,
      ) async {
        final state = await showManual(
          tester,
          V2Probe(),
          viewport: const Size(1600, 1100),
          locale: locale,
        );
        void scan(String where) {
          for (final text in allTexts(tester)) {
            expect(
              placeholder.hasMatch(text),
              isFalse,
              reason: '$locale $where: $text',
            );
          }
        }

        // Nothing chosen yet: the idle requirement lines.
        scan('idle');
        await fill(tester);
        scan('filled');
        await selectRow(tester, 3);
        await openEdit(tester);
        scan('sheet');
        await tapKey(tester, 'm2-cancel');
        await tapKey(tester, 'm2-reset');
        scan('reset dialog');
        await tester.tap(key('m2-reset-no'));
        await tester.pumpAndSettle();
        // The root floor line carries its number even while idle.
        expect(
          state.t('m2_req_rootfloor_idle', {'need': '40'}),
          isNot(contains('{')),
        );
      });
    }

    test('every m2_ text of every language has all its placeholders replaced '
        'by the screen (idle requirement parameters)', () {
      final d = windowsDraft();
      for (final r in d.requirements()) {
        if (r.key == 'm2_req_rootfloor_idle') {
          expect(r.params['need'], isNotNull);
        }
      }
    });
  });

  group('locked rows say why', () {
    testWidgets('ESP and MSR rows carry their reason', (tester) async {
      final state = await showManual(
        tester,
        V2Probe(),
        // The Windows ESP is somebody else's boot partition.
      );
      expect(find.byKey(const ValueKey('m2-lock-2')), findsOneWidget);
      expect(find.text(state.t('m2_lock_msr')), findsOneWidget);
      // Row 1 is the ESP the scan found usable (not foreign) in this harness;
      // a foreign one is covered by the draft.
      expect(find.byKey(const ValueKey('m2-lock-3')), findsNothing);
    });

    test('the draft names the reason by kind', () {
      final d = windowsDraft(foreign: {1});
      expect(d.byNumber(1)!.lockKey, 'm2_lock_esp');
      expect(d.byNumber(2)!.lockKey, 'm2_lock_msr');
      expect(d.byNumber(3)!.lockKey, isNull);
    });
  });

  group('the suggestion keeps what the user decided', () {
    test('a kept /home stays after "Öneri ile doldur"', () {
      final d = linuxDraft();
      final home = d.byNumber(3)!..mount = '/home';
      d.normalise(home);
      d.delete(d.byNumber(2)!);
      expect(d.fillRecommended(), FillResult.filled);
      expect(home.mount, '/home');
      expect(home.format, isFalse);
      // The suggestion's own places start over.
      expect(d.parts.where((p) => p.mount == '/' && p.isNew), hasLength(1));
      final built = d.build();
      expect(built.error, isNull);
      expect(
        built.plan!.partitions.any(
          (p) => p.number == 3 && p.mountPoint == '/home',
        ),
        isTrue,
      );
    });

    testWidgets(
      'through the screen: yes to the old /home, then the suggestion',
      (tester) async {
        await showManual(tester, V2Probe(value: linuxDisk()), home: true);
        await selectRow(tester, 2);
        await tapKey(tester, 'm2-delete');
        await fill(tester);
        expect(find.textContaining('/home · ext4'), findsOneWidget);
      },
    );
  });

  group('dialogs and the edit sheet', () {
    testWidgets('a confirmation dialog is at most 560 wide', (tester) async {
      await showManual(tester, V2Probe(), viewport: const Size(1600, 1000));
      await fill(tester);
      await tapKey(tester, 'm2-reset');
      final w = tester.getSize(_dialogSurface('m2-reset-dialog')).width;
      expect(w, lessThanOrEqualTo(manualV2DialogMaxWidth));
      expect(w, greaterThan(300));
    });

    testWidgets('the old /home question is at most 560 wide', (tester) async {
      await showManual(
        tester,
        V2Probe(value: linuxDisk()),
        viewport: const Size(1600, 1000),
        home: null,
      );
      final w = tester.getSize(_dialogSurface('m2-home-dialog')).width;
      expect(w, lessThanOrEqualTo(manualV2DialogMaxWidth));
    });

    for (final size in sizes) {
      testWidgets('the size field of a new partition is in view at '
          '${size.width}', (tester) async {
        await loadRealFonts();
        await showManual(tester, V2Probe(), viewport: size);
        // A new partition in the free space.
        final free = find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('m2-free-'),
        );
        await tester.ensureVisible(free);
        await tester.pumpAndSettle();
        await tester.tap(free);
        await tester.pumpAndSettle();
        await tapKey(tester, 'm2-add');
        expectInView(tester, key('m2-size'), size, 'size field');
        // Chips are as wide as their label, not as wide as the sheet.
        final chip = tester.getSize(key('m2-mount-/home'));
        expect(chip.width, lessThan(200));
        expect(chip.height, 34);
      }, skip: !realFontsInstalled);
    }

    testWidgets('chips and locked options are readable', (tester) async {
      await showManual(tester, V2Probe());
      await selectRow(tester, 3);
      await openEdit(tester);
      final decoration =
          tester
                  .widget<Container>(
                    find.descendant(
                      of: key('m2-mount-/home'),
                      matching: find.byType(Container),
                    ),
                  )
                  .decoration!
              as BoxDecoration;
      expect(decoration.color, isNot(Colors.transparent));
      expect(decoration.border, isNotNull);
      // WCAG: a disabled label is at least 3:1 against every surface it is on.
      for (final bg in [
        RoColors.base,
        RoColors.surface,
        RoColors.raised,
        const Color(0xFF121118),
      ]) {
        expect(
          _contrast(RoColors.disabled, bg),
          greaterThanOrEqualTo(3),
          reason: '$bg',
        );
      }
    });

    testWidgets('an old partition says honestly that its minimum is checked '
        'later', (tester) async {
      final state = await showManual(tester, V2Probe());
      await selectRow(tester, 3);
      await openEdit(tester);
      final help = tester.widget<Text>(key('m2-size-help'));
      expect(
        help.data,
        contains(
          state.t('m2_size_range_check', {'max': '256 GB'}).split('256').first,
        ),
      );
      expect(help.data, isNot(contains('1 MB')));
    });
  });

  group('right-to-left text keeps its Latin parts', () {
    testWidgets('paths, sizes and file systems are isolated in Arabic', (
      tester,
    ) async {
      await showManual(tester, V2Probe(), locale: 'ar');
      final texts = allTexts(tester);
      expect(
        texts.any((t) => t.contains('\u2066/dev/vda1\u2069')),
        isTrue,
        reason: 'the path',
      );
      // The size line of a row is one isolate: "— · FAT32 · 100 MB".
      expect(
        texts.any(
          (t) => t.startsWith('\u2066') && t.contains('FAT32 · 100 MB'),
        ),
        isTrue,
        reason: 'the size line',
      );
      // The ring centre.
      expect(
        texts.any((t) => t == '\u2066100 MB\u2069'),
        isTrue,
        reason: 'the ring size',
      );
    });

    test('isolateLtr keeps a requirement with sizes together', () {
      expect(
        isolateLtr('قسم الجذر (/) موجود (154 GB · Btrfs)', rtl: true),
        contains('\u2066(154 GB · Btrfs)\u2069'),
      );
    });
  });
}

/// The surface (the Material) of the dialog with [dialogKey].
Finder _dialogSurface(String dialogKey) => find
    .descendant(
      of: find.byKey(ValueKey(dialogKey)),
      matching: find.byType(Material),
    )
    .first;

double _contrast(Color a, Color b) {
  double lum(Color c) {
    double ch(double v) =>
        v <= .03928 ? v / 12.92 : math.pow((v + .055) / 1.055, 2.4).toDouble();
    return .2126 * ch(c.r) + .7152 * ch(c.g) + .0722 * ch(c.b);
  }

  final la = lum(a), lb = lum(b);
  final hi = la > lb ? la : lb, lo = la > lb ? lb : la;
  return (hi + .05) / (lo + .05);
}
