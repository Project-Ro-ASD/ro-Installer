import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/motion_policy.dart';
import 'package:ro_installer/ui/tokens.dart';

FrameTiming _frame(int rasterMicros) => FrameTiming(
  vsyncStart: 0,
  buildStart: 0,
  buildFinish: 1000,
  rasterStart: 1000,
  rasterFinish: 1000 + rasterMicros,
  rasterFinishWallTime: 1000 + rasterMicros,
);

void main() {
  test('env flag forces reduced', () {
    final policy = MotionPolicy(
      environment: const {'RO_INSTALLER_REDUCED_MOTION': '1'},
    );
    expect(policy.reduced, isTrue);
  });

  test('defaults to full motion', () {
    expect(MotionPolicy(environment: const {}).reduced, isFalse);
  });

  test('user toggle notifies', () {
    final policy = MotionPolicy(environment: const {});
    var calls = 0;
    policy.addListener(() => calls++);
    policy.userReduced = true;
    expect(calls, 1);
    expect(policy.reduced, isTrue);
  });

  test('low power after slow frames, decided once', () {
    // 10 warm-up frames are ignored, then 30 are sampled.
    final slow = MotionPolicy(environment: const {});
    slow.observeFrameTimings(List.generate(40, (_) => _frame(20000)));
    expect(slow.lowPower, isTrue);
    expect(slow.reduced, isTrue);
    slow.observeFrameTimings(List.generate(40, (_) => _frame(1000)));
    expect(slow.lowPower, isTrue);

    final fast = MotionPolicy(environment: const {});
    fast.observeFrameTimings(List.generate(39, (_) => _frame(4000)));
    expect(fast.lowPower, isFalse);
    fast.observeFrameTimings([_frame(4000)]);
    expect(fast.lowPower, isFalse);
    fast.observeFrameTimings(List.generate(40, (_) => _frame(40000)));
    expect(fast.lowPower, isFalse, reason: 'decision is final');
  });

  test('scale returns reduced duration only when reduced', () {
    final policy = MotionPolicy(environment: const {});
    expect(policy.scale(RoMotion.step), RoMotion.step);
    policy.userReduced = true;
    expect(policy.scale(RoMotion.step), RoMotion.reduced);
  });

  testWidgets('reducedOf honours MediaQuery.disableAnimations', (tester) async {
    final policy = MotionPolicy(environment: const {});
    bool? seen;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MotionScope(
          policy: policy,
          child: Builder(
            builder: (context) {
              seen = MotionScope.reducedOf(context);
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    expect(seen, isTrue);
  });

  test('a few slow start-up frames do not mark a fast machine low power', () {
    final policy = MotionPolicy(environment: const {});
    policy.observeFrameTimings([
      ...List.generate(6, (_) => _frame(150000)),
      ...List.generate(40, (_) => _frame(3000)),
    ]);
    expect(policy.lowPower, isFalse);
  });

  test('systemReduced ignores the user toggle', () {
    final env = MotionPolicy(
      environment: const {'RO_INSTALLER_REDUCED_MOTION': '1'},
    );
    expect(env.systemReduced, isTrue);
    final plain = MotionPolicy(environment: const {})..userReduced = true;
    expect(plain.reduced, isTrue);
    expect(plain.systemReduced, isFalse);
  });
}
