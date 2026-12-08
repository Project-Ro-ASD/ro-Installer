import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/brand/ro_logo.dart';
import 'package:ro_installer/ui/steps/done_step.dart';
import 'package:ro_installer/ui/tokens.dart';
import 'package:ro_installer/theme/app_theme.dart';

Widget _host({bool reduced = false, VoidCallback? onRestart}) => MaterialApp(
  theme: AppTheme.darkTheme,
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
    child: child!,
  ),
  home: Scaffold(
    body: DoneView(
      title: 'Hazırsın.',
      body: 'Ro-ASD kuruldu.',
      restartLabel: 'Yeniden başlat',
      onRestart: onRestart ?? () {},
      note: 'not',
    ),
  ),
);

Iterable<RoLogo> _logos(WidgetTester t) =>
    t.widgetList<RoLogo>(find.byType(RoLogo));

Future<void> _ms(WidgetTester t, int ms) =>
    t.pump(Duration(milliseconds: ms));

void main() {
  testWidgets('the logo spins exactly one turn, tinted, and ends upright', (
    t,
  ) async {
    await t.pumpWidget(_host());
    await _ms(t, 1);
    final first = _logos(t).last;
    expect(first.ringScale, closeTo(0.55, 0.01));
    expect(first.ringOpacity, closeTo(0, 0.05));
    expect(first.ringTurns, closeTo(-1, 0.01));
    expect(first.ringTint, RoColors.accentSoft);
    expect(first.wordmarkTint, const Color(0xFFC9C9CE));
    expect(first.wordmarkOpacity, 0);
    // A blurred glow copy of the ring follows it.
    expect(_logos(t).length, 2);
    expect(_logos(t).first.showWordmark, isFalse);
    expect(_logos(t).first.ringBlur, greaterThan(0));

    await _ms(t, 300);
    final mid = _logos(t).last;
    expect(mid.ringTurns, inExclusiveRange(-1, 0));
    expect(mid.ringOpacity, 1);

    await _ms(t, 2400);
    final end = _logos(t).single;
    expect(end.ringTurns, closeTo(0, 1e-6));
    expect(end.ringScale, closeTo(1, 1e-6));
    expect(end.wordmarkOpacity, closeTo(1, 1e-6));
    expect(end.wordmarkBlur, closeTo(0, 1e-6));
  });

  testWidgets('wordmark comes in at 62 % of the spin, text after the logo', (
    t,
  ) async {
    await t.pumpWidget(_host());
    await _ms(t, 1);
    double eased(double v) => DoneView.spinCurve.transform(v);
    var seenBefore = false, seenAfter = false;
    for (var i = 0; i < 120; i++) {
      await _ms(t, 20);
      final v = (i + 1) * 20 / 2600 + 1 / 2600;
      final logo = _logos(t).last;
      if (eased(v) < DoneView.wordmarkAt - 0.01) {
        expect(logo.wordmarkOpacity, 0);
        seenBefore = true;
      } else if (eased(v) > DoneView.wordmarkAt + 0.05) {
        expect(logo.wordmarkOpacity, greaterThan(0));
        seenAfter = true;
      }
    }
    expect(seenBefore && seenAfter, isTrue);
  });

  testWidgets('the restart button grows from a dot, last', (t) async {
    var taps = 0;
    await t.pumpWidget(_host(onRestart: () => taps++));
    await _ms(t, 500);
    expect(find.byKey(const ValueKey('morph-dot')), findsOneWidget);
    expect(find.byKey(const ValueKey('install-action')), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('install-action')));
    expect(taps, 0, reason: 'a dot is not a button yet');
    await _ms(t, 2600);
    expect(find.byKey(const ValueKey('morph-dot')), findsNothing);
    expect(find.text('Yeniden başlat'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('install-action')));
    expect(taps, 1);
  });

  testWidgets('the success note stays on the screen', (t) async {
    await t.pumpWidget(_host());
    await _ms(t, 3000);
    expect(find.byKey(const ValueKey('install-note')), findsOneWidget);
  });

  testWidgets('ambient lights move; they end with the screen', (t) async {
    await t.pumpWidget(_host());
    await _ms(t, 3000);
    expect(t.hasRunningAnimations, isTrue);
    await t.pumpWidget(const SizedBox.shrink());
    expect(t.hasRunningAnimations, isFalse);
  });

  testWidgets('reduced motion: 150 ms fade, no spin, static lights', (t) async {
    await t.pumpWidget(_host(reduced: true));
    await _ms(t, 1);
    expect(_logos(t).length, 1, reason: 'no glow copy');
    for (final ms in [30, 30, 30]) {
      await _ms(t, ms);
      final logo = _logos(t).single;
      expect(logo.ringTurns, 0);
      expect(logo.ringScale, 1);
    }
    await _ms(t, 200);
    expect(_logos(t).single.ringOpacity, closeTo(1, 1e-6));
    expect(find.byKey(const ValueKey('morph-dot')), findsNothing);
    await t.pump(const Duration(seconds: 1));
    expect(t.hasRunningAnimations, isFalse);
  });
}
