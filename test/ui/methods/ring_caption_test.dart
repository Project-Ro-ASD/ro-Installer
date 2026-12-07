import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/format.dart';
import 'package:ro_installer/ui/ring/ring.dart';

import '../real_fonts.dart';
import 'harness.dart';
import 'replace_port_test.dart' show Probe;

/// The font size [text] is drawn at on screen: its style's size times the
/// scale of every ancestor (the ring is built at 420 px and scaled down).
double effectiveFontSize(WidgetTester tester, Finder text) {
  final widget = tester.widget<Text>(text);
  final style = DefaultTextStyle.of(
    tester.element(text),
  ).style.merge(widget.style);
  final matrix = tester.renderObject(text).getTransformTo(null);
  final scale = math.min(
    matrix.getColumn(0).length,
    matrix.getColumn(1).length,
  );
  return style.fontSize! * scale;
}

/// [text] lies inside the hole of the ring (inner edge of the widest stroke).
void expectInsideHole(WidgetTester tester, Finder text, String reason) {
  final ring = find.byType(RoRing);
  final centre = tester.getCenter(ring);
  final inner = tester.getSize(ring).width * (165 - 31) / 420;
  final rect = tester.getRect(text);
  for (final corner in [
    rect.topLeft,
    rect.topRight,
    rect.bottomLeft,
    rect.bottomRight,
  ]) {
    expect(
      (corner - centre).distance,
      lessThanOrEqualTo(inner + 0.5),
      reason: reason,
    );
  }
}

Finder inRing(String text) =>
    find.descendant(of: find.byType(RoRing), matching: find.text(text));

void main() {
  // The ring is built at 420 px and scaled into a slot of about 208 px at
  // 1280x720 under the shell's 120 px: its centre text must still read.
  for (final locale in const [Locale('en'), Locale('de'), Locale('ar')]) {
    testWidgets('ring centre readable on the method question '
        '(${locale.languageCode})', (tester) async {
      await loadRealFonts();
      final state = await pumpDiskStep(
        tester,
        helper: MethodClient(),
        size: const Size(1280, 720),
        locale: locale,
        chrome: 120,
      );
      await openMethods(tester);
      await pickMethod(tester, 'full');
      final caption = inRing(state.t('ring_center_erase'));
      expect(caption, findsOneWidget);
      expect(tester.getRect(caption).height, greaterThanOrEqualTo(13));
      expect(effectiveFontSize(tester, caption), greaterThanOrEqualTo(13));
      expectInsideHole(tester, caption, 'caption');
      final top = inRing(formatGb(256 * gib));
      expect(effectiveFontSize(tester, top), greaterThanOrEqualTo(26));
      expectInsideHole(tester, top, 'size');
      // A disk model as the caption (another method picked).
      await pickMethod(tester, 'manual');
      final model = inRing('Fixture');
      expect(effectiveFontSize(tester, model), greaterThanOrEqualTo(13));
      expectInsideHole(tester, model, 'model');
      expect(tester.takeException(), isNull);
    }, skip: !realFontsInstalled);

    testWidgets('ring centre readable on the replace question with a plan '
        '(${locale.languageCode})', (tester) async {
      await loadRealFonts();
      final state = await pumpDiskStep(
        tester,
        helper: Probe(),
        size: const Size(1280, 720),
        locale: locale,
        chrome: 120,
      );
      await chooseMethod(tester, 'replace');
      await tester.tap(find.byKey(const ValueKey('replace-row-2')));
      await tester.pumpAndSettle();
      expect(state.selectedReplacePlan, isNotNull);
      final caption = inRing(state.t('ring_center_erase'));
      expect(caption, findsOneWidget);
      expect(tester.getRect(caption).height, greaterThanOrEqualTo(13));
      expect(effectiveFontSize(tester, caption), greaterThanOrEqualTo(13));
      expectInsideHole(tester, caption, 'caption');
      final top = find.descendant(
        of: find.byType(RoRing),
        matching: find.byWidgetPredicate(
          (w) => w is Text && (w.style?.fontWeight == FontWeight.w800),
        ),
      );
      expect(top, findsOneWidget);
      expect(effectiveFontSize(tester, top), greaterThanOrEqualTo(26));
      expectInsideHole(tester, top, 'size');
      expect(tester.takeException(), isNull);
    }, skip: !realFontsInstalled);
  }
}
