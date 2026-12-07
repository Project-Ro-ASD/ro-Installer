import 'package:flutter/material.dart';

import '../../models/gpt_disk_snapshot.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../../widgets/helper_error_text.dart';
import '../../widgets/manual_plan_editor.dart';
import '../disk/disk_layout.dart';
import '../disk/layout_marks.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/manual_flow.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';

/// The colour a role has on the ring and in the legend.
Color manualRoleColor(String role) => switch (role) {
  'esp' => RoColors.accent2,
  'boot' => RoColors.warn,
  _ => RoColors.accent,
};

/// The name a role has on the legend and under the ring.
String manualRoleName(String role) => switch (role) {
  'esp' => 'EFI',
  'boot' => '/boot',
  _ => '/',
};

/// "Bölümleri sen seç": one target per role (EFI, /boot, root) in the left
/// region, the disk on the ring with each chosen role painted on it, and the
/// guide and the plan's warnings under the ring. The disk is read when the
/// question opens (the caller starts [ManualFlow.scan]).
class ManualQuestionView extends StatefulWidget {
  const ManualQuestionView({
    super.key,
    required this.flow,
    required this.state,
    required this.answers,
    required this.onContinue,
    required this.onBack,
    required this.busy,
    required this.error,
  });

  final DiskFlowController flow;
  final InstallerState state;
  final List<RehberAnswer> answers;

  /// Null while Devam is not possible.
  final VoidCallback? onContinue;
  final VoidCallback? onBack;
  final bool busy;

  /// The helper error of the scan, if it failed.
  final HelperException? error;

  @override
  State<ManualQuestionView> createState() => _ManualQuestionViewState();
}

class _ManualQuestionViewState extends State<ManualQuestionView> {
  // What a tap on a partition of the ring says when it assigns nothing; gone
  // on the next tap.
  String? _why;

  /// Set when a scan started here failed.
  HelperException? _scanError;

  ManualFlow get _manual => widget.flow.manualFlow;
  InstallerState get _state => widget.state;
  bool get _enabled => !widget.flow.isConfirming && !widget.busy;

  Future<void> _rescan() async {
    setState(() {
      _scanError = null;
      _why = null;
    });
    final error = await _manual.scan();
    if (mounted && error != null) setState(() => _scanError = error);
  }

  /// A chosen role's range on the disk, in sectors (inclusive), or null.
  ({int start, int end})? _range(GptDiskSnapshot snapshot, String role) {
    final selected = _manual.selected(role);
    if (selected == null) return null;
    if (selected.startsWith('existing:')) {
      final number = int.tryParse(selected.split(':').last);
      for (final p in snapshot.partitions) {
        if (p.number == number) return (start: p.startSector, end: p.endSector);
      }
      return null;
    }
    final start = int.tryParse(_manual.start(role));
    final size = int.tryParse(_manual.size(role));
    if (start == null || size == null || size <= 0) return null;
    final perMiB = 1048576 ~/ snapshot.logicalSectorBytes;
    return (start: start * perMiB, end: (start + size) * perMiB - 1);
  }

  bool _formatted(String role) =>
      (_manual.selected(role)?.startsWith('existing:') ?? false) &&
      (role != 'esp' || _manual.formatEsp);

  void _tap(
    GptDiskSnapshot snapshot,
    DiskLayout layout,
    PaintedLayout painted,
    int segment,
  ) {
    if (_why != null) setState(() => _why = null);
    if (segment < 0 || segment >= painted.sliceOf.length) return;
    final index = painted.sliceOf[segment];
    if (index == null) return;
    final number = layout.slices[index].partitionNumber;
    if (number == null) return;
    final value = 'existing:$number';
    final offers = <String, ({String text, bool usable})>{};
    for (final role in ManualFlow.roles) {
      final option = _manual.options(role)[value];
      if (option != null) offers[role] = option;
    }
    final unset = [
      for (final entry in offers.entries)
        if (_manual.selected(entry.key) == null && entry.value.usable)
          entry.key,
    ];
    if (unset.length == 1 && _enabled) {
      _manual.choose(unset.single, value);
      return;
    }
    if (offers.isEmpty) return;
    setState(() {
      _why = [
        for (final entry in offers.entries)
          '${manualRoleName(entry.key)}: ${entry.value.text}',
      ].join('\n');
    });
  }

  /// The layout Ro-ASD needs, in a dialog at natural size.
  Future<void> _openGuide() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      key: const ValueKey('manual-guide-dialog'),
      title: Text(_state.t('manual_guide_title')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final part in const ['efi', 'boot', 'root', 'warning'])
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(_state.t('manual_guide_$part')),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('manual-guide-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(_state.t('close')),
        ),
      ],
    ),
  );

  Widget _status() {
    final error = widget.error ?? _scanError;
    if (_manual.loading) {
      return Row(
        children: [
          const SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              _state.t('disk_free_space_loading'),
              style: const TextStyle(fontSize: 14, color: RoColors.muted),
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (error != null && _manual.snapshot == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              helperErrorText(_state, error),
              style: const TextStyle(fontSize: 14, color: RoColors.danger),
            ),
          ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: _enabled ? _rescan : null,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(_state.t('disk_free_space_probe')),
            style: TextButton.styleFrom(
              foregroundColor: RoColors.accentSoft,
              visualDensity: VisualDensity.compact,
            ),
          ),
        ),
      ],
    );
  }

  Widget _body() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ManualPlanEditor(
        flow: widget.flow,
        enabled: _enabled,
        showGuide: false,
        showWarnings: false,
      ),
      _status(),
    ],
  );

  Widget _text(String text, {Key? key, Color color = RoColors.muted}) => Text(
    text,
    key: key,
    textAlign: TextAlign.center,
    style: TextStyle(fontSize: 13, height: 1.35, color: color),
  );

  @override
  Widget build(BuildContext context) {
    final manual = _manual;
    final snapshot = manual.snapshot;
    final layout = snapshot == null ? null : DiskLayout.fromSnapshot(snapshot);
    final marks = <LayoutMark>[];
    final legend = <LegendEntry>[];
    if (snapshot != null) {
      for (final role in ManualFlow.roles) {
        final range = _range(snapshot, role);
        if (range == null) continue;
        marks.add(
          LayoutMark(
            startSector: range.start,
            endSector: range.end,
            color: manualRoleColor(role),
            emphasized: true,
            hatched: _formatted(role),
          ),
        );
        legend.add((
          color: manualRoleColor(role),
          name: manualRoleName(role),
          bytes: (range.end - range.start + 1) * snapshot.logicalSectorBytes,
        ));
      }
    }
    final painted = layout == null ? null : paintLayout(layout, marks);
    final ring = RoRing(
      diameter: 420,
      segments: painted?.segments ?? const [RingSegment(1, RoColors.surface)],
      onSegmentTap: painted == null
          ? null
          : (segment) => _tap(snapshot!, layout!, painted, segment),
    );

    final plan = _state.selectedManualPlan;
    final warnings = manual.snapshot == null || manual.invalid || plan == null
        ? const <String>[]
        : manualPlanWarnings(plan);
    final why = _why;
    // Natural size, no outer scaling: the warnings name what is erased or
    // reused. Only the legend fits itself to the ring's width.
    final under = SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (legend.isNotEmpty) ...[
            LayoutLegend(entries: legend),
            const SizedBox(height: 4),
          ],
          TextButton.icon(
            key: const ValueKey('manual-guide-button'),
            onPressed: _openGuide,
            icon: const Icon(Icons.help_outline_rounded, size: 18),
            label: Text(_state.t('manual_guide_open')),
            style: TextButton.styleFrom(
              foregroundColor: RoColors.accentSoft,
              visualDensity: VisualDensity.compact,
            ),
          ),
          if (manual.snapshot != null) ...[
            if (manual.invalid)
              _text(
                _state.t('manual_invalid'),
                key: const ValueKey('manual-invalid'),
                color: RoColors.danger,
              ),
            for (final key in warnings)
              _text(_state.t(key), color: RoColors.warn),
            if (why != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: _text(
                  why,
                  key: const ValueKey('ring-why'),
                  color: RoColors.warn,
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: _text(
                  _state.t('ring_hint_tap'),
                  key: const ValueKey('ring-hint'),
                ),
              ),
          ],
        ],
      ),
    );

    return RehberScaffold(
      answers: widget.answers,
      title: _state.t('manual_q_title'),
      body: _body(),
      ring: ring,
      underRing: under,
      underRingHeight: 300,
      underRingWidth: 440,
      compactBelow: 700,
      backLabel: _state.t('rehber_back'),
      onBack: widget.onBack,
      primaryLabel: _state.t('rehber_continue'),
      onPrimary: widget.flow.canContinue ? widget.onContinue : null,
      primaryBusy: widget.busy,
    );
  }
}
