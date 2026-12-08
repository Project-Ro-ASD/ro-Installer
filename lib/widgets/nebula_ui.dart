import 'dart:ui';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

EdgeInsetsGeometry _scaledPadding(
  BuildContext context,
  EdgeInsetsGeometry padding,
) {
  return EdgeInsetsGeometry.lerp(
    EdgeInsets.zero,
    padding,
    context.installerDensity.chromeScale,
  )!;
}

class NebulaPanel extends StatelessWidget {
  const NebulaPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(28),
    this.width,
    this.height,
    this.alignment,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double? width;
  final double? height;
  final AlignmentGeometry? alignment;

  @override
  Widget build(BuildContext context) {
    final visuals = context.installerVisuals;

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(visuals.panelRadius),
        child: BackdropFilter(
          filter: ImageFilter.blur(
            sigmaX: visuals.panelBlur,
            sigmaY: visuals.panelBlur,
          ),
          child: Container(
            width: width,
            height: height,
            alignment: alignment,
            padding: _scaledPadding(context, padding),
            decoration: BoxDecoration(
              color: visuals.panelColor,
              borderRadius: BorderRadius.circular(visuals.panelRadius),
              border: Border.all(color: visuals.panelBorder),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.35),
                  blurRadius: 40,
                  offset: const Offset(0, 18),
                ),
                BoxShadow(
                  color: Theme.of(
                    context,
                  ).colorScheme.primary.withValues(alpha: 0.08),
                  blurRadius: 36,
                  spreadRadius: -18,
                ),
              ],
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class NebulaPrimaryButton extends StatefulWidget {
  const NebulaPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.padding = const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final EdgeInsetsGeometry padding;

  @override
  State<NebulaPrimaryButton> createState() => _NebulaPrimaryButtonState();
}

class _NebulaPrimaryButtonState extends State<NebulaPrimaryButton> {
  bool _hovered = false;
  bool _pressed = false;
  Offset _hoverOffset = const Offset(0.5, 0.5);

  @override
  Widget build(BuildContext context) {
    final visuals = context.installerVisuals;
    final motion = context.installerMotion;
    final enabled = widget.onPressed != null;
    final magneticOffset = enabled && _hovered
        ? Offset((_hoverOffset.dx - 0.5) * 10, (_hoverOffset.dy - 0.5) * 8)
        : Offset.zero;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onHover: (event) => setState(() {
        _hoverOffset = Offset(
          (event.localPosition.dx / 220).clamp(0.0, 1.0),
          (event.localPosition.dy / 56).clamp(0.0, 1.0),
        );
      }),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
        _hoverOffset = const Offset(0.5, 0.5);
      }),
      child: AnimatedScale(
        scale: enabled
            ? _pressed
                  ? 0.985
                  : _hovered
                  ? 1.05
                  : 1.0
            : 1.0,
        duration: motion.fast,
        curve: motion.emphasisCurve,
        child: Transform.translate(
          offset: magneticOffset,
          child: AnimatedContainer(
            duration: motion.medium,
            curve: motion.enterCurve,
            decoration: BoxDecoration(
              gradient: enabled ? visuals.primaryGradient : null,
              color: enabled
                  ? null
                  : Theme.of(context).colorScheme.outlineVariant,
              borderRadius: BorderRadius.circular(999),
              boxShadow: enabled
                  ? [
                      BoxShadow(
                        color: Theme.of(context).colorScheme.primary.withValues(
                          alpha: _pressed
                              ? 0.46
                              : _hovered
                              ? 0.38
                              : 0.24,
                        ),
                        blurRadius: _pressed
                            ? 34
                            : _hovered
                            ? 28
                            : 18,
                        spreadRadius: _hovered ? 1 : 0,
                      ),
                    ]
                  : const [],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: AnimatedOpacity(
                      duration: motion.fast,
                      opacity: enabled && (_hovered || _pressed) ? 1 : 0,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: RadialGradient(
                            center: Alignment(
                              (_hoverOffset.dx * 2) - 1,
                              (_hoverOffset.dy * 2) - 1,
                            ),
                            radius: 1.05,
                            colors: [
                              Colors.white.withValues(
                                alpha: _pressed ? 0.24 : 0.16,
                              ),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: widget.onPressed,
                      onTapDown: enabled
                          ? (_) => setState(() => _pressed = true)
                          : null,
                      onTapUp: enabled
                          ? (_) => setState(() => _pressed = false)
                          : null,
                      onTapCancel: enabled
                          ? () => setState(() => _pressed = false)
                          : null,
                      child: Padding(
                        padding: _scaledPadding(context, widget.padding),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                widget.label,
                                style: Theme.of(context).textTheme.labelLarge
                                    ?.copyWith(color: Colors.white),
                              ),
                            ),
                            if (widget.icon != null) ...[
                              const SizedBox(width: 10),
                              Icon(widget.icon, color: Colors.white, size: 18),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class NebulaSecondaryButton extends StatefulWidget {
  const NebulaSecondaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.padding = const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final EdgeInsetsGeometry padding;

  @override
  State<NebulaSecondaryButton> createState() => _NebulaSecondaryButtonState();
}

class _NebulaSecondaryButtonState extends State<NebulaSecondaryButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.onPressed != null;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedScale(
        scale: enabled && _hovered ? 1.02 : 1.0,
        duration: context.installerMotion.fast,
        curve: context.installerMotion.emphasisCurve,
        child: OutlinedButton(
          onPressed: widget.onPressed,
          style: OutlinedButton.styleFrom(
            backgroundColor: _hovered
                ? scheme.surface.withValues(alpha: 0.16)
                : Colors.transparent,
            padding: _scaledPadding(context, widget.padding),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.icon != null) ...[
                Icon(
                  widget.icon,
                  size: 18,
                  color: scheme.onSurface.withValues(alpha: 0.76),
                ),
                const SizedBox(width: 10),
              ],
              Text(
                widget.label,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: scheme.onSurface.withValues(alpha: 0.82),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

