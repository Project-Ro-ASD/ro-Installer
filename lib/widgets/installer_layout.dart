import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:provider/provider.dart';

import '../state/installer_state.dart';
import '../theme/app_theme.dart';
import '../ui/brand/ro_logo.dart';
import '../ui/motion_policy.dart';
import '../ui/shell/stage_progress.dart';
import '../ui/tokens.dart';

/// The installer shell: logo, exit and the stage progress on top, the current
/// step below. Flat background; nothing animates while idle.
class InstallerLayout extends StatelessWidget {
  const InstallerLayout({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final state = Provider.of<InstallerState>(context);
    return Scaffold(
      backgroundColor: RoColors.base,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final metrics = _InstallerViewportMetrics.fromConstraints(
            constraints,
          );
          final media = MediaQuery.of(context);
          return Theme(
            data: _themeForViewport(context, metrics),
            child: MediaQuery(
              data: media.copyWith(
                textScaler: media.textScaler.clamp(
                  maxScaleFactor: metrics.maxTextScale,
                ),
              ),
              child: SafeArea(child: _shell(context, state, metrics)),
            ),
          );
        },
      ),
    );
  }

  ThemeData _themeForViewport(
    BuildContext context,
    _InstallerViewportMetrics metrics,
  ) {
    final base = Theme.of(context);
    final visuals = base.extension<InstallerVisualTokens>()!;
    final motion = base.extension<InstallerMotionTokens>()!;
    final density = base.extension<InstallerDensityTokens>()!;

    return base.copyWith(
      extensions: [
        visuals.copyWith(
          panelRadius: metrics.panelRadius,
          panelBlur: metrics.panelBlur,
          screenPadding: metrics.screenPadding,
        ),
        motion,
        density.copyWith(
          spacingScale: metrics.spacingScale,
          chromeScale: metrics.chromeScale,
          compactChrome: metrics.compactChrome,
          tinyViewport: metrics.tinyViewport,
          showFooter: metrics.showFooter,
          maxTextScale: metrics.maxTextScale,
        ),
      ],
    );
  }

  Widget _shell(
    BuildContext context,
    InstallerState state,
    _InstallerViewportMetrics metrics,
  ) {
    final duration = MotionScope.durationOf(context, RoMotion.step);
    final pad = metrics.screenPadding;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(pad.left, 10, pad.right, 0),
          child: _TopBar(state: state, compact: metrics.tinyViewport),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(pad.left, 6, pad.right, 0),
          child: RoStageProgress(
            stage: stageFor(state, StageWithinScope.maybeOf(context)),
            within:
                StageWithinScope.maybeOf(
                  context,
                )?.of(state.steps[state.currentStep]) ??
                0.5,
            labels: [
              for (final key in const [
                'stage_language',
                'stage_disk',
                'stage_summary',
                'stage_install',
                'stage_done',
              ])
                state.t(key),
            ],
          ),
        ),
        SizedBox(height: metrics.gap(18)),
        Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(pad.left, 0, pad.right, pad.bottom),
            // The whole window width: no centred column with empty
            // gutters (user, 2026-12-08: "tüm ekranı kullanmak istiyorum").
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: double.infinity,
                child: AnimatedSwitcher(
                  duration: duration,
                  switchInCurve: RoMotion.enter,
                  switchOutCurve: RoMotion.inOut,
                  transitionBuilder: (child, animation) => IgnoreWhileLeaving(
                    animation: animation,
                    child: FadeTransition(
                      opacity: animation,
                      // Reduced motion: a plain fade, nothing moves.
                      child: MotionScope.reducedOf(context)
                          ? child
                          : SlideTransition(
                              position: Tween(
                                begin: const Offset(0, 0.02),
                                end: Offset.zero,
                              ).animate(animation),
                              child: child,
                            ),
                    ),
                  ),
                  child: KeyedSubtree(
                    key: ValueKey(state.steps[state.currentStep]),
                    child: child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.state, required this.compact});

  final InstallerState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final canExit =
        !state.installationActive &&
        state.steps[state.currentStep] != 'Install';
    return SizedBox(
      height: 56,
      child: Row(
        children: [
          const RoLogo(size: 40),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  state.t('app_title'),
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: RoColors.text,
                  ),
                ),
                if (!compact)
                  Text(
                    state.t('app_subtitle'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: RoColors.muted,
                    ),
                  ),
              ],
            ),
          ),
          if (canExit)
            TextButton.icon(
              key: const ValueKey('pre-install-exit'),
              style: TextButton.styleFrom(foregroundColor: RoColors.muted),
              icon: const Icon(Icons.logout_rounded, size: 18),
              label: Text(state.t('exit')),
              onPressed: () {
                // This closes only the pre-install GUI. It is never a backend
                // cancellation API, including during the install-screen delay.
                if (!state.installationActive &&
                    state.steps[state.currentStep] != 'Install') {
                  SystemNavigator.pop();
                }
              },
            ),
        ],
      ),
    );
  }
}

class _InstallerViewportMetrics {
  const _InstallerViewportMetrics({
    required this.spacingScale,
    required this.chromeScale,
    required this.screenPadding,
    required this.panelRadius,
    required this.panelBlur,
    required this.compactChrome,
    required this.tinyViewport,
    required this.showFooter,
    required this.maxTextScale,
  });

  final double spacingScale;
  final double chromeScale;
  final EdgeInsets screenPadding;
  final double panelRadius;
  final double panelBlur;
  final bool compactChrome;
  final bool tinyViewport;
  final bool showFooter;
  final double maxTextScale;

  factory _InstallerViewportMetrics.fromConstraints(
    BoxConstraints constraints,
  ) {
    final width = constraints.maxWidth.isFinite ? constraints.maxWidth : 1280.0;
    final height = constraints.maxHeight.isFinite
        ? constraints.maxHeight
        : 820.0;
    final shortestScale = math.min(width / 1280.0, height / 820.0);
    final compactChrome = width < 1160 || height < 780;
    final tinyViewport = width < 900 || height < 640;
    final spacingScale = shortestScale.clamp(0.72, 1.0).toDouble();
    final chromeScale = shortestScale.clamp(0.78, 1.0).toDouble();
    final horizontalPadding = tinyViewport
        ? 10.0
        : compactChrome
        ? 16.0
        : 28.0;
    final verticalPadding = tinyViewport
        ? 8.0
        : compactChrome
        ? 12.0
        : 24.0;

    return _InstallerViewportMetrics(
      spacingScale: spacingScale,
      chromeScale: chromeScale,
      screenPadding: EdgeInsets.symmetric(
        horizontal: horizontalPadding,
        vertical: verticalPadding,
      ),
      panelRadius: tinyViewport
          ? 18
          : compactChrome
          ? 22
          : 28,
      panelBlur: tinyViewport ? 6 : 12,
      compactChrome: compactChrome,
      tinyViewport: tinyViewport,
      showFooter: width >= 760 && height >= 620,
      maxTextScale: tinyViewport
          ? 1.0
          : compactChrome
          ? 1.08
          : 1.18,
    );
  }

  double gap(double value) => value * spacingScale;
}
