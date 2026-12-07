import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ro_installer/state/installer_state.dart';

import '../real_fonts.dart';
import 'harness.dart';

void main() {
  // The method question with systems listed must not scroll at 1280x720, and
  // the last option and Devam must be on screen; with and without the shell's
  // 120 px of header (the real window leaves the question about 528 px).
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    for (final chrome in const [0.0, 120.0]) {
      testWidgets('method question fits 1280x720 without scrolling '
          '(${locale.languageCode}, chrome ${chrome.toInt()})', (tester) async {
        await loadRealFonts();
        final client = MethodClient(
          systems: [
            scanOf(
              [
                systemJson('windows', 'Windows Boot Manager', '/dev/vda'),
                systemJson('linux', 'Fedora Linux', '/dev/vdb', 2),
                systemJson('linux', 'Ubuntu', '/dev/vdb', 3),
              ],
              unreadable: [
                {'disk': '/dev/vdb', 'partitionNumber': 4},
              ],
            ),
          ],
        );
        final state = await pumpDiskStep(
          tester,
          helper: client,
          size: const Size(1280, 720),
          locale: locale,
          chrome: chrome,
        );
        await openMethods(tester);
        expect(tester.takeException(), isNull);
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('rehber-left')),
            matching: find.byType(Scrollable),
          ),
        );
        expect(scrollable.position.maxScrollExtent, 0);
        final view = Offset.zero & const Size(1280, 720);
        for (final key in const ['method-manual', 'rehber-primary']) {
          final rect = tester.getRect(find.byKey(ValueKey(key)));
          expect(view.expandToInclude(rect), view, reason: key);
        }
        final title = tester.getRect(find.text(state.t('systems_title')));
        expect(view.expandToInclude(title), view, reason: 'systems block');
        expect(tester.takeException(), isNull);
      }, skip: !realFontsInstalled);
    }
  }
}
