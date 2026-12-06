import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/rehber/rehber_option.dart';
import 'package:ro_installer/ui/tokens.dart';

double contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + .05) / (math.min(la, lb) + .05);
}

void main() {
  Widget host(List<Widget> children) => MaterialApp(
    home: Scaffold(
      backgroundColor: RoColors.base,
      body: Padding(
        padding: const EdgeInsets.all(40),
        child: Column(children: children),
      ),
    ),
  );

  double opacityOf(WidgetTester tester, Finder f) => find
      .ancestor(of: f, matching: find.byType(Opacity))
      .evaluate()
      .map((e) => (e.widget as Opacity).opacity)
      .fold(1.0, (a, b) => a * b);

  group('T3: keyboard focus ring on options', () {
    const ring = ValueKey('rehber-option-focus');

    testWidgets('a focused option, selected or not, shows an outline '
        'outside the tile', (tester) async {
      await tester.pumpWidget(
        host([
          RehberOption(title: 'Bir', selected: true, onTap: () {}),
          const SizedBox(height: 12),
          RehberOption(title: 'İki', selected: false, onTap: () {}),
        ]),
      );
      expect(find.byKey(ring), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(find.byKey(ring), findsOneWidget);
      final tile = tester.getRect(
        find
            .ancestor(
              of: find.text('Bir'),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      final outline = tester.getRect(find.byKey(ring));
      expect(outline.contains(tile.topLeft), isTrue);
      expect(outline.width, greaterThan(tile.width));
      expect(outline.height, greaterThan(tile.height));
      final box = tester.widget<DecoratedBox>(find.byKey(ring));
      final border = (box.decoration as BoxDecoration).border! as Border;
      expect(border.top.color, RoColors.accent2);
      expect(border.top.width, 2);
      // The selected tile's accent border alone was not enough: the ring
      // follows focus to the next tile.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(find.byKey(ring), findsOneWidget);
      expect(
        find.descendant(
          of: find.ancestor(
            of: find.text('İki'),
            matching: find.byType(RehberOption),
          ),
          matching: find.byKey(ring),
        ),
        findsOneWidget,
      );
    });
  });

  group('M4: disabled reasons stay readable', () {
    testWidgets('a disabled option dims its title but not its reason', (
      tester,
    ) async {
      await tester.pumpWidget(
        host([
          const RehberOption(
            title: 'USB',
            subtitle: 'Kurulumun çalıştığı disk',
            footer: Text('Uyarı', style: TextStyle(color: RoColors.warn)),
            leading: Icon(Icons.usb_rounded),
            selected: false,
          ),
        ]),
      );
      expect(opacityOf(tester, find.text('USB')), lessThan(.5));
      expect(opacityOf(tester, find.byIcon(Icons.usb_rounded)), lessThan(.5));
      expect(opacityOf(tester, find.text('Kurulumun çalıştığı disk')), 1);
      expect(opacityOf(tester, find.text('Uyarı')), 1);
      final subtitle = tester.widget<Text>(
        find.text('Kurulumun çalıştığı disk'),
      );
      expect(
        contrast(subtitle.style!.color!, RoColors.surface),
        greaterThanOrEqualTo(4.5),
      );
    });

    testWidgets('a forced switch keeps its note readable', (tester) async {
      await tester.pumpWidget(
        host([
          const RehberSwitchRow(
            label: 'Hareketleri azalt',
            note: 'Sistem ayarı açık',
            value: true,
          ),
        ]),
      );
      expect(opacityOf(tester, find.text('Hareketleri azalt')), lessThan(.5));
      expect(opacityOf(tester, find.text('Sistem ayarı açık')), 1);
      final note = tester.widget<Text>(find.text('Sistem ayarı açık'));
      expect(
        contrast(note.style!.color!, RoColors.base),
        greaterThanOrEqualTo(4.5),
      );
    });
  });
}
