import 'package:flutter/material.dart';

import '../../state/installer_state.dart';
import '../../models/detected_systems.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/systems_summary.dart';
import '../tokens.dart';

/// What is on the machine, in the Rehber style: muted lines without a panel
/// and a "Yeniden tara" button.
class SystemsBlock extends StatelessWidget {
  const SystemsBlock({
    super.key,
    required this.flow,
    required this.method,
    this.busy = false,
  });
  final DiskFlowController flow;

  /// The method shown picked, or null: nothing is said to be erased or kept
  /// then, the systems are only listed.
  final String? method;

  /// A Devam scan or validation runs: no rescan under it.
  final bool busy;

  static const _muted = TextStyle(
    fontSize: 13,
    height: 1.35,
    color: RoColors.muted,
  );

  /// How many systems of a group are named; the rest is counted.
  static const _maxListed = 3;

  /// A group's header, its first [_maxListed] systems and a "and N more"
  /// line. The approval dialog lists every erased system.
  static List<Widget> _group(
    InstallerState state,
    String? header,
    List<DetectedSystem> systems,
    TextStyle style, {
    TextStyle? headerStyle,
  }) => [
    if (header != null) Text(state.t(header), style: headerStyle ?? style),
    for (final system in systems.take(_maxListed))
      Text(
        system.label,
        style: style,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    if (systems.length > _maxListed)
      Text(
        state.t('systems_more', {'count': '${systems.length - _maxListed}'}),
        style: style,
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final InstallerState state = flow.state;
    final scan = flow.systems;
    final children = <Widget>[];
    if (scan != null) {
      final summary = summarizeSystems(
        scan,
        state,
        erasesTarget: method == 'full',
      );
      if (summary.erased.isNotEmpty) {
        children
          ..addAll(
            _group(
              state,
              'systems_erased',
              summary.erased,
              const TextStyle(
                fontSize: 13,
                height: 1.35,
                color: Colors.redAccent,
              ),
            ),
          )
          ..add(const SizedBox(height: 4));
      }
      if (summary.kept.isNotEmpty) {
        children
          ..addAll(
            _group(
              state,
              method == null ? null : 'systems_kept',
              summary.kept,
              const TextStyle(fontSize: 13, height: 1.35, color: RoColors.text),
              headerStyle: _muted,
            ),
          )
          ..add(const SizedBox(height: 4));
      }
      if (summary.showNone) {
        children.add(Text(state.t('systems_none'), style: _muted));
      } else {
        if (summary.anyUnreadable) {
          children.add(Text(state.t('systems_unreadable'), style: _muted));
        }
        if (summary.showMenuVisible) {
          children.add(Text(state.t('systems_menu_visible'), style: _muted));
        }
      }
      if (summary.showBitLocker) {
        children
          ..add(const SizedBox(height: 6))
          ..add(Text(state.t('systems_bitlocker_note'), style: _muted));
      }
    } else if (flow.systemsFailed) {
      children.add(
        Text(
          state.t('systems_probe_failed'),
          style: _muted.copyWith(color: RoColors.warn),
        ),
      );
    } else {
      children.add(
        const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                state.t('systems_title'),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: RoColors.accentSoft,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: flow.systemsLoading || flow.isConfirming || busy
                  ? null
                  : flow.probeSystems,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: Text(state.t('systems_rescan')),
              style: TextButton.styleFrom(foregroundColor: RoColors.accentSoft),
            ),
          ],
        ),
        ...children,
      ],
    );
  }
}
