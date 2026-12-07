import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/widgets/shrink_partition_picker.dart';
import 'package:ro_installer/ui/methods/shrink_questions.dart';

import '../real_fonts.dart';
import 'harness.dart';
import 'shrink_port_test.dart' show Probe;

void main() {
  // The size question with a plan made (layout lines, notes, the tick) must
  // not scroll at 1280x720, with and without the shell's 120 px of header;
  // Devam stays on screen and the ring keeps at least 200 px. The recovery
  // fixture gives the longest list of notes (recovery + chkdsk).
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    for (final chrome in const [0.0, 120.0]) {
      for (final planned in const [false, true]) {
        testWidgets('size question ${planned ? 'with' : 'without'} a plan '
            'fits 1280x720 without scrolling '
            '(${locale.languageCode}, chrome ${chrome.toInt()})', (
          tester,
        ) async {
          await loadRealFonts();
          final state = await pumpDiskStep(
            tester,
            helper: Probe(recovery: true),
            size: const Size(1280, 720),
            locale: locale,
            chrome: chrome,
          );
          await chooseMethod(tester, 'shrink');
          // One row on offer: straight to the size question.
          expect(find.byKey(const ValueKey('shrink-slider')), findsOneWidget);
          if (planned) {
            await tester.tap(primary);
            await tester.pumpAndSettle();
            expect(state.selectedShrinkPlan, isNotNull);
          }
          expect(tester.takeException(), isNull);
          final scrollable = tester.state<ScrollableState>(
            find.descendant(
              of: find.byKey(const ValueKey('rehber-left')),
              matching: find.byType(Scrollable),
            ),
          );
          expect(scrollable.position.maxScrollExtent, 0);
          expectUnderRingInside(tester);
          final view = Offset.zero & const Size(1280, 720);
          for (final key in [
            'shrink-preset-min',
            'shrink-slider',
            'rehber-primary',
            if (planned) 'shrink-backup-check',
          ]) {
            final rect = tester.getRect(find.byKey(ValueKey(key)));
            expect(view.expandToInclude(rect), view, reason: key);
          }
          final dial = find.byKey(const ValueKey('ro-ring-dial'));
          final box = tester.renderObject<RenderBox>(dial);
          final diameter =
              box.localToGlobal(box.size.bottomRight(Offset.zero)).dx -
              box.localToGlobal(Offset.zero).dx;
          expect(diameter, greaterThanOrEqualTo(200));
          if (planned) {
            await tester.tap(find.byKey(const ValueKey('shrink-backup-check')));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
          }
        }, skip: !realFontsInstalled);
      }
    }
  }

  // The notes say what happens to the other partitions (recovery stays,
  // chkdsk, resume): never scaled down, never hidden, and the question
  // still fits. The resumable NTFS candidate with a recovery partition after
  // it gives the most of them.
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    for (final chrome in const [0.0, 120.0]) {
      testWidgets('size question notes render at natural size at 1280x720 '
          '(${locale.languageCode}, chrome ${chrome.toInt()})', (tester) async {
        await loadRealFonts();
        final state = await pumpDiskStep(
          tester,
          helper: Probe(recovery: true, resumable: true),
          size: const Size(1280, 720),
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(tester, 'shrink');
        await tester.tap(primary);
        await tester.pumpAndSettle();
        final plan = state.selectedShrinkPlan!;
        expect(tester.takeException(), isNull);
        final selection = tester
            .widget<ShrinkSizeQuestionView>(find.byType(ShrinkSizeQuestionView))
            .flow
            .shrink!;
        final notes = shrinkNoteLines(state, selection);
        expect(notes, hasLength(3));
        final lines = [
          state.t('replace_layout_title'),
          ...shrinkLayoutLines(state, plan),
          ...notes,
        ];
        final view = Offset.zero & const Size(1280, 720);
        for (final line in lines) {
          final text = find.text(line);
          expect(text, findsOneWidget, reason: line);
          final rect = tester.getRect(text);
          expect(view.expandToInclude(rect), view, reason: line);
          expect(rect.height, greaterThanOrEqualTo(13), reason: line);
          expectNaturalSize(tester, text, line);
        }
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('rehber-left')),
            matching: find.byType(Scrollable),
          ),
        );
        expect(scrollable.position.maxScrollExtent, 0);
        expectUnderRingInside(tester);
        for (final key in const ['shrink-backup-check', 'rehber-primary']) {
          final rect = tester.getRect(find.byKey(ValueKey(key)));
          expect(view.expandToInclude(rect), view, reason: key);
        }
        expect(tester.takeException(), isNull);
      }, skip: !realFontsInstalled);
    }
  }

  // The partition question: the hint and the reason a tapped, refused slice
  // gives are natural size too.
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    for (final chrome in const [0.0, 120.0]) {
      testWidgets('partition question hint and reason render at natural size '
          'at 1280x720 (${locale.languageCode}, chrome ${chrome.toInt()})', (
        tester,
      ) async {
        await loadRealFonts();
        final probe = Probe(refused: const {'reason': 'shares_boot_dir'});
        final state = await pumpDiskStep(
          tester,
          helper: probe,
          size: const Size(1280, 720),
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(tester, 'shrink');
        expect(find.byKey(const ValueKey('shrink-row-7')), findsOneWidget);
        final view = Offset.zero & const Size(1280, 720);
        void natural(Finder text, String reason) {
          expect(text, findsOneWidget, reason: reason);
          final rect = tester.getRect(text);
          expect(view.expandToInclude(rect), view, reason: reason);
          expect(rect.height, greaterThanOrEqualTo(13), reason: reason);
          expectNaturalSize(tester, text, reason);
        }

        natural(find.text(state.t('ring_hint_tap')), 'ring-hint');
        // Slices: efi (1), windows (2), free, windows (7, refused), free.
        tester.widget<RoRing>(find.byType(RoRing)).onSegmentTap!(3);
        await tester.pumpAndSettle();
        natural(find.byKey(const ValueKey('ring-why')), 'ring-why');
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('rehber-left')),
            matching: find.byType(Scrollable),
          ),
        );
        expect(scrollable.position.maxScrollExtent, 0);
        expectUnderRingInside(tester);
        expect(view.expandToInclude(tester.getRect(primary)), view);
        expect(tester.takeException(), isNull);
      }, skip: !realFontsInstalled);
    }
  }
}
