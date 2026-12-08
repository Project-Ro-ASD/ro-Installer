import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../state/installer_state.dart';
import '../motion_policy.dart';
import '../rehber/rehber_option.dart';
import '../controls/morph_button.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../shell/stage_progress.dart';
import '../tokens.dart';

/// Which of [count] languages a ring [fraction] (0..1) selects. Language `i`
/// owns the fraction `(i + 1) / count`, so every dial step lands exactly.
int languageIndexAt(double fraction, int count) =>
    ((fraction * count - 1e-9).ceil() - 1).clamp(0, count - 1);

/// Question 1: the installer language.
/// Question 1: the installer language.
///
/// At first only the ring shows, centred, with the chosen language in its
/// middle; turning the ring changes it. Tapping the name opens the full
/// list: the ring slides to the start side and the list appears on the other.
/// The list never closes again. The action bar is fixed: the reduce-motion
/// switch at the start corner, "Start" at the end corner.
class LanguageStep extends StatefulWidget {
  const LanguageStep({super.key});

  @override
  State<LanguageStep> createState() => _LanguageStepState();
}

const double _actionBarHeight = 72;
const double _underRingHeight = 96;

class _LanguageStepState extends State<LanguageStep>
    with SingleTickerProviderStateMixin {
  bool _starting = false;
  Timer? _timer;

  // While the ring's knob is dragged the language is only previewed: the
  // installer's direction flips with it (Arabic, Persian), which would move
  // the ring under the pointer. The drag commits on release.
  bool _dragging = false;
  int? _preview;

  // 0 = ring alone in the middle, 1 = ring at the start side, list shown.
  late final AnimationController _slide = AnimationController(vsync: this);
  bool _open = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) StageWithinScope.read(context)?.report('Welcome', .5);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _slide.dispose();
    super.dispose();
  }

  void _start(InstallerState state) {
    if (_starting) return;
    setState(() => _starting = true);
    _timer = Timer(MotionScope.durationOf(context, RoMotion.morph), () {
      if (mounted) state.nextStep();
    });
  }

  void _openList() {
    if (_open) return;
    setState(() => _open = true);
    if (MotionScope.reducedOf(context)) {
      _slide.value = 1;
    } else {
      _slide.duration = RoMotion.ring;
      _slide.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<InstallerState>();
    final locales = state.availableLocales;
    final n = locales.length;
    final selected = locales.indexWhere(
      (l) => l.code == state.selectedLocale.code,
    );
    final committed = selected < 0 ? 0 : selected;
    final i = _preview ?? committed;
    String name(int index) => locales[index].nativeName;

    final policy = MotionScope.maybeOf(context);
    final forced =
        (policy?.systemReduced ?? false) ||
        MediaQuery.disableAnimationsOf(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;

    final ring = RoRing(
      diameter: 420,
      segments: [
        RingSegment((i + 1).toDouble(), RoColors.accent),
        RingSegment((n - i - 1).toDouble(), RoColors.surface),
      ],
      center: _RingCentre(
        name: name(i),
        hint: state.t('lang_ring_open_hint'),
        open: _open,
        onOpen: _openList,
      ),
      dial: RingDial(
        fraction: (i + 1) / n,
        step: 1 / n,
        bigStep: 3 / n,
        onFraction: (f) {
          final next = languageIndexAt(f, n);
          if (_dragging) {
            if (next != i) setState(() => _preview = next);
          } else if (next != committed) {
            state.updateLanguage(locales[next].code);
          }
        },
        onDragStart: () => _dragging = true,
        onDragEnd: () {
          final next = _preview;
          setState(() {
            _dragging = false;
            _preview = null;
          });
          if (next != null && next != committed) {
            state.updateLanguage(locales[next].code);
          }
        },
        semanticLabel: state.t('stage_language'),
        semanticValue: name(i),
        semanticIncreasedValue: name(math.min(i + 1, n - 1)),
        semanticDecreasedValue: name(math.max(i - 1, 0)),
      ),
    );

    final underRing = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          state.t('lang_ring_count', {'count': '$n'}),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 14, color: RoColors.muted),
        ),
        const SizedBox(height: 6),
        Text(
          state.t('lang_ring_hint'),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 13, color: Color(0xFF6F6D84)),
        ),
      ],
    );

    final canPrimary = !_starting;
    final actionBar = SizedBox(
      height: _actionBarHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: RehberSwitchRow(
                label: state.t('motion_reduce'),
                value: MotionScope.reducedOf(context),
                onChanged: forced ? null : (v) => policy?.userReduced = v,
                note: forced ? state.t('motion_reduce_forced') : null,
              ),
            ),
            const Spacer(),
            RoMorphButton(
              key: const ValueKey('rehber-primary'),
              label: state.t('rehber_start'),
              icon: Icons.arrow_forward_rounded,
              onPressed: canPrimary ? () => _start(state) : null,
              busy: _starting,
            ),
          ],
        ),
      ),
    );

    final stage = LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final h = c.maxHeight;
        final diameter = math
            .min(math.min(w * .4, h - _underRingHeight), 420.0)
            .clamp(200.0, 420.0);
        // The ring's resting place when the list is open: centred in the
        // start-side 56% of the width... clamp so it never leaves the screen.
        final openCentre = math.max(w * .28, diameter / 2 + 24);
        final shift = (w / 2 - openCentre) * (rtl ? 1 : -1);
        final listWidth = math.max(0.0, w - (w * .54) - 40);
        final compact = h < 600;
        return Stack(
          children: [
            Center(
              child: AnimatedBuilder(
                animation: _slide,
                builder: (context, child) {
                  final t = RoMotion.out.transform(_slide.value);
                  return Transform.translate(
                    offset: Offset(shift * t, 0),
                    child: child,
                  );
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: diameter,
                      child: FittedBox(
                        child: RingScale(
                          scale: diameter / 420,
                          child: SizedBox.square(dimension: 420, child: ring),
                        ),
                      ),
                    ),
                    SizedBox(
                      height: _underRingHeight,
                      width: math.max(diameter, 320),
                      child: Center(child: underRing),
                    ),
                  ],
                ),
              ),
            ),
            if (_open)
              PositionedDirectional(
                end: 40,
                top: 0,
                bottom: 0,
                width: listWidth,
                child: RehberDensity(
                  compact: compact,
                  child: FadeTransition(
                    opacity: _slide,
                    // Centred on the ring's middle (the stage minus the
                    // block under the ring); scrolls when it does not fit.
                    child: LayoutBuilder(
                      builder: (context, lc) {
                        final vpad = compact ? 10.0 : 24.0;
                        final ringMiddle = math.max(
                          0.0,
                          lc.maxHeight - _underRingHeight,
                        );
                        return SingleChildScrollView(
                          key: const ValueKey('lang-list'),
                          padding: EdgeInsets.symmetric(vertical: vpad),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minHeight: math.max(0.0, ringMiddle - 2 * vpad),
                            ),
                            child: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    state.t('lang_q_title'),
                                    style: TextStyle(
                                      fontFamily: 'Inter Display',
                                      fontFamilyFallback: const ['Inter'],
                                      fontSize: compact ? 26 : 32,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.8,
                                      height: 1.1,
                                      color: RoColors.text,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    state.t('lang_q_sub'),
                                    style: const TextStyle(
                                      fontSize: 15,
                                      height: 1.5,
                                      color: RoColors.muted,
                                    ),
                                  ),
                                  SizedBox(height: compact ? 10 : 18),
                                  RehberStagger(
                                    columns: listWidth >= 400 ? 2 : 1,
                                    children: [
                                      for (final locale in locales)
                                        RehberOption(
                                          key: ValueKey('lang-${locale.code}'),
                                          title: locale.nativeName,
                                          selected:
                                              locale.code ==
                                              locales[committed].code,
                                          onTap: () =>
                                              state.updateLanguage(locale.code),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );

    return FocusTraversalGroup(
      policy: WidgetOrderTraversalPolicy(),
      child: CallbackShortcuts(
        bindings: {
          if (canPrimary) ...{
            // Key-down only: holding Enter must not repeat the action.
            const SingleActivator(
              LogicalKeyboardKey.enter,
              includeRepeats: false,
            ): () =>
                _start(state),
            const SingleActivator(
              LogicalKeyboardKey.numpadEnter,
              includeRepeats: false,
            ): () =>
                _start(state),
          },
        },
        child: FocusScope(
          autofocus: true,
          child: Column(
            children: [
              Expanded(child: stage),
              actionBar,
            ],
          ),
        ),
      ),
    );
  }
}

/// The ring's middle: the chosen language's name. Tapping it (or Enter /
/// Space while it is focused) opens the list; once open it is just a label.
class _RingCentre extends StatefulWidget {
  const _RingCentre({
    required this.name,
    required this.hint,
    required this.open,
    required this.onOpen,
  });

  final String name, hint;
  final bool open;
  final VoidCallback onOpen;

  @override
  State<_RingCentre> createState() => _RingCentreState();
}

class _RingCentreState extends State<_RingCentre> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final open = widget.open;
    final label = SizedBox(
      width: 420 * .6,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              widget.name,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: 'Inter Display',
                fontFamilyFallback: ['Inter'],
                fontSize: 46,
                fontWeight: FontWeight.w800,
                color: RoColors.text,
              ),
            ),
          ),
          if (!open) ...[
            const SizedBox(height: 6),
            const Icon(
              Icons.unfold_more_rounded,
              size: 22,
              color: RoColors.muted,
            ),
          ],
        ],
      ),
    );
    if (open) return label;
    return Semantics(
      button: true,
      container: true,
      label: '${widget.name}. ${widget.hint}',
      onTap: widget.onOpen,
      child: ExcludeSemantics(
        child: Focus(
          onFocusChange: (f) => setState(() => _focused = f),
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.numpadEnter ||
                    event.logicalKey == LogicalKeyboardKey.space)) {
              widget.onOpen();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              key: const ValueKey('lang-centre'),
              behavior: HitTestBehavior.opaque,
              onTap: widget.onOpen,
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  border: _focused
                      ? Border.all(color: RoColors.accent2, width: 2)
                      : null,
                ),
                child: Padding(padding: const EdgeInsets.all(10), child: label),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
