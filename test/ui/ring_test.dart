import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/tokens.dart';

const _size = Size(420, 420);

void main() {
  group('ringFractionAt', () {
    test('maps clockwise from 12 o\'clock', () {
      expect(ringFractionAt(const Offset(210, 45), _size), closeTo(0, 1e-9));
      expect(ringFractionAt(const Offset(375, 210), _size), closeTo(.25, 1e-9));
      expect(ringFractionAt(const Offset(210, 375), _size), closeTo(.5, 1e-9));
      expect(ringFractionAt(const Offset(45, 210), _size), closeTo(.75, 1e-9));
    });

    test('ignores the centre and points outside the band', () {
      expect(ringFractionAt(const Offset(210, 210), _size), isNull);
      expect(ringFractionAt(const Offset(210, 150), _size), isNull);
      expect(ringFractionAt(const Offset(0, 0), _size), isNull);
    });
  });

  Widget host(RoRing ring) => MaterialApp(
    home: Scaffold(body: Center(child: ring)),
  );

  testWidgets('dragging along the band reports the released fraction', (
    tester,
  ) async {
    final seen = <double>[];
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [RingSegment(1, RoColors.accent)],
          dial: RingDial(
            fraction: 0,
            onFraction: seen.add,
            semanticLabel: 'Dil',
            semanticValue: 'Türkçe',
          ),
        ),
      ),
    );
    final box = tester.getRect(find.byType(RoRing));
    final top = box.topLeft + const Offset(210, 45);
    final bottom = box.topLeft + const Offset(210, 375);
    final gesture = await tester.startGesture(top);
    await gesture.moveTo(box.topLeft + const Offset(375, 210));
    await gesture.moveTo(bottom);
    await gesture.up();
    await tester.pump();
    expect(seen, isNotEmpty);
    expect(seen.last, closeTo(.5, .02));
  });

  testWidgets('a press in the centre changes nothing', (tester) async {
    final seen = <double>[];
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [RingSegment(1, RoColors.accent)],
          dial: RingDial(
            fraction: .3,
            onFraction: seen.add,
            semanticLabel: 'Alan',
            semanticValue: '45 GB',
          ),
        ),
      ),
    );
    await tester.tapAt(tester.getCenter(find.byType(RoRing)));
    await tester.pump();
    expect(seen, isEmpty);
  });

  testWidgets('keyboard steps and clamps', (tester) async {
    final seen = <double>[];
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [RingSegment(1, RoColors.accent)],
          dial: RingDial(
            fraction: .95,
            onFraction: seen.add,
            semanticLabel: 'Alan',
            semanticValue: '58 GB',
            step: .01,
            bigStep: .1,
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    expect(seen[0], closeTo(.96, 1e-9));
    expect(seen[1], 1.0, reason: 'clamped');
    expect(seen[2], closeTo(.85, 1e-9));
  });

  testWidgets('announces itself as a slider', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [RingSegment(1, RoColors.accent)],
          dial: RingDial(
            fraction: .5,
            onFraction: (_) {},
            semanticLabel: 'Dil',
            semanticValue: 'Italiano',
          ),
        ),
      ),
    );
    expect(
      tester.getSemantics(find.byKey(const ValueKey('ro-ring-dial'))),
      matchesSemantics(
        label: 'Dil',
        value: 'Italiano',
        isSlider: true,
        isFocusable: true,
        hasIncreaseAction: true,
        hasDecreaseAction: true,
        hasFocusAction: true,
      ),
    );
    handle.dispose();
  });

  testWidgets('paints segments, hatching and a centre at 2x', (tester) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      host(
        const RoRing(
          segments: [
            RingSegment(.5, RoColors.efi),
            RingSegment(34.5, RoColors.windows),
            RingSegment(45, RoColors.accent, emphasized: true),
            RingSegment(47, RoColors.danger, hatched: true),
          ],
          center: Text('45'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('45'), findsOneWidget);
  });

  testWidgets('crossing 12 o\'clock pins to the end instead of jumping', (
    tester,
  ) async {
    final seen = <double>[];
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [RingSegment(1, RoColors.accent)],
          dial: RingDial(
            fraction: .9,
            onFraction: seen.add,
            semanticLabel: 'Alan',
            semanticValue: '58 GB',
          ),
        ),
      ),
    );
    final box = tester.getRect(find.byType(RoRing));
    Offset at(double f) =>
        box.center +
        Offset(
          165 * math.sin(f * 2 * math.pi),
          -165 * math.cos(f * 2 * math.pi),
        );
    final gesture = await tester.startGesture(at(.9));
    await gesture.moveTo(at(.95));
    await gesture.moveTo(at(.99));
    await gesture.moveTo(at(.02));
    await gesture.moveTo(at(.05));
    await gesture.up();
    expect(seen.last, 1.0, reason: 'stays at the end after crossing the top');
    expect(seen.where((f) => f < .5), isEmpty);
  });

  testWidgets('the wheel changes the ring, not the page behind it', (
    tester,
  ) async {
    final seen = <double>[];
    final scroll = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            controller: scroll,
            children: [
              RoRing(
                segments: const [RingSegment(1, RoColors.accent)],
                dial: RingDial(
                  fraction: .5,
                  onFraction: seen.add,
                  semanticLabel: 'Alan',
                  semanticValue: '45 GB',
                ),
              ),
              const SizedBox(height: 2000),
            ],
          ),
        ),
      ),
    );
    final centre = tester.getCenter(find.byType(RoRing));
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(centre));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 40)));
    await tester.pump();
    expect(seen, [closeTo(.49, 1e-9)]);
    expect(scroll.offset, 0);
    await tester.sendEventToBinding(pointer.scroll(const Offset(40, 0)));
    await tester.pump();
    expect(seen, hasLength(1), reason: 'horizontal wheel is ignored');
  });

  testWidgets('unchanged segments do not restart the animation', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        RoRing(
          segments: [
            RingSegment(1, RoColors.accent),
            RingSegment(2, RoColors.free),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      host(
        RoRing(
          segments: [
            RingSegment(1, RoColors.accent),
            RingSegment(2, RoColors.free),
          ],
        ),
      ),
    );
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpWidget(
      host(
        RoRing(
          segments: [
            RingSegment(1.5, RoColors.accent),
            RingSegment(2, RoColors.free),
          ],
        ),
      ),
    );
    expect(tester.binding.hasScheduledFrame, isTrue);
  });

  // V3: on Impeller (OpenGLES) a stroked drawCircle / drawArc / drawDRRect is
  // rendered with right-triangle wedges in the four corners of the ring's
  // bounding box (surface-coloured for the track). The flutter_test engine
  // (Skia) cannot show that, so pin the cause: the ring is drawn with paths.
  testWidgets('ring paints no circle or arc primitives', (tester) async {
    await tester.pumpWidget(
      host(
        RoRing(
          segments: const [
            RingSegment(1, RoColors.accent),
            RingSegment(3, RoColors.surface),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final box = tester.renderObject(
      find.descendant(
        of: find.byType(RoRing),
        matching: find.byType(CustomPaint),
      ),
    );
    expect(
      box,
      paints
        ..path()
        ..path()
        ..path(),
    );
    expect(box, isNot(paints..circle()));
    expect(box, isNot(paints..arc()));
    expect(box, isNot(paints..drrect()));
  });

  testWidgets('ring box corners stay background-coloured', (tester) async {
    const bg = Color(0xFF0F0E14);
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: RepaintBoundary(
          key: key,
          child: ColoredBox(
            color: bg,
            child: Center(
              child: RoRing(
                segments: const [
                  RingSegment(1, RoColors.accent),
                  RingSegment(11, RoColors.surface),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final box = tester.getRect(find.byType(RoRing));
    await tester.runAsync(() async {
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage();
      final data = (await image.toByteData())!;
      int pixel(double x, double y) {
        final o = (y.floor() * image.width + x.floor()) * 4;
        return (data.getUint8(o) << 16) |
            (data.getUint8(o + 1) << 8) |
            data.getUint8(o + 2);
      }

      final want = bg.toARGB32() & 0xFFFFFF;
      for (final p in [
        box.topLeft + const Offset(4, 4),
        box.topRight + const Offset(-5, 4),
        box.bottomLeft + const Offset(4, -5),
        box.bottomRight + const Offset(-5, -5),
        box.topLeft + const Offset(16, 16),
      ]) {
        expect(pixel(p.dx, p.dy), want, reason: 'corner $p');
      }
    });
  });

  testWidgets('tapping a slice reports its index; the centre does nothing', (
    tester,
  ) async {
    final taps = <int>[];
    Widget build({RingDial? dial}) => host(
      RoRing(
        segments: const [
          RingSegment(1, RoColors.accent),
          RingSegment(1, RoColors.data),
          RingSegment(1, RoColors.efi),
          RingSegment(1, RoColors.free),
        ],
        dial: dial,
        onSegmentTap: taps.add,
      ),
    );
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    final box = tester.getRect(find.byType(RoRing));
    await tester.tapAt(box.topLeft + const Offset(375, 210));
    expect(taps, [1]);
    await tester.tapAt(box.topLeft + const Offset(210, 210));
    expect(taps, [1]);
    await tester.pumpWidget(
      build(
        dial: RingDial(
          fraction: 0,
          onFraction: (_) {},
          semanticLabel: 'x',
          semanticValue: 'y',
        ),
      ),
    );
    await tester.tapAt(box.topLeft + const Offset(375, 210));
    expect(taps, [1]);
  });
}
