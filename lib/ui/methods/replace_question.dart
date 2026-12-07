import 'package:flutter/material.dart';

import '../../models/replace_candidate.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../../widgets/helper_error_text.dart';
import '../../widgets/replace_partition_picker.dart';
import '../controls/morph_checkbox.dart';
import '../disk/disk_layout.dart';
import '../disk/layout_marks.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/replace_flow.dart';
import '../format.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';

/// "Hangi bölümün yerine kurulsun?": one answer per partition of the disk,
/// the ones that cannot be replaced greyed with their reason, and (once the
/// helper has made a plan) what will happen and the "I understand" tick.
class ReplaceQuestionView extends StatefulWidget {
  const ReplaceQuestionView({
    super.key,
    required this.flow,
    required this.state,
    required this.answers,
    required this.onContinue,
    required this.onBack,
    required this.busy,
  });

  final DiskFlowController flow;
  final InstallerState state;
  final List<RehberAnswer> answers;

  /// Null while Devam is not possible.
  final VoidCallback? onContinue;
  final VoidCallback? onBack;
  final bool busy;

  @override
  State<ReplaceQuestionView> createState() => _ReplaceQuestionViewState();
}

class _ReplaceQuestionViewState extends State<ReplaceQuestionView> {
  // Why the partition the user tapped on the ring cannot be replaced; gone
  // on the next tap.
  String? _why;
  HelperException? _error;

  ReplaceFlow get _replace => widget.flow.replaceFlow;
  InstallerState get _state => widget.state;
  bool get _enabled => !widget.flow.isConfirming && !widget.busy;

  /// The ticked plan must be the one the state currently holds.
  ReplaceSelection? get _selection {
    final selection = widget.flow.replace;
    return selection != null &&
            identical(selection.plan, _state.selectedReplacePlan)
        ? selection
        : null;
  }

  Future<void> _choose(ReplaceCandidate candidate) async {
    setState(() {
      _why = null;
      _error = null;
    });
    final error = await _replace.choose(candidate);
    if (mounted && error != null) setState(() => _error = error);
  }

  String _reason(ReplaceCandidate candidate) =>
      _state.t('replace_reason_${candidate.reason!.wire}');

  Widget _option(ReplaceCandidate candidate, ReplaceSelection? selection) {
    final chosen = selection?.candidate.number == candidate.number;
    final name = candidate.system?.name ?? candidate.label;
    final used = candidate.usedBytes == null
        ? _state.t('replace_used_unreadable')
        : _state.t('replace_used', {'used': replaceSize(candidate.usedBytes!)});
    final detail = [
      if (candidate.fileSystem != null) candidate.fileSystem!,
      replaceSize(candidate.sizeBytes),
      used,
    ].join(' · ');
    final validating = _replace.validating == candidate.number;
    return RehberOption(
      key: ValueKey('replace-row-${candidate.number}'),
      leading: validating
          ? const SizedBox.square(
              dimension: 24,
              child: Padding(
                padding: EdgeInsets.all(3),
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : Icon(
              candidate.selectable
                  ? Icons.pie_chart_outline_rounded
                  : Icons.block_rounded,
              size: 24,
              color: RoColors.accentSoft,
            ),
      title: name == null
          ? '#${candidate.number}'
          : '#${candidate.number} · $name',
      subtitle: detail,
      footer: candidate.reason == null
          ? null
          : Text(
              _reason(candidate),
              key: ValueKey('replace-reason-${candidate.number}'),
              style: const TextStyle(
                fontSize: 13,
                height: 1.35,
                color: RoColors.muted,
              ),
            ),
      selected: chosen,
      onTap: candidate.selectable && _enabled ? () => _choose(candidate) : null,
    );
  }

  Widget _lines(
    List<String> items, {
    Color color = RoColors.muted,
    bool compact = false,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final line in items)
        Padding(
          padding: EdgeInsets.only(top: compact ? 1 : 2),
          child: Text(
            line,
            style: TextStyle(fontSize: 13, height: 1.35, color: color),
          ),
        ),
    ],
  );

  /// At most three lines of a list, then "and N more" (the approval dialog
  /// names every one).
  List<String> _listed(List<String> lines) => lines.length <= 3
      ? lines
      : [
          ...lines.take(3),
          _state.t('list_more', {'count': '${lines.length - 3}'}),
        ];

  /// What the helper's plan will do to the partition and its boot folders
  /// (under the ring, where the room is).
  Widget _plan(ReplaceSelection selection) {
    final plan = selection.plan;
    // The partition its /boot lives on (kept) and old Ro-ASD partitions.
    final notes = [
      // Windows' firmware entry stays after the partition is gone.
      if (selection.candidate.system?.kind == 'windows')
        _state.t('replace_windows_firmware_note'),
      ...replaceNoteLines(_state, selection),
    ];
    return Column(
      key: const ValueKey('replace-plan'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _state.t('replace_layout_title'),
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: RoColors.text,
          ),
        ),
        _lines(replaceLayoutLines(_state, plan), compact: true),
        if (plan.leftovers.isNotEmpty) ...[
          const SizedBox(height: 4),
          _lines(_listed(replaceLeftoverLines(_state, plan)), compact: true),
        ],
        if (notes.isNotEmpty) ...[
          const SizedBox(height: 4),
          _lines(notes, color: RoColors.warn, compact: true),
        ],
      ],
    );
  }

  Widget _summary(ReplaceSelection selection, bool compact) {
    final plan = selection.plan, candidate = selection.candidate;
    final taken = replaceFedoraTaken(plan);
    final warnings = replaceSystemWarnings(_state, candidate)
      ..remove(_state.t('replace_windows_firmware_note'));
    final gap = SizedBox(height: compact ? 2 : 10);
    return Column(
      key: const ValueKey('replace-summary'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(height: compact ? 2 : 14),
        if (warnings.isNotEmpty)
          _lines(warnings, color: RoColors.warn, compact: compact),
        if (taken) ...[
          gap,
          Text(
            _state.t('replace_fedora_taken'),
            key: const ValueKey('replace-fedora-taken'),
            style: const TextStyle(
              fontSize: 13,
              height: 1.35,
              color: RoColors.danger,
            ),
          ),
        ],
        gap,
        RoMorphCheckbox(
          key: const ValueKey('replace-confirm-check'),
          value: selection.acknowledged && !taken,
          enabled: _enabled && !taken,
          label: _state.t('replace_confirm_check', {
            'label': replaceLabel(candidate),
            'size': replaceSize(candidate.sizeBytes),
          }),
          onChanged: _replace.acknowledge,
        ),
      ],
    );
  }

  Widget _body(ReplaceCandidates? candidates, ReplaceSelection? selection) {
    final error = _error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (candidates != null)
          if (candidates.espReason != null)
            Text(
              _state.t('replace_esp_two'),
              key: const ValueKey('replace-esp-two'),
              style: const TextStyle(fontSize: 14, color: RoColors.danger),
            )
          else
            RehberStagger(
              children: [
                for (final candidate in candidates.candidates)
                  _option(candidate, selection),
              ],
            ),
        if (selection != null)
          Builder(
            builder: (context) =>
                _summary(selection, RehberDensity.compactOf(context)),
          ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              helperErrorText(_state, error),
              style: const TextStyle(fontSize: 14, color: RoColors.danger),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final flow = widget.flow;
    final candidates = _replace.candidates;
    final selection = _selection;
    // The disk as the scan read it (the rows come from that read); the
    // cached layout only until there is one.
    final snapshot = candidates == null ? null : _replace.snapshot;
    final disk = _state.selectedDisk;
    final entry = disk.isEmpty ? null : flow.layoutOf(disk);
    final layout = snapshot != null
        ? DiskLayout.fromSnapshot(snapshot)
        : entry?.status == LayoutStatus.ready
        ? entry!.layout
        : null;

    LayoutSlice? chosenSlice;
    if (layout != null && selection != null) {
      for (final slice in layout.slices) {
        if (slice.partitionNumber == selection.candidate.number) {
          chosenSlice = slice;
        }
      }
    }
    final painted = layout == null
        ? null
        : paintLayout(layout, [
            if (chosenSlice != null)
              LayoutMark(
                startSector: chosenSlice.startSector,
                endSector: chosenSlice.endSector,
                color: RoColors.danger,
                emphasized: true,
                hatched: true,
              ),
          ]);
    final pickable = painted != null && candidates?.espReason == null;

    void tap(int segment) {
      if (painted == null || layout == null || candidates == null) return;
      if (segment < 0 || segment >= painted.sliceOf.length) return;
      if (_why != null) setState(() => _why = null);
      final index = painted.sliceOf[segment];
      if (index == null) return;
      final number = layout.slices[index].partitionNumber;
      if (number == null) return;
      final candidate = candidates.candidate(number);
      if (candidate == null) return;
      if (!candidate.selectable) {
        setState(() => _why = _reason(candidate));
      } else if (_enabled) {
        _choose(candidate);
      }
    }

    final ring = RoRing(
      diameter: 420,
      segments: painted?.segments ?? const [RingSegment(1, RoColors.surface)],
      onSegmentTap: pickable ? tap : null,
      center: selection == null
          ? null
          : ringCenter(
              formatGb(selection.candidate.sizeBytes),
              _state.t('ring_center_erase'),
            ),
    );

    // Wider once there is a plan, so its lines do not wrap.
    final underWidth = selection == null ? 440.0 : 660.0;
    final why = _why;
    // Natural size, no outer scaling: the plan and the warnings name what is
    // erased or changed. Only the legend fits itself to the ring's width.
    final under = layout == null
        ? null
        : underRingBlock(
            width: underWidth,
            children: [
              LayoutLegend(
                entries: [
                  ...layoutLegend(_state, layout),
                  if (selection != null)
                    (
                      color: RoColors.danger,
                      name: _state.t('legend_erase'),
                      bytes: selection.candidate.sizeBytes,
                    ),
                ],
              ),
              if (selection != null) ...[
                const SizedBox(height: 6),
                _plan(selection),
              ],
              if (pickable && (why != null || selection == null)) ...[
                const SizedBox(height: 6),
                if (why != null)
                  Text(
                    why,
                    key: const ValueKey('ring-why'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      color: RoColors.warn,
                    ),
                  )
                else
                  Text(
                    _state.t('ring_hint_tap'),
                    key: const ValueKey('ring-hint'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      color: RoColors.muted,
                    ),
                  ),
              ],
            ],
          );

    return RehberScaffold(
      answers: widget.answers,
      title: _state.t('replace_q_title'),
      // The guide has done its job once a partition is chosen: the room goes
      // to what will happen to it (1280x720 shows no scrollbar).
      subtitle: selection == null ? _state.t('replace_guide') : null,
      body: _body(candidates, selection),
      ring: ring,
      underRing: under,
      underRingHeight: selection == null ? 150 : 320,
      underRingWidth: underWidth,
      compactBelow: 700,
      backLabel: _state.t('rehber_back'),
      onBack: widget.onBack,
      primaryLabel: _state.t('rehber_continue'),
      onPrimary: flow.canContinue ? widget.onContinue : null,
      primaryBusy: widget.busy,
    );
  }
}
