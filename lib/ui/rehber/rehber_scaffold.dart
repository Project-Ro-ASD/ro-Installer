import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controls/morph_button.dart';
import '../motion_policy.dart';
import '../tokens.dart';

/// A question already answered; drawn above the current question. When
/// [onTap] is set the row jumps back to that question.
final class RehberAnswer {
  const RehberAnswer(this.label, this.value, {this.onTap});
  final String label, value;
  final VoidCallback? onTap;
}

const double _actionBarHeight = 72;
const double _underRingHeight = 96;

/// "Question on the left, big ring on the right, fixed action bar below".
///
/// [ring] is scaled to the ring region with a `FittedBox` inside a
/// `SizedBox.square`, so pass a ring built at its natural 420 px size.
class RehberScaffold extends StatelessWidget {
  const RehberScaffold({
    super.key,
    required this.answers,
    required this.title,
    this.subtitle,
    required this.body,
    required this.ring,
    this.underRing,
    this.backLabel,
    this.onBack,
    required this.primaryLabel,
    required this.onPrimary,
    this.primaryBusy = false,
    this.primaryIcon = Icons.arrow_forward_rounded,
  });

  final List<RehberAnswer> answers;
  final String title;
  final String? subtitle;
  final Widget body;
  final Widget ring;
  final Widget? underRing;
  final String? backLabel;
  final VoidCallback? onBack;
  final String primaryLabel;
  final VoidCallback? onPrimary;
  final bool primaryBusy;
  final IconData primaryIcon;

  @override
  Widget build(BuildContext context) {
    final onPrimary = this.onPrimary;
    final onBack = this.onBack;
    final subtitle = this.subtitle;
    final canPrimary = onPrimary != null && !primaryBusy;

    final left = SingleChildScrollView(
      padding: const EdgeInsetsDirectional.fromSTEB(40, 24, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < answers.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _AnswerRow(key: ValueKey('rehber-answer-$i'), answer: answers[i]),
          ],
          if (answers.isNotEmpty) const SizedBox(height: 22),
          _Entrance(
            index: 0,
            child: Text(
              title,
              style: const TextStyle(
                fontFamily: 'Inter Display',
                fontFamilyFallback: ['Inter'],
                fontSize: 38,
                fontWeight: FontWeight.w800,
                letterSpacing: -1.1,
                height: 1.1,
                color: RoColors.text,
              ),
            ),
          ),
          if (subtitle != null)
            _Entrance(
              index: 1,
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 15,
                    height: 1.5,
                    color: RoColors.muted,
                  ),
                ),
              ),
            ),
          const SizedBox(height: 22),
          body,
        ],
      ),
    );

    final right = LayoutBuilder(
      builder: (context, c) {
        final diameter = math
            .min(c.maxWidth * .85, c.maxHeight - _underRingHeight)
            .clamp(200.0, 420.0);
        return Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(
                  dimension: diameter,
                  child: FittedBox(
                    child: SizedBox.square(dimension: 420, child: ring),
                  ),
                ),
                SizedBox(
                  height: _underRingHeight,
                  width: math.max(diameter, 200),
                  child: Center(child: underRing),
                ),
              ],
            ),
          ),
        );
      },
    );

    final actionBar = SizedBox(
      height: _actionBarHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Row(
          children: [
            // Enter on the focused back button goes back, not forward: this
            // Focus sits below the scaffold-wide shortcuts and handles it first.
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: (_, event) {
                if (onBack != null &&
                    event is KeyDownEvent &&
                    (event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
                  onBack();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: Visibility(
                visible: onBack != null,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: TextButton.icon(
                  key: const ValueKey('rehber-back'),
                  onPressed: onBack,
                  icon: const Icon(Icons.arrow_back_rounded, size: 18),
                  label: Text(backLabel ?? ''),
                  style: TextButton.styleFrom(foregroundColor: RoColors.muted),
                ),
              ),
            ),
            const Spacer(),
            RoMorphButton(
              key: const ValueKey('rehber-primary'),
              label: primaryLabel,
              icon: primaryIcon,
              onPressed: onPrimary,
              busy: primaryBusy,
            ),
          ],
        ),
      ),
    );

    return FocusTraversalGroup(
      policy: WidgetOrderTraversalPolicy(),
      child: CallbackShortcuts(
        bindings: {
          if (canPrimary) ...{
            const SingleActivator(LogicalKeyboardKey.enter): onPrimary,
            const SingleActivator(LogicalKeyboardKey.numpadEnter): onPrimary,
          },
          const SingleActivator(LogicalKeyboardKey.escape): ?onBack,
        },
        child: Focus(
          autofocus: true,
          skipTraversal: true,
          child: Column(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      flex: 5,
                      child: KeyedSubtree(
                        key: const ValueKey('rehber-left'),
                        child: left,
                      ),
                    ),
                    Expanded(
                      flex: 6,
                      child: KeyedSubtree(
                        key: const ValueKey('rehber-ring'),
                        child: right,
                      ),
                    ),
                  ],
                ),
              ),
              actionBar,
            ],
          ),
        ),
      ),
    );
  }
}

class _AnswerRow extends StatelessWidget {
  const _AnswerRow({super.key, required this.answer});
  final RehberAnswer answer;

  @override
  Widget build(BuildContext context) {
    final onTap = answer.onTap;
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.check_rounded, size: 15, color: RoColors.ok),
        const SizedBox(width: 10),
        Flexible(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '${answer.label}: ',
                  style: const TextStyle(color: RoColors.muted),
                ),
                TextSpan(
                  text: answer.value,
                  style: const TextStyle(
                    color: Color(0xFFD6D4E2),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            style: const TextStyle(fontSize: 13.5),
          ),
        ),
      ],
    );
    final aligned = Align(
      alignment: AlignmentDirectional.centerStart,
      child: row,
    );
    if (onTap == null) return aligned;
    return Semantics(
      button: true,
      container: true,
      label: '${answer.label}: ${answer.value}',
      onTap: onTap,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: aligned,
          ),
        ),
      ),
    );
  }
}

/// A grid of [children] whose members fade in one after the other.
class RehberStagger extends StatelessWidget {
  const RehberStagger({
    super.key,
    required this.children,
    this.columns = 1,
    this.gap = 10,
  });

  final List<Widget> children;
  final int columns;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final cols = math.max(1, columns);
    final items = [
      for (var i = 0; i < children.length; i++)
        _Entrance(index: i + 2, child: children[i]),
    ];
    final rows = <Widget>[];
    for (var i = 0; i < items.length; i += cols) {
      final cells = <Widget>[];
      for (var j = 0; j < cols; j++) {
        if (j > 0) cells.add(SizedBox(width: gap));
        cells.add(
          Expanded(
            child: i + j < items.length ? items[i + j] : const SizedBox(),
          ),
        );
      }
      if (rows.isNotEmpty) rows.add(SizedBox(height: gap));
      rows.add(
        cols == 1
            ? items[i]
            : IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: cells,
                ),
              ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
    );
  }
}

/// Fade in from 8 px below with blur 4 to 0: 450 ms plus a delay of
/// `min(index * 30, 150)` ms (so at most 600 ms). Reduced motion: a 150 ms
/// fade, no delay, no blur.
class _Entrance extends StatefulWidget {
  const _Entrance({required this.index, required this.child});
  final int index;
  final Widget child;

  @override
  State<_Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<_Entrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  late Animation<double> _t;
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller != null) return;
    _reduced = MotionScope.reducedOf(context);
    final delay = _reduced ? 0 : math.min(widget.index * 30, 150);
    final run = (_reduced ? RoMotion.reduced : RoMotion.step).inMilliseconds;
    final total = run + delay;
    final controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: total),
    );
    _t = CurvedAnimation(
      parent: controller,
      curve: Interval(
        delay / total,
        1,
        curve: _reduced ? Curves.linear : RoMotion.enter,
      ),
    );
    _controller = controller;
    controller.forward();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.child;
    return AnimatedBuilder(
      animation: _t,
      child: child,
      builder: (context, child) {
        // The structure stays the same for the whole life of the widget so
        // focus and hover state below are never remounted.
        final t = _t.value.clamp(0.0, 1.0);
        final sigma = _reduced ? 0.0 : 4 * (1 - t);
        return ImageFiltered(
          enabled: sigma > 0.01,
          imageFilter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: Transform.translate(
            offset: Offset(0, _reduced ? 0 : 8 * (1 - t)),
            child: Opacity(opacity: t, child: child),
          ),
        );
      },
    );
  }
}
