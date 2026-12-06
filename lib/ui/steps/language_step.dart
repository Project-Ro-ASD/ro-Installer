import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/installer_state.dart';
import '../motion_policy.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../shell/stage_progress.dart';
import '../tokens.dart';

/// Which of [count] languages a ring [fraction] (0..1) selects. Language `i`
/// owns the fraction `(i + 1) / count`, so every dial step lands exactly.
int languageIndexAt(double fraction, int count) =>
    ((fraction * count - 1e-9).ceil() - 1).clamp(0, count - 1);

/// Question 1: the installer language.
class LanguageStep extends StatefulWidget {
  const LanguageStep({super.key});

  @override
  State<LanguageStep> createState() => _LanguageStepState();
}

class _LanguageStepState extends State<LanguageStep> {
  bool _starting = false;
  Timer? _timer;

  // While the ring's knob is dragged the language is only previewed: the
  // installer's direction flips with it (Arabic, Persian), which would move
  // the ring under the pointer. The drag commits on release.
  bool _dragging = false;
  int? _preview;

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
    super.dispose();
  }

  void _start(InstallerState state) {
    if (_starting) return;
    setState(() => _starting = true);
    _timer = Timer(MotionScope.durationOf(context, RoMotion.morph), () {
      if (mounted) state.nextStep();
    });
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

    final ring = RoRing(
      diameter: 420,
      segments: [
        RingSegment((i + 1).toDouble(), RoColors.accent),
        RingSegment((n - i - 1).toDouble(), RoColors.surface),
      ],
      center: SizedBox(
        width: 420 * .6,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            name(i),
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

    return RehberScaffold(
      answers: const [],
      title: state.t('lang_q_title'),
      subtitle: state.t('lang_q_sub'),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RehberStagger(
            columns: 2,
            children: [
              for (final locale in locales)
                RehberOption(
                  key: ValueKey('lang-${locale.code}'),
                  title: locale.nativeName,
                  selected: locale.code == locales[committed].code,
                  onTap: () => state.updateLanguage(locale.code),
                ),
            ],
          ),
          const RehberGap(),
          RehberSwitchRow(
            label: state.t('motion_reduce'),
            value: MotionScope.reducedOf(context),
            onChanged: forced ? null : (v) => policy?.userReduced = v,
            note: forced ? state.t('motion_reduce_forced') : null,
          ),
        ],
      ),
      ring: ring,
      underRing: Column(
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
      ),
      primaryLabel: state.t('rehber_start'),
      primaryBusy: _starting,
      onPrimary: _starting ? null : () => _start(state),
    );
  }
}
