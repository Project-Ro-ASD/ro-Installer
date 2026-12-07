import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../real_fonts.dart';
import 'harness.dart';
import 'replace_port_test.dart' show Probe;

void main() {
  // The replace question with a plan chosen (layout, leftovers, warnings and
  // the tick) must not scroll at 1280x720, with and without the shell's
  // 120 px of header; Devam stays on screen.
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    for (final chrome in const [0.0, 120.0]) {
      testWidgets('replace question with a plan fits 1280x720 without '
          'scrolling (${locale.languageCode}, chrome ${chrome.toInt()})', (
        tester,
      ) async {
        await loadRealFonts();
        final state = await pumpDiskStep(
          tester,
          helper: Probe(),
          size: const Size(1280, 720),
          locale: locale,
          chrome: chrome,
        );
        await chooseMethod(tester, 'replace');
        await tester.tap(find.byKey(const ValueKey('replace-row-2')));
        await tester.pumpAndSettle();
        expect(state.selectedReplacePlan, isNotNull);
        expect(tester.takeException(), isNull);
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('rehber-left')),
            matching: find.byType(Scrollable),
          ),
        );
        expect(scrollable.position.maxScrollExtent, 0);
        final view = Offset.zero & const Size(1280, 720);
        for (final key in const ['replace-confirm-check', 'rehber-primary']) {
          final rect = tester.getRect(find.byKey(ValueKey(key)));
          expect(view.expandToInclude(rect), view, reason: key);
        }
        await tester.tap(find.byKey(const ValueKey('replace-confirm-check')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }, skip: !realFontsInstalled);
    }
  }
}
