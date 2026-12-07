import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
