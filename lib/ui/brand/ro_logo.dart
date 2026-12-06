import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// The Ro-ASD logo: the ring and the wordmark as two layers so the ring can
/// turn on its own (`tool/branding/split_logo.py` makes the two assets).
class RoLogo extends StatelessWidget {
  const RoLogo({super.key, required this.size, this.ringTurns = 0.0});

  final double size;

  /// Ring rotation in whole turns (1.0 = 360°).
  final double ringTurns;

  static const String ringAsset = 'assets/branding/roasd-ring.png';
  static const String wordmarkAsset = 'assets/branding/roasd-wordmark.png';

  /// The ring's centre inside the 1645 px source image.
  static const Offset ringCentre = Offset(780.55 / 1645, 785.2 / 1645);

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Ro-ASD',
      image: true,
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Transform.rotate(
              angle: ringTurns * 2 * math.pi,
              origin: Offset(
                (ringCentre.dx - 0.5) * size,
                (ringCentre.dy - 0.5) * size,
              ),
              child: Image.asset(
                ringAsset,
                filterQuality: FilterQuality.medium,
              ),
            ),
            Image.asset(wordmarkAsset, filterQuality: FilterQuality.medium),
          ],
        ),
      ),
    );
  }
}
