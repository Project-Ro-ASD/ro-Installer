import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/rehber/rehber_option.dart';
import 'package:ro_installer/ui/rehber/rehber_scaffold.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';

Widget host({
  TextDirection dir = TextDirection.ltr,
  int options = 3,
  VoidCallback? onPrimary,
  VoidCallback? onBack,
  VoidCallback? onAnswer,
  bool withBack = true,
  Widget? bodyOverride,
}) {
  return MaterialApp(
    theme: AppTheme.darkTheme,
    home: Directionality(
      textDirection: dir,
      child: Scaffold(
        body: RehberScaffold(
          answers: [RehberAnswer('Dil', 'Türkçe', onTap: onAnswer)],
          title: 'Hangi diski kullanalım?',
          subtitle: 'Alt başlık',
          body:
              bodyOverride ??
              RehberStagger(
                children: [
                  for (var i = 0; i < options; i++)
                    RehberOption(
                      title: 'Seçenek $i',
                      subtitle: 'açıklama',
                      selected: i == 0,
                      onTap: () {},
                    ),
                ],
              ),
          ring: RoRing(segments: const [RingSegment(1, RoColors.accent)]),
          underRing: const Text('altında'),
          backLabel: 'Önceki soru',
          onBack: withBack ? (onBack ?? () {}) : null,
          primaryLabel: 'Devam',
          onPrimary: onPrimary,
        ),
      ),
    ),
  );
}

void setView(WidgetTester t, double w, double h) {
  t.view.physicalSize = Size(w, h);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
}

void main() {
  for (final dir in [TextDirection.ltr, TextDirection.rtl]) {
    testWidgets('primary is visible at 1280x720 in $dir', (t) async {
      setView(t, 1280, 720);
      await t.pumpWidget(host(dir: dir, onPrimary: () {}));
      await t.pump(const Duration(milliseconds: 700));
      final view = Offset.zero & const Size(1280, 720);
      final primary = t.getRect(find.byKey(const ValueKey('rehber-primary')));
      final back = t.getRect(find.byKey(const ValueKey('rehber-back')));
      expect(view.expandToInclude(primary), view, reason: '$primary');
      expect(view.expandToInclude(back), view, reason: '$back');
      if (dir == TextDirection.ltr) {
        expect(back.center.dx, lessThan(primary.center.dx));
      } else {
        expect(back.center.dx, greaterThan(primary.center.dx));
      }
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('small window scrolls only the left region', (t) async {
    setView(t, 800, 600);
    await t.pumpWidget(host(options: 12, onPrimary: () {}));
    await t.pump(const Duration(milliseconds: 700));
    expect(t.takeException(), isNull);
    expect(find.byType(Scrollable), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('rehber-left')),
        matching: find.byType(Scrollable),
      ),
      findsOneWidget,
    );
    final primaryKey = find.byKey(const ValueKey('rehber-primary'));
    final before = t.getRect(primaryKey);
    final backBefore = t.getRect(find.byKey(const ValueKey('rehber-back')));
    expect(before.bottom, lessThanOrEqualTo(600));
    expect(before.right, lessThanOrEqualTo(800));
    final last = find.text('Seçenek 11');
    expect(t.getRect(last).top, greaterThan(600 - 72));
    await t.drag(
      find.byKey(const ValueKey('rehber-left')),
      const Offset(0, -3000),
    );
    await t.pump(const Duration(milliseconds: 700));
    expect(t.getRect(last).bottom, lessThanOrEqualTo(600 - 72));
    expect(t.getRect(primaryKey), before);
    expect(t.getRect(find.byKey(const ValueKey('rehber-back'))), backBefore);
  });

  testWidgets('Enter triggers primary, Escape triggers back', (t) async {
    setView(t, 1280, 720);
    var primary = 0, back = 0;
    await t.pumpWidget(host(onPrimary: () => primary++, onBack: () => back++));
    await t.pump(const Duration(milliseconds: 700));
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(primary, 1);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(back, 1);

    await t.pumpWidget(host(onPrimary: null, onBack: () => back++));
    await t.pump(const Duration(milliseconds: 700));
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(primary, 1);
  });

  testWidgets('back is hidden on the first question', (t) async {
    setView(t, 1280, 720);
    await t.pumpWidget(host(withBack: false, onPrimary: () {}));
    await t.pump(const Duration(milliseconds: 700));
    expect(
      find.byKey(const ValueKey('rehber-back')).hitTestable(),
      findsNothing,
    );
  });

  testWidgets('answered row jumps back', (t) async {
    setView(t, 1280, 720);
    var n = 0;
    await t.pumpWidget(host(onPrimary: () {}, onAnswer: () => n++));
    await t.pump(const Duration(milliseconds: 700));
    await t.tap(find.byKey(const ValueKey('rehber-answer-0')));
    expect(n, 1);
  });

  testWidgets('disabled option does not react', (t) async {
    setView(t, 1280, 720);
    var n = 0;
    await t.pumpWidget(
      host(
        onPrimary: () {},
        bodyOverride: RehberStagger(
          children: [
            RehberOption(title: 'Kapalı', selected: false, onTap: null),
            RehberOption(title: 'Açık', selected: false, onTap: () => n++),
          ],
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 700));
    final handle = t.ensureSemantics();
    await t.tap(find.text('Kapalı'), warnIfMissed: false);
    expect(n, 0);
    expect(
      t.getSemantics(find.bySemanticsLabel(RegExp('Kapalı'))),
      isSemantics(isEnabled: false, hasEnabledState: true),
    );
    await t.tap(find.text('Açık'));
    expect(n, 1);
    handle.dispose();
  });

  testWidgets('entrance finishes within 600 ms', (t) async {
    setView(t, 1280, 720);
    final body = Column(
      children: [
        RehberStagger(
          columns: 2,
          children: [
            for (var i = 0; i < 12; i++)
              RehberOption(title: 'Seçenek $i', selected: false, onTap: () {}),
          ],
        ),
        RehberStagger(
          children: [
            RehberSwitchRow(label: 'Yedek', value: false, onChanged: (_) {}),
          ],
        ),
      ],
    );
    await t.pumpWidget(host(onPrimary: () {}, bodyOverride: body));
    final last = find.text('Seçenek 11');
    final sw = find.text('Yedek');
    double opacityOf(Finder f) => find
        .ancestor(of: f, matching: find.byType(Opacity))
        .evaluate()
        .map((e) => (e.widget as Opacity).opacity)
        .reduce((a, b) => a * b);
    expect(opacityOf(last), lessThan(1));
    final lastEarly = t.getRect(last);
    await t.pump(const Duration(milliseconds: 600));
    expect(opacityOf(last), 1);
    expect(opacityOf(sw), 1);
    final lastAt600 = t.getRect(last);
    final swAt600 = t.getRect(sw);
    await t.pump(const Duration(milliseconds: 2000));
    expect(t.getRect(last), lastAt600);
    expect(t.getRect(sw), swAt600);
    expect(lastEarly.top, greaterThan(lastAt600.top));
  });

  testWidgets('Enter on a focused tile fires primary, Space selects it', (
    t,
  ) async {
    setView(t, 1280, 720);
    var primary = 0, taps = 0;
    await t.pumpWidget(
      host(
        onPrimary: () => primary++,
        bodyOverride: RehberStagger(
          children: [
            RehberOption(title: 'Bir', selected: false, onTap: () => taps++),
          ],
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 700));
    Focus.of(t.element(find.text('Bir'))).requestFocus();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(primary, 1);
    expect(taps, 0);
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    expect(taps, 1);
    expect(primary, 1);
  });

  testWidgets('Enter on the focused back button goes back, not forward', (
    t,
  ) async {
    setView(t, 1280, 720);
    var primary = 0, back = 0;
    await t.pumpWidget(host(onPrimary: () => primary++, onBack: () => back++));
    await t.pump(const Duration(milliseconds: 700));
    Focus.of(
      t.element(
        find.descendant(
          of: find.byKey(const ValueKey('rehber-back')),
          matching: find.byType(Icon),
        ),
      ),
    ).requestFocus();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(back, 1);
    expect(primary, 0);
  });

  testWidgets('a tile focused during the entrance keeps focus afterwards', (
    t,
  ) async {
    setView(t, 1280, 720);
    await t.pumpWidget(host(onPrimary: () {}));
    await t.pump(const Duration(milliseconds: 50));
    final node = Focus.of(t.element(find.text('Seçenek 1')))..requestFocus();
    await t.pump(const Duration(milliseconds: 100));
    expect(node.hasPrimaryFocus, isTrue);
    await t.pump(const Duration(milliseconds: 800));
    expect(node.hasPrimaryFocus, isTrue);
    expect(
      identical(Focus.of(t.element(find.text('Seçenek 1'))), node),
      isTrue,
    );
  });

  testWidgets('switch row toggles and reports state', (t) async {
    setView(t, 1280, 720);
    bool? got;
    final handle = t.ensureSemantics();
    await t.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: RehberSwitchRow(
            label: 'Yedek aldım',
            note: 'not',
            value: false,
            onChanged: (v) => got = v,
          ),
        ),
      ),
    );
    await t.tap(find.text('Yedek aldım'));
    expect(got, isTrue);
    expect(
      t.getSemantics(find.bySemanticsLabel(RegExp('Yedek'))),
      isSemantics(hasToggledState: true, isToggled: false),
    );
    await t.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: RehberSwitchRow(
            label: 'Yedek aldım',
            value: true,
            onChanged: (_) {},
          ),
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 400));
    expect(
      t.getSemantics(find.bySemanticsLabel(RegExp('Yedek'))),
      isSemantics(hasToggledState: true, isToggled: true),
    );
    handle.dispose();
  });
}
