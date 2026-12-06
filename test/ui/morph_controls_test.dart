import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'package:ro_installer/ui/controls/morph_checkbox.dart';
import 'package:ro_installer/ui/motion_policy.dart';

Widget host(Widget child, {MotionPolicy? policy}) => MotionScope(
  policy: policy ?? MotionPolicy(environment: const {}),
  child: MaterialApp(
    home: Scaffold(body: Center(child: child)),
  ),
);

void main() {
  testWidgets('a busy button ignores taps and shows the spinner', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      host(RoMorphButton(label: 'Başla', busy: true, onPressed: () => taps++)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('morph-spinner')), findsOneWidget);
    await tester.tap(find.byType(RoMorphButton), warnIfMissed: false);
    expect(taps, 0);
    final size = tester.getSize(find.byType(RoMorphButton));
    expect(size.width, 50);
    expect(size.height, 50);
  });

  testWidgets('an idle button reports taps and shows its label', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      host(RoMorphButton(label: 'Başla', onPressed: () => taps++)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Başla'), findsOneWidget);
    expect(find.byKey(const ValueKey('morph-spinner')), findsNothing);
    await tester.tap(find.byType(RoMorphButton));
    expect(taps, 1);
  });

  testWidgets('a disabled button does nothing', (tester) async {
    await tester.pumpWidget(
      host(const RoMorphButton(label: 'Sil ve kur', onPressed: null)),
    );
    await tester.tap(find.byType(RoMorphButton), warnIfMissed: false);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('the checkbox toggles from its label and from Space', (
    tester,
  ) async {
    var value = false;
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => RoMorphCheckbox(
            value: value,
            onChanged: (v) => setState(() => value = v),
            label: 'Önemli dosyalarımın yedeği var',
          ),
        ),
      ),
    );
    await tester.tap(find.text('Önemli dosyalarımın yedeği var'));
    await tester.pumpAndSettle();
    expect(value, isTrue);
    // Keyboard users reach it with Tab, then toggle with Space.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(value, isFalse);
  });

  testWidgets('the checkbox reports its state to screen readers', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      host(RoMorphCheckbox(value: true, onChanged: (_) {}, label: 'Yedek')),
    );
    expect(
      tester.getSemantics(find.byType(RoMorphCheckbox)),
      matchesSemantics(
        label: 'Yedek',
        hasCheckedState: true,
        isChecked: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasTapAction: true,
        hasFocusAction: true,
      ),
    );
    handle.dispose();
  });

  testWidgets('reduced motion settles within the reduced duration', (
    tester,
  ) async {
    final policy = MotionPolicy(environment: const {})..userReduced = true;
    var value = false;
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RoMorphCheckbox(
                value: value,
                onChanged: (v) => setState(() => value = v),
                label: 'Yedek',
              ),
              RoMorphButton(label: 'Kur', busy: value, onPressed: () {}),
            ],
          ),
        ),
        policy: policy,
      ),
    );
    await tester.tap(find.text('Yedek'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('screen readers can press the morph button', (tester) async {
    final handle = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(
      host(RoMorphButton(label: 'Başla', onPressed: () => taps++)),
    );
    await tester.pumpAndSettle();
    final node = tester.getSemantics(find.byType(RoMorphButton));
    expect(
      node,
      matchesSemantics(
        label: 'Başla',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasTapAction: true,
        hasFocusAction: true,
      ),
    );
    tester.semantics.tap(find.semantics.byLabel('Başla'));
    expect(taps, 1);
    handle.dispose();
  });

  testWidgets('disabled checkbox ignores taps and reports disabled', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    var calls = 0;
    await tester.pumpWidget(
      host(
        RoMorphCheckbox(
          value: false,
          enabled: false,
          onChanged: (_) => calls++,
          label: 'Kabul ediyorum',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kabul ediyorum'));
    await tester.pump();
    expect(calls, 0);
    expect(
      tester.getSemantics(find.byType(RoMorphCheckbox)),
      matchesSemantics(
        label: 'Kabul ediyorum',
        hasEnabledState: true,
        isEnabled: false,
        hasCheckedState: true,
        isChecked: false,
      ),
    );
    handle.dispose();
  });

  testWidgets('focused checkbox shows a focus ring', (tester) async {
    await tester.pumpWidget(
      host(RoMorphCheckbox(value: false, onChanged: (_) {}, label: 'Kabul')),
    );
    const ring = ValueKey('morph-checkbox-focus');
    expect(find.byKey(ring), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(find.byKey(ring), findsOneWidget);
    expect(tester.getSize(find.byKey(ring)), const Size(26, 26));
    final box = find.descendant(
      of: find.byType(RoMorphCheckbox),
      matching: find.byWidgetPredicate(
        (w) => w is AnimatedContainer && w.constraints?.maxWidth == 20,
      ),
    );
    expect(tester.getCenter(find.byKey(ring)), tester.getCenter(box));
  });

  testWidgets('long label does not overflow', (tester) async {
    await tester.pumpWidget(
      host(
        SizedBox(
          width: 160,
          child: RoMorphButton(label: 'x' * 80, onPressed: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
