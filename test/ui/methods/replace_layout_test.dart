import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/widgets/replace_partition_picker.dart';

import '../real_fonts.dart';
import '../../services/replace_helper_client_test.dart' as h;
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
        expectUnderRingInside(tester);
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

  // The most warnings at once: a Windows partition with a linked /boot, an
  // old Ro-ASD, four leftovers (three listed, the rest counted) and, in the
  // second variant, an old Fedora folder that blocks the install. Every
  // warning and plan line renders at natural size and the page still fits.
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    for (final chrome in const [0.0, 120.0]) {
      for (final taken in const [false, true]) {
        testWidgets('replace warnings render at natural size at 1280x720 '
            '(${locale.languageCode}, chrome ${chrome.toInt()}, '
            '${taken ? 'fedora taken' : 'plain'})', (tester) async {
          await loadRealFonts();
          final probe = Probe(
            rows: h.rows(
              changes: {
                2: {'linkedBoot': 'abcd-1234'},
                7: {'label': 'RoASD_Root'},
              },
            ),
            leftovers: [
              if (taken)
                {'action': 'keep', 'directory': 'Fedora', 'kind': 'linux'},
              {'action': 'hide', 'directory': 'Microsoft', 'kind': 'windows'},
              {'action': 'delete', 'directory': 'debian', 'kind': 'linux'},
              {'action': 'delete', 'directory': 'opensuse', 'kind': 'linux'},
              {'action': 'delete', 'directory': 'ubuntu', 'kind': 'linux'},
            ],
          );
          final state = await pumpDiskStep(
            tester,
            helper: probe,
            size: const Size(1280, 720),
            locale: locale,
            chrome: chrome,
          );
          await chooseMethod(tester, 'replace');
          await tester.tap(find.byKey(const ValueKey('replace-row-2')));
          await tester.pumpAndSettle();
          final plan = state.selectedReplacePlan!;
          expect(tester.takeException(), isNull);
          final lines = <String>[
            state.t('replace_layout_title'),
            ...replaceLayoutLines(state, plan),
            ...replaceLeftoverLines(state, plan).take(3),
            state.t('list_more', {'count': '${plan.leftovers.length - 3}'}),
            state.t('replace_os_warning', {'system': 'Windows 11'}),
            state.t('replace_windows_firmware_note'),
            state.t('replace_linked_boot', {'n': '1'}),
            state.t('replace_kept_roasd', {'list': '#7 RoASD_Root'}),
            if (taken) state.t('replace_fedora_taken'),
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
          // The fourth leftover (the last one) is counted, not listed.
          expect(
            find.text(state.t('replace_leftover_delete', {'name': 'ubuntu'})),
            findsNothing,
          );
          final scrollable = tester.state<ScrollableState>(
            find.descendant(
              of: find.byKey(const ValueKey('rehber-left')),
              matching: find.byType(Scrollable),
            ),
          );
          expect(scrollable.position.maxScrollExtent, 0);
          expectUnderRingInside(tester);
          for (final key in const ['replace-confirm-check', 'rehber-primary']) {
            final rect = tester.getRect(find.byKey(ValueKey(key)));
            expect(view.expandToInclude(rect), view, reason: key);
          }
          // The reason a tapped, unusable slice gives (the ESP) joins the
          // block under the ring at natural size.
          tester.widget<RoRing>(find.byType(RoRing)).onSegmentTap!(0);
          await tester.pumpAndSettle();
          final why = find.byKey(const ValueKey('ring-why'));
          expect(why, findsOneWidget);
          expect(
            view.expandToInclude(tester.getRect(why)),
            view,
            reason: 'ring-why',
          );
          expect(tester.getRect(why).height, greaterThanOrEqualTo(13));
          expectNaturalSize(tester, why, 'ring-why');
          expect(scrollable.position.maxScrollExtent, 0);
          expectUnderRingInside(tester);
          expect(tester.takeException(), isNull);
        }, skip: !realFontsInstalled);
      }
    }
  }
}
