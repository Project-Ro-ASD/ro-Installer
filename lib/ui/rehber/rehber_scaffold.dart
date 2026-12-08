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

/// The default height of [RehberScaffold.pinned].
const double rehberPinnedBarHeight = 92;
const double _underRingHeight = 96;

/// Below this height of the left region the Rehber pieces switch to the
/// compact density, so a 1280x720 window (about 528 px of left region under
/// the shell header) still shows a whole question without scrolling.
const double _compactBelow = 600;

/// How tightly the Rehber pieces are packed. Set by [RehberScaffold] from the
/// height it has; [RehberOption], [RehberStagger] and the steps' own gaps read
/// it. The normal values are the prototype's.
class RehberDensity extends InheritedWidget {
  const RehberDensity({super.key, required this.compact, required super.child});

  final bool compact;

  /// Whether the nearest scaffold is in compact density (false without one).
  static bool compactOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RehberDensity>()?.compact ??
      false;

  @override
  bool updateShouldNotify(RehberDensity old) => compact != old.compact;
}

/// How much the scaffold scales the ring (built at 420 px) on screen. The
/// ring's centre reads it to keep its text readable.
class RingScale extends InheritedWidget {
  const RingScale({super.key, required this.scale, required super.child});

  final double scale;

  /// The scale of the nearest scaffold's ring (1 without one).
  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RingScale>()?.scale ?? 1;

  @override
  bool updateShouldNotify(RingScale old) => scale != old.scale;
}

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
    this.underRingHeight = _underRingHeight,
    this.underRingWidth,
    this.compactBelow = _compactBelow,
    this.primaryKey = const ValueKey('rehber-primary'),
    this.backKey = const ValueKey('rehber-back'),
    this.primaryDanger = false,
    this.backAutofocus = false,
    this.pinned,
    this.afterPinned,
    this.pinnedHeight = rehberPinnedBarHeight,
    this.status,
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

  /// Height of the area under the ring (the ring shrinks to leave it), and
  /// its width (null: the ring's diameter, at least 200).
  final double underRingHeight;
  final double? underRingWidth;

  /// The left region switches to the compact density below this height.
  final double compactBelow;

  /// Keys of the primary and back buttons.
  final Key primaryKey, backKey;

  /// The primary action destroys data: drawn in the danger colour.
  final bool primaryDanger;

  /// The back button takes the focus when the question opens (a destructive
  /// question's safe default).
  final bool backAutofocus;

  /// A bar that stays at the top of the left region while the rest scrolls
  /// (a toolbar): the scrolling part is [body], then [pinned] (fixed height
  /// [pinnedHeight]), then [afterPinned]. Without it the left region is just
  /// [body].
  final Widget? pinned;
  final Widget? afterPinned;
  final double pinnedHeight;

  /// What stops Devam, shown in the action bar between the back button and the
  /// primary button, so it is in view whatever the left region is scrolled to.
  final Widget? status;

  @override
  Widget build(BuildContext context) {
    final onPrimary = this.onPrimary;
    final onBack = this.onBack;
    final subtitle = this.subtitle;
    final canPrimary = onPrimary != null && !primaryBusy;

    Widget leftOf(bool compact) {
      final top = compact ? 10.0 : 24.0;
      final head = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < answers.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _AnswerRow(key: ValueKey('rehber-answer-$i'), answer: answers[i]),
          ],
          if (answers.isNotEmpty) SizedBox(height: compact ? 14 : 22),
          _Entrance(
            index: 0,
            child: Text(
              title,
              style: TextStyle(
                fontFamily: 'Inter Display',
                fontFamilyFallback: const ['Inter'],
                fontSize: compact ? 30 : 38,
                fontWeight: FontWeight.w800,
                letterSpacing: compact ? -0.8 : -1.1,
                height: 1.1,
                color: RoColors.text,
              ),
            ),
          ),
          if (subtitle != null)
            _Entrance(
              index: 1,
              child: Padding(
                padding: EdgeInsets.only(top: compact ? 6 : 8),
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
          SizedBox(height: compact ? 10 : 22),
          body,
        ],
      );
      if (pinned == null) {
        return SingleChildScrollView(
          padding: EdgeInsetsDirectional.fromSTEB(40, top, 24, top),
          child: head,
        );
      }
      return CustomScrollView(
        slivers: [
          SliverPadding(
            padding: EdgeInsetsDirectional.only(start: 40, end: 24, top: top),
            sliver: SliverToBoxAdapter(child: head),
          ),
          SliverPersistentHeader(
            pinned: true,
            delegate: _PinnedBar(height: pinnedHeight, child: pinned!),
          ),
          SliverPadding(
            padding: EdgeInsetsDirectional.only(
              start: 40,
              end: 24,
              bottom: top,
            ),
            sliver: SliverToBoxAdapter(child: afterPinned),
          ),
        ],
      );
    }

    final right = LayoutBuilder(
      builder: (context, c) {
        final diameter = math
            .min(c.maxWidth * .85, c.maxHeight - underRingHeight)
            .clamp(200.0, 420.0);
        final underWidth = underRingWidth ?? math.max(diameter, 200);
        // The outer FittedBox shrinks the column further if it is too big.
        final outer = math.min(
          1.0,
          math.min(
            c.maxWidth / math.max(diameter, underWidth),
            c.maxHeight / (diameter + underRingHeight),
          ),
        );
        return Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(
                  dimension: diameter,
                  child: FittedBox(
                    child: RingScale(
                      scale: diameter / 420 * outer,
                      child: SizedBox.square(dimension: 420, child: ring),
                    ),
                  ),
                ),
                SizedBox(
                  height: underRingHeight,
                  width: underWidth,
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
                  key: backKey,
                  autofocus: backAutofocus,
                  onPressed: onBack,
                  icon: const Icon(Icons.arrow_back_rounded, size: 18),
                  label: Text(backLabel ?? ''),
                  style: TextButton.styleFrom(foregroundColor: RoColors.muted),
                ),
              ),
            ),
            if (status == null)
              const Spacer()
            else
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: status,
                  ),
                ),
              ),
            RoMorphButton(
              key: primaryKey,
              label: primaryLabel,
              icon: primaryIcon,
              onPressed: onPrimary,
              busy: primaryBusy,
              danger: primaryDanger,
            ),
          ],
        ),
      ),
    );

    return FocusTraversalGroup(
      // Explicit order: the left region is built inside a LayoutBuilder, i.e.
      // after the action bar, so plain widget order would put the action
      // bar first.
      policy: OrderedTraversalPolicy(secondary: WidgetOrderTraversalPolicy()),
      child: CallbackShortcuts(
        bindings: {
          if (canPrimary) ...{
            // Key-down only: holding Enter must not repeat the action.
            const SingleActivator(
              LogicalKeyboardKey.enter,
              includeRepeats: false,
            ): onPrimary,
            const SingleActivator(
              LogicalKeyboardKey.numpadEnter,
              includeRepeats: false,
            ): onPrimary,
          },
          const SingleActivator(
            LogicalKeyboardKey.escape,
            includeRepeats: false,
          ): ?onBack,
        },
        // A scope, not a plain Focus: Tab from a plain ancestor node jumps
        // past the answer rows; from a scope it starts at the first control.
        child: FocusScope(
          autofocus: true,
          child: Column(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      flex: 5,
                      child: LayoutBuilder(
                        builder: (context, c) {
                          final compact = c.maxHeight < compactBelow;
                          return RehberDensity(
                            compact: compact,
                            child: FocusTraversalOrder(
                              order: const NumericFocusOrder(0),
                              child: KeyedSubtree(
                                key: const ValueKey('rehber-left'),
                                child: leftOf(compact),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    Expanded(
                      flex: 6,
                      child: FocusTraversalOrder(
                        order: const NumericFocusOrder(1),
                        child: KeyedSubtree(
                          key: const ValueKey('rehber-ring'),
                          child: right,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              FocusTraversalOrder(
                order: const NumericFocusOrder(2),
                child: actionBar,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PinnedBar extends SliverPersistentHeaderDelegate {
  const _PinnedBar({required this.height, required this.child});
  final double height;
  final Widget child;

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => Container(
    height: height,
    padding: const EdgeInsetsDirectional.fromSTEB(40, 6, 24, 6),
    alignment: AlignmentDirectional.centerStart,
    decoration: BoxDecoration(
      color: RoColors.base,
      border: Border(
        bottom: BorderSide(
          color: overlapsContent ? const Color(0xFF2A2935) : Colors.transparent,
        ),
      ),
    ),
    child: child,
  );

  @override
  bool shouldRebuild(_PinnedBar old) => true;
}

class _AnswerRow extends StatefulWidget {
  const _AnswerRow({super.key, required this.answer});
  final RehberAnswer answer;

  @override
  State<_AnswerRow> createState() => _AnswerRowState();
}

class _AnswerRowState extends State<_AnswerRow> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final answer = widget.answer;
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
    final ringed = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: _focused ? Border.all(color: RoColors.accent2, width: 2) : null,
      ),
      child: aligned,
    );
    return Semantics(
      button: true,
      container: true,
      label: '${answer.label}: ${answer.value}',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Focus(
          onFocusChange: (f) => setState(() => _focused = f),
          onKeyEvent: (_, event) {
            // Enter and Space jump back (key-down only); Enter must not
            // reach the scaffold's primary action.
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.numpadEnter ||
                    event.logicalKey == LogicalKeyboardKey.space)) {
              onTap();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: ringed,
            ),
          ),
        ),
      ),
    );
  }
}

/// Vertical space between two blocks of a question body (22 / 14 compact).
class RehberGap extends StatelessWidget {
  const RehberGap({super.key});

  @override
  Widget build(BuildContext context) =>
      SizedBox(height: RehberDensity.compactOf(context) ? 14 : 22);
}

/// A grid of [children] whose members fade in one after the other.
class RehberStagger extends StatelessWidget {
  const RehberStagger({
    super.key,
    required this.children,
    this.columns = 1,
    this.gap,
  });

  final List<Widget> children;
  final int columns;

  /// Space between the cells; null follows the [RehberDensity] (10 / 8).
  final double? gap;

  @override
  Widget build(BuildContext context) {
    final gap = this.gap ?? (RehberDensity.compactOf(context) ? 6.0 : 10.0);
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
