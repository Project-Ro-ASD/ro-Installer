import 'package:flutter/material.dart';

import '../../services/helper_client.dart';
import '../../services/install_stages/manual_v2_execution.dart'
    show manualV2MountingImplemented;
import '../../state/installer_state.dart';
import '../../widgets/helper_error_text.dart';
import '../disk/disk_layout.dart';
import '../disk/layout_marks.dart';
import '../flow/disk_flow_controller.dart';
import '../format.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';
import 'systems_block.dart';

/// Whether "Elle bölümleme" can be picked. It follows the manual v2 install
/// gate ([manualV2MountingImplemented]): while that is off the installer
/// refuses a manual plan with `UNSUPPORTED_MODE`, so the option is shown dimmed
/// as "in development" and a tap only explains that. Tests turn it on
/// (`test/flutter_test_config.dart`).
@visibleForTesting
bool showManualMethod = manualV2MountingImplemented;

const _methods = ['shrink', 'full', 'free_space', 'replace', 'manual'];

/// "Bu diskte ne yapalım?": the partitioning method.
class MethodQuestionView extends StatelessWidget {
  const MethodQuestionView({
    super.key,
    required this.flow,
    required this.state,
    required this.answers,
    required this.selected,
    required this.onPick,
    required this.onContinue,
    required this.onBack,
    required this.busy,
    required this.error,
    required this.noFreePlans,
  });

  final DiskFlowController flow;
  final InstallerState state;
  final List<RehberAnswer> answers;

  /// The method shown picked, or null: none is until the user taps one,
  /// unless the disk is known to be empty.
  final String? selected;
  final ValueChanged<String> onPick;

  /// Null while Devam is not possible.
  final VoidCallback? onContinue;

  /// Null while going back is not possible.
  final VoidCallback? onBack;
  final bool busy;

  /// A helper error from the last Devam, shown in red.
  final HelperException? error;

  /// The free-space scan found nothing (shown under the options).
  final bool noFreePlans;

  static const _icons = {
    'shrink': Icons.compress_rounded,
    'full': Icons.delete_sweep_rounded,
    'free_space': Icons.add_to_photos_rounded,
    'replace': Icons.swap_horiz_rounded,
    'manual': Icons.tune_rounded,
  };

  DiskLayout? get _layout {
    final disk = state.selectedDisk;
    final entry = disk.isEmpty ? null : flow.layoutOf(disk);
    return entry?.status == LayoutStatus.ready ? entry!.layout : null;
  }

  int _diskBytes() {
    final size = state.selectedDiskDetails?['size'];
    return size is int ? size : int.tryParse('$size') ?? 0;
  }

  String _title(String method) => state.t('method_${_key(method)}_title');
  String _key(String m) => m == 'free_space' ? 'free' : m;

  String _sub(String method, DiskLayout? layout) {
    switch (method) {
      case 'full':
        final scan = flow.systems;
        final labels = [
          for (final s in scan?.systems ?? const [])
            if (s.disk == state.selectedDisk) s.label,
        ];
        return labels.isEmpty
            ? state.t('method_full_sub')
            : state.t('method_full_sub_systems', {
                // Three names at most: the block under the ring counts the rest
                // and the approval lists every one.
                'systems':
                    labels.take(3).join(', ') + (labels.length > 3 ? ' …' : ''),
              });
      case 'free_space':
        final free = layout == null ? null : largestFree(layout);
        if (layout != null && free == null) return state.t('method_free_none');
        return free == null
            ? ''
            : state.t('method_free_sub', {'size': formatGb(free.bytes)});
      default:
        return state.t('method_${method}_sub');
    }
  }

  Widget _body(BuildContext context, DiskLayout? layout) {
    final noFree = layout != null && largestFree(layout) == null;
    final enabled = !flow.isConfirming && !busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RehberStagger(
          children: [
            for (final m in _methods)
              if (m == 'manual' && !showManualMethod)
                _manualSoon(context, enabled)
              else
                RehberOption(
                  key: ValueKey('method-$m'),
                  leading: Icon(
                    _icons[m],
                    size: 24,
                    color: RoColors.accentSoft,
                  ),
                  title: _title(m),
                  subtitle: _sub(m, layout).isEmpty ? null : _sub(m, layout),
                  subtitleMaxLines: 2,
                  selected: selected == m,
                  onTap: !enabled || (m == 'free_space' && noFree)
                      ? null
                      : () => onPick(m),
                ),
          ],
        ),
        if (noFreePlans)
          _line(
            state.t(
              flow.freeLimit
                  ? 'disk_free_space_limit'
                  : 'disk_free_space_empty',
            ),
            RoColors.warn,
          ),
        if (error != null)
          _line(helperErrorText(state, error!), RoColors.danger),
      ],
    );
  }

  /// "Elle bölümleme" while it is in development: dimmed, never picked; a tap
  /// explains why.
  Widget _manualSoon(BuildContext context, bool enabled) => Opacity(
    opacity: .55,
    child: RehberOption(
      key: const ValueKey('method-manual'),
      leading: const Icon(
        Icons.construction_rounded,
        size: 24,
        color: RoColors.muted,
      ),
      title: _title('manual'),
      subtitle: state.t('method_manual_soon_sub'),
      subtitleMaxLines: 2,
      selected: false,
      onTap: enabled ? () => _explainManualSoon(context) : null,
    ),
  );

  void _explainManualSoon(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('method-manual-soon-dialog'),
        backgroundColor: RoColors.surface,
        title: Text(
          state.t('method_manual_soon_title'),
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: RoColors.text,
          ),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Text(
            state.t('method_manual_soon_body'),
            style: const TextStyle(fontSize: 15, color: RoColors.text),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(state.t('close')),
          ),
        ],
      ),
    );
  }

  Widget _line(String text, Color color) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Text(text, style: TextStyle(fontSize: 14, color: color)),
  );

  @override
  Widget build(BuildContext context) {
    final layout = _layout;
    final method = selected;
    final marks = <LayoutMark>[];
    LayoutSlice? free;
    if (layout != null && layout.slices.isNotEmpty) {
      if (method == 'full') {
        marks.add(
          LayoutMark(
            startSector: layout.slices.first.startSector,
            endSector: layout.slices.last.endSector,
            color: RoColors.danger,
            hatched: true,
          ),
        );
      } else if (method == 'free_space') {
        free = largestFree(layout);
        if (free != null) {
          marks.add(
            LayoutMark(
              startSector: free.startSector,
              endSector: free.endSector,
              color: RoColors.accent,
              emphasized: true,
            ),
          );
        }
      }
    }
    final painted = layout == null ? null : paintLayout(layout, marks);
    final ring = RoRing(
      diameter: 420,
      segments: painted?.segments ?? const [RingSegment(1, RoColors.surface)],
      center: state.selectedDiskDetails == null
          ? null
          : method == 'full'
          ? ringCenter(formatGb(_diskBytes()), state.t('ring_center_erase'))
          : ringCenter(
              formatGb(_diskBytes()),
              '${state.selectedDiskDetails!['model'] ?? state.selectedDisk}',
            ),
    );

    Widget? under;
    if (layout != null) {
      final entries = method == 'full'
          ? [
              (
                color: RoColors.danger,
                name: state.t('legend_erase'),
                bytes: layout.sizeBytes,
              ),
            ]
          : [
              ...layoutLegend(state, layout),
              if (free != null)
                (
                  color: RoColors.accent,
                  name: state.t('legend_ro'),
                  bytes: free.bytes,
                ),
            ];
      under = LayoutLegend(entries: entries);
    }
    // The systems list sits under the ring, below the legend, at its natural
    // size (it names what is erased).
    final legend = under;
    under = underRingBlock(
      width: 440,
      children: [
        if (legend != null) ...[legend, const SizedBox(height: 8)],
        SystemsBlock(flow: flow, method: method, busy: busy),
      ],
    );

    return RehberScaffold(
      answers: answers,
      title: state.t('method_q_title'),
      subtitle: state.t('method_q_sub'),
      body: _body(context, layout),
      ring: ring,
      underRing: under,
      underRingHeight: 320,
      underRingWidth: 440,
      compactBelow: 700,
      backLabel: state.t('rehber_back'),
      onBack: onBack,
      primaryLabel: state.t('rehber_continue'),
      onPrimary: onContinue,
      primaryBusy: busy,
    );
  }
}
