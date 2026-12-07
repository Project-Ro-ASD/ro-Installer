import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../motion_policy.dart';
import '../tokens.dart';
import 'rehber_scaffold.dart' show RehberDensity;

const Color _hover = Color(0xFF1D1C27);
const Color _subtle = Color(0xFF8A88A0);
const Color _radioIdle = Color(0xFF4A4860);

/// Space activates the focused control; Enter is left alone so it reaches the
/// scaffold's "primary action" shortcut.
KeyEventResult _spaceActivates(KeyEvent event, VoidCallback? onTap) {
  if (onTap != null &&
      event is KeyDownEvent &&
      event.logicalKey == LogicalKeyboardKey.space) {
    onTap();
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}

/// One choice of a question: a tile with an optional [leading] widget, a
/// title, an optional subtitle and a radio mark. [onTap] null = disabled.
class RehberOption extends StatefulWidget {
  const RehberOption({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.footer,
    required this.selected,
    this.onTap,
    this.semanticHint,
    this.subtitleMaxLines,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;

  /// An extra line under the subtitle (e.g. a warning in its own colour).
  final Widget? footer;
  final bool selected;
  final VoidCallback? onTap;
  final String? semanticHint;

  /// Longer subtitles end in an ellipsis (null: any number of lines).
  final int? subtitleMaxLines;

  @override
  State<RehberOption> createState() => _RehberOptionState();
}

class _RehberOptionState extends State<RehberOption> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final selected = widget.selected;
    final duration = MotionScope.durationOf(context, RoMotion.fast);
    final background = selected
        ? RoColors.raised
        : (_hovered && enabled ? _hover : RoColors.surface);
    final subtitle = widget.subtitle;
    final leading = widget.leading;
    final footer = widget.footer;
    // Disabled: the title, icon and radio dim; the reason (subtitle,
    // footer) stays readable.
    Widget dim(Widget child) =>
        enabled ? child : Opacity(opacity: .42, child: child);

    final tile = AnimatedContainer(
      duration: duration,
      padding: EdgeInsets.symmetric(
        horizontal: 16,
        vertical: RehberDensity.compactOf(context) ? 7 : 14,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          width: 1.5,
          color: selected
              ? RoColors.accent
              : (_focused ? RoColors.accentSoft : const Color(0x00000000)),
        ),
      ),
      child: Row(
        children: [
          if (leading != null) ...[dim(leading), const SizedBox(width: 14)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                dim(
                  Text(
                    widget.title,
                    style: const TextStyle(
                      fontSize: 15,
                      color: RoColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle,
                      maxLines: widget.subtitleMaxLines,
                      overflow: widget.subtitleMaxLines == null
                          ? null
                          : TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13, color: _subtle),
                    ),
                  ),
                if (footer != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: footer,
                  ),
              ],
            ),
          ),
          const SizedBox(width: 14),
          dim(_Radio(selected: selected, duration: duration)),
        ],
      ),
    );

    // Keyboard focus: a ring outside the tile, also on the selected one
    // (whose accent border alone looks the same focused or not).
    final ringed = Stack(
      fit: StackFit.passthrough,
      clipBehavior: Clip.none,
      children: [
        tile,
        if (_focused)
          Positioned(
            left: -4,
            top: -4,
            right: -4,
            bottom: -4,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('rehber-option-focus'),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(color: RoColors.accent2, width: 2),
                ),
              ),
            ),
          ),
      ],
    );

    return Semantics(
      container: true,
      inMutuallyExclusiveGroup: true,
      checked: selected,
      enabled: enabled,
      button: true,
      label: [widget.title, ?subtitle].join(', '),
      hint: widget.semanticHint,
      onTap: widget.onTap,
      child: ExcludeSemantics(
        child: Focus(
          canRequestFocus: enabled,
          skipTraversal: !enabled,
          onFocusChange: (f) => setState(() => _focused = f),
          onKeyEvent: (_, event) => _spaceActivates(event, widget.onTap),
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: ringed,
            ),
          ),
        ),
      ),
    );
  }
}

class _Radio extends StatelessWidget {
  const _Radio({required this.selected, required this.duration});
  final bool selected;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: duration,
      width: 18,
      height: 18,
      padding: const EdgeInsets.all(0),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? RoColors.accent : const Color(0x00000000),
        border: Border.all(
          width: 2,
          color: selected ? RoColors.accent : _radioIdle,
        ),
      ),
      child: AnimatedContainer(
        duration: duration,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            width: 3,
            color: selected ? RoColors.raised : const Color(0x00000000),
          ),
        ),
      ),
    );
  }
}

/// A labelled on/off switch. [onChanged] null = disabled.
class RehberSwitchRow extends StatefulWidget {
  const RehberSwitchRow({
    super.key,
    required this.label,
    this.note,
    required this.value,
    this.onChanged,
  });

  final String label;
  final String? note;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  State<RehberSwitchRow> createState() => _RehberSwitchRowState();
}

class _RehberSwitchRowState extends State<RehberSwitchRow> {
  bool _focused = false;

  void _toggle() => widget.onChanged?.call(!widget.value);

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    final on = widget.value;
    final note = widget.note;
    Widget dim(Widget child) =>
        enabled ? child : Opacity(opacity: .42, child: child);
    final colorDuration = MotionScope.durationOf(
      context,
      const Duration(milliseconds: 300),
    );
    final slideDuration = MotionScope.durationOf(
      context,
      const Duration(milliseconds: 350),
    );
    final track = AnimatedContainer(
      duration: colorDuration,
      width: 38,
      height: 22,
      decoration: BoxDecoration(
        color: on ? RoColors.accent : const Color(0xFF2A2935),
        borderRadius: BorderRadius.circular(11),
      ),
      // The focus ring is drawn over the track: a border in `decoration`
      // would shrink the content box and nudge the thumb.
      foregroundDecoration: _focused
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: RoColors.accentSoft, width: 1.5),
            )
          : null,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          AnimatedPositionedDirectional(
            duration: slideDuration,
            curve: const Cubic(.34, 1.56, .64, 1),
            start: on ? 19 : 3,
            top: 3,
            child: AnimatedContainer(
              duration: colorDuration,
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: on ? const Color(0xFFFFFFFF) : RoColors.muted,
              ),
            ),
          ),
        ],
      ),
    );
    return Semantics(
      container: true,
      toggled: on,
      enabled: enabled,
      label: [widget.label, ?note].join(', '),
      onTap: enabled ? _toggle : null,
      child: ExcludeSemantics(
        child: Focus(
          canRequestFocus: enabled,
          skipTraversal: !enabled,
          onFocusChange: (f) => setState(() => _focused = f),
          onKeyEvent: (_, e) => _spaceActivates(e, enabled ? _toggle : null),
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled ? _toggle : null,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        dim(
                          Text(
                            widget.label,
                            style: const TextStyle(
                              fontSize: 15,
                              color: RoColors.text,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        // Why it is off: readable (>= 4.5:1), not dimmed.
                        if (note != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              note,
                              style: const TextStyle(
                                fontSize: 12.5,
                                color: _subtle,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  dim(track),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
