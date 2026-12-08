import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/widgets.dart';

/// The Ro-ASD logo: the ring and the wordmark as two layers so the ring can
/// turn on its own (`tool/branding/split_logo.py` makes the two assets).
///
/// Everything beyond [size] and [ringTurns] is for the finish screen: the
/// layers can be tinted, scaled, faded and blurred separately, and the
/// wordmark can be left out (a glow copy is just the ring, blurred).
class RoLogo extends StatelessWidget {
  const RoLogo({
    super.key,
    required this.size,
    this.ringTurns = 0.0,
    this.ringScale = 1.0,
    this.ringOpacity = 1.0,
    this.ringBlur = 0.0,
    this.ringTint,
    this.wordmarkOpacity = 1.0,
    this.wordmarkBlur = 0.0,
    this.wordmarkTint,
    this.showWordmark = true,
  });

  final double size;

  /// Ring rotation in whole turns (1.0 = 360°).
  final double ringTurns;

  /// Ring scale about its own centre.
  final double ringScale;
  final double ringOpacity;

  /// Gaussian sigma in logical pixels; 0 = sharp.
  final double ringBlur;
  final Color? ringTint;
  final double wordmarkOpacity;
  final double wordmarkBlur;
  final Color? wordmarkTint;
  final bool showWordmark;

  static const String ringAsset = 'assets/branding/roasd-ring.png';
  static const String wordmarkAsset = 'assets/branding/roasd-wordmark.png';

  /// The ring's centre inside the 1645 px source image.
  static const Offset ringCentre = Offset(780.55 / 1645, 785.2 / 1645);

  static Widget _layer(
    String asset, {
    Color? tint,
    double opacity = 1.0,
    double blur = 0.0,
  }) {
    Widget image = Image.asset(asset, filterQuality: FilterQuality.medium);
    if (tint != null) {
      image = ColorFiltered(
        colorFilter: ColorFilter.mode(tint, BlendMode.srcATop),
        child: image,
      );
    }
    if (blur > 0) {
      image = ImageFiltered(
        imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: image,
      );
    }
    if (opacity < 1.0) image = Opacity(opacity: opacity, child: image);
    return image;
  }

  @override
  Widget build(BuildContext context) {
    final centre = Offset(
      (ringCentre.dx - 0.5) * size,
      (ringCentre.dy - 0.5) * size,
    );
    return Semantics(
      label: 'Ro-ASD',
      image: true,
      child: ExcludeSemantics(
        child: SizedBox.square(
          dimension: size,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Transform(
                origin: centre,
                alignment: Alignment.center,
                transform: Matrix4.identity()
                  ..rotateZ(ringTurns * 2 * math.pi)
                  ..scaleByDouble(ringScale, ringScale, 1, 1),
                child: _layer(
                  ringAsset,
                  tint: ringTint,
                  opacity: ringOpacity,
                  blur: ringBlur,
                ),
              ),
              if (showWordmark)
                _layer(
                  wordmarkAsset,
                  tint: wordmarkTint,
                  opacity: wordmarkOpacity,
                  blur: wordmarkBlur,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
