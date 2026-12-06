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
  return Directionality(
    textDirection: dir,
    child: MaterialApp(
      theme: AppTheme.darkTheme,
      home: Scaffold(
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
      final r = t.getRect(find.byKey(const ValueKey('rehber-primary')));
      expect(const Offset(0, 0) & const Size(1280, 720), isNotNull);
      expect(
        (Offset.zero & const Size(1280, 720)).contains(r.topLeft) &&
            (Offset.zero & const Size(1280, 720)).contains(
              r.bottomRight - const Offset(1, 1),
            ),
        isTrue,
        reason: '$r',
      );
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
    final r = t.getRect(find.byKey(const ValueKey('rehber-primary')));
    expect(r.bottom, lessThanOrEqualTo(600));
    expect(r.right, lessThanOrEqualTo(800));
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
    await t.pumpWidget(host(onPrimary: () {}));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    expect(t.binding.hasScheduledFrame, isFalse);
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
