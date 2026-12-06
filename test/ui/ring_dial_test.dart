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
}
