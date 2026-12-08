import 'package:flutter/animation.dart';

/// Colours of the "Halka + Rehber" installer UI.
abstract final class RoColors {
  static const Color base = Color(0xFF0F0F14);
  static const Color surface = Color(0xFF17161F);
  static const Color raised = Color(0xFF221E33);
  static const Color border = Color(0xFF1D1D26);
  static const Color text = Color(0xFFE9E8F0);
  static const Color muted = Color(0xFFA9A7BB);
  static const Color faint = Color(0xFF55536A);

  /// Text and marks of a control that is off: at least 3:1 against every
  /// surface (the screens that show a locked option explain why it is locked).
  static const Color disabled = Color(0xFF7A7890);
  static const Color accent = Color(0xFF9B7BFF);
  static const Color accentSoft = Color(0xFFB39CFF);
  static const Color accent2 = Color(0xFF2FD6F0);
  static const Color ok = Color(0xFF56D6A3);
  static const Color warn = Color(0xFFFFC58F);
  static const Color danger = Color(0xFFFF7A6B);
  static const Color windows = Color(0xFF3D79D6);
  static const Color efi = Color(0xFF3A3947);
  static const Color data = Color(0xFF2A2935);
  static const Color free = Color(0xFF1F1E29);
}

/// Motion timings. Every transition stays at or below 600 ms.
abstract final class RoMotion {
  static const Duration fast = Duration(milliseconds: 200);
  static const Duration step = Duration(milliseconds: 450);
  static const Duration morph = Duration(milliseconds: 550);
  static const Duration ring = Duration(milliseconds: 550);
  static const Duration reduced = Duration(milliseconds: 150);

  // Curves of the approved prototype (prototip-v1.html). Everything in lib/ui
  // takes its easing from here; only continuous or linear motion (progress
  // spin, finish screen) stays outside.
  /// Things arriving or settling: fast start, long soft landing.
  static const Curve out = Cubic(0.22, 1, 0.36, 1);

  /// Shape changes (button, checkbox, leaving screens): slow-fast-slow.
  static const Curve inOut = Cubic(0.65, 0, 0.35, 1);

  /// A small overshoot for toggles and checkbox pops.
  static const Curve overshoot = Cubic(0.34, 1.56, 0.64, 1);

  static const Curve enter = out;
  static const Curve morphCurve = inOut;
}
