import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';

void main() {
  Widget host(RoRing ring) => MaterialApp(
    home: Scaffold(body: Center(child: ring)),
  );

  testWidgets('I3: a drag reports its start and end around the fractions', (
    tester,
  ) async {
    final events = <String>[];
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [RingSegment(1, RoColors.accent)],
          dial: RingDial(
            fraction: 0,
            onFraction: (f) => events.add('f'),
            onDragStart: () => events.add('start'),
            onDragEnd: () => events.add('end'),
            semanticLabel: 'Dil',
            semanticValue: 'Türkçe',
          ),
        ),
      ),
    );
    final box = tester.getRect(find.byType(RoRing));
    final gesture = await tester.startGesture(
      box.topLeft + const Offset(210, 45),
    );
    await gesture.moveTo(box.topLeft + const Offset(375, 210));
    await gesture.moveTo(box.topLeft + const Offset(210, 375));
    expect(events.first, 'start');
    expect(events, isNot(contains('end')));
    await gesture.up();
    await tester.pump();
    expect(events.last, 'end');
    expect(events.where((e) => e == 'start'), hasLength(1));
    // A tap is not a drag.
    events.clear();
    await tester.tapAt(box.topLeft + const Offset(45, 210));
    await tester.pump();
    expect(events, ['f']);
  });

  // M5: like the track and slices, the knob and its focus ring are paths
  // (Impeller's GLES circle fast path draws wedges in the box corners).
  testWidgets('a focused dial paints no circle or arc primitives', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [
            RingSegment(1, RoColors.accent),
            RingSegment(3, RoColors.surface),
          ],
          dial: RingDial(
            fraction: .25,
            onFraction: (_) {},
            semanticLabel: 'Dil',
            semanticValue: 'Türkçe',
          ),
        ),
      ),
    );
    tester
        .widget<Focus>(
          find
              .descendant(
                of: find.byKey(const ValueKey('ro-ring-dial')),
                matching: find.byType(Focus),
              )
              .first,
        )
        .focusNode!
        .requestFocus();
    await tester.pumpAndSettle();
    final box = tester.renderObject(
      find.descendant(
        of: find.byType(RoRing),
        matching: find.byType(CustomPaint),
      ),
    );
    expect(box, isNot(paints..circle()));
    expect(box, isNot(paints..arc()));
    expect(box, isNot(paints..drrect()));
    // Track, two slices, focus ring, shadow, knob, knob border.
    expect(
      box,
      paints
        ..path()
        ..path()
        ..path()
        ..path()
        ..path()
        ..path()
        ..path(),
    );
  });
}
