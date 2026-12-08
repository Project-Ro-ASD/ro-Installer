import 'package:flutter/material.dart';

import '../motion_policy.dart';
import '../tokens.dart';

/// The primary action. While [busy] it morphs into a 50×50 circle with a
/// spinner and ignores taps; it morphs back when [busy] clears.
class RoMorphButton extends StatefulWidget {
  const RoMorphButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon = Icons.arrow_forward_rounded,
    this.busy = false,
    this.collapsed = false,
    this.danger = false,
    this.autofocus = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool busy;

  /// A bare dot (no spinner, no taps): the pill's start for an entrance, e.g.
  /// the finish screen's restart button. Set to false and it grows into the
  /// pill, the way [busy] shrinks it.
  final bool collapsed;
  final bool danger;
  final bool autofocus;

  static const double height = 50;

  @override
  State<RoMorphButton> createState() => _RoMorphButtonState();
}

class _RoMorphButtonState extends State<RoMorphButton> {
  final FocusNode _focus = FocusNode(debugLabel: 'RoMorphButton');

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final widget = this.widget;
    final onPressed = widget.onPressed;
    final busy = widget.busy;
    final icon = widget.icon;
    const height = RoMorphButton.height;
    final reduced = MotionScope.reducedOf(context);
    final duration = reduced ? RoMotion.reduced : RoMotion.morph;
    final collapsed = widget.collapsed;
    final enabled = onPressed != null && !busy && !collapsed;
    final colour = widget.danger ? RoColors.danger : RoColors.accent;
    final radius = BorderRadius.circular(busy || collapsed ? height / 2 : 12);
    final label = Text(
      widget.label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        color: RoColors.base,
        fontWeight: FontWeight.w800,
        fontSize: 15,
      ),
    );
    final idle = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: label),
          if (icon != null) ...[
            const SizedBox(width: 10),
            Icon(icon, size: 20, color: RoColors.base),
          ],
        ],
      ),
    );
    final dot = const SizedBox.square(
      key: ValueKey('morph-dot'),
      dimension: height,
    );
    final spinner = SizedBox.square(
      key: const ValueKey('morph-spinner'),
      dimension: height,
      child: Center(
        child: SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(
            // A still arc under reduced motion: nothing keeps animating.
            value: reduced ? .3 : null,
            strokeWidth: 3,
            color: RoColors.base,
            backgroundColor: RoColors.base.withValues(alpha: .25),
          ),
        ),
      ),
    );
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: widget.label,
      focusable: true,
      onFocus: _focus.requestFocus,
      onTap: enabled ? onPressed : null,
      child: AnimatedOpacity(
        duration: duration,
        opacity: onPressed == null && !busy && !collapsed ? .35 : 1,
        child: AnimatedContainer(
          duration: duration,
          curve: RoMotion.morphCurve,
          height: height,
          decoration: BoxDecoration(color: colour, borderRadius: radius),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              borderRadius: radius,
              autofocus: widget.autofocus,
              focusNode: _focus,
              onTap: enabled ? onPressed : null,
              child: AnimatedSize(
                duration: duration,
                curve: RoMotion.morphCurve,
                child: ExcludeSemantics(
                  child: busy
                      ? spinner
                      : collapsed
                      ? dot
                      : idle,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
