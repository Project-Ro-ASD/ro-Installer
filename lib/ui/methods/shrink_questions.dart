import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/shrink_candidate.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../../widgets/helper_error_text.dart';
import '../../widgets/replace_partition_picker.dart' show replaceSize;
import '../../widgets/shrink_partition_picker.dart';
import '../controls/morph_checkbox.dart';
import '../disk/disk_layout.dart';
import '../disk/layout_marks.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/shrink_flow.dart';
import '../format.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';

const _gibibyte = 1024 * 1024 * 1024;

/// [bytes] rounded to the nearest whole GiB, then kept inside the candidate's
/// bounds (which are MiB-aligned but rarely whole GiB). A resumable
/// candidate has one size.
@visibleForTesting
int snapRoBytes(ShrinkCandidate candidate, int bytes) =>
    clampRoBytes(candidate, (bytes + _gibibyte ~/ 2) ~/ _gibibyte * _gibibyte);

/// The Ro-ASD size [deltaGiB] whole-GiB stops from [current]: the first step
/// from a value between two stops goes to the adjacent whole GiB, and the
/// result stays inside the candidate's bounds (so up from `min` reaches the
/// next whole GiB and down from `max` the one below it).
@visibleForTesting
int stepRoBytes(ShrinkCandidate candidate, int current, int deltaGiB) {
  if (deltaGiB == 0 || candidate.resumable) {
    return clampRoBytes(candidate, current);
  }
  final stop = deltaGiB > 0
      ? current ~/ _gibibyte + 1
      : (current + _gibibyte - 1) ~/ _gibibyte - 1;
  final target = stop + (deltaGiB > 0 ? deltaGiB - 1 : deltaGiB + 1);
  return clampRoBytes(candidate, target * _gibibyte);
}

/// The ticked plan must be the one the state currently holds.
ShrinkSelection? _heldSelection(DiskFlowController flow) {
  final selection = flow.shrink;
  return selection != null &&
          identical(selection.plan, flow.state.selectedShrinkPlan)
      ? selection
      : null;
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

LayoutSlice? _sliceOf(DiskLayout layout, int number) {
  for (final slice in layout.slices) {
    if (slice.partitionNumber == number) return slice;
  }
  return null;
}

/// The disk as the shrink scan read it (the rows come from that read); the
/// cached layout only until there is one.
DiskLayout? _layoutOf(DiskFlowController flow) {
  final shrink = flow.shrinkFlow;
  final snapshot = shrink.candidates == null ? null : shrink.snapshot;
  if (snapshot != null) return DiskLayout.fromSnapshot(snapshot);
  final disk = flow.state.selectedDisk;
  final entry = disk.isEmpty ? null : flow.layoutOf(disk);
  return entry?.status == LayoutStatus.ready ? entry!.layout : null;
}

/// "Hangi bölüm küçülsün?": one answer per partition of the disk, the ones
/// that cannot be shrunk greyed with their reason; the ring's slices pick too.
class ShrinkPartitionQuestionView extends StatefulWidget {
  const ShrinkPartitionQuestionView({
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

  /// To the size question.
  final VoidCallback onContinue;
  final VoidCallback? onBack;
  final bool busy;

  @override
  State<ShrinkPartitionQuestionView> createState() =>
      _ShrinkPartitionQuestionViewState();
}

class _ShrinkPartitionQuestionViewState
    extends State<ShrinkPartitionQuestionView> {
  // Why the partition tapped on the ring cannot be shrunk; gone on the next
  // tap.
  String? _why;

  ShrinkFlow get _shrink => widget.flow.shrinkFlow;
  InstallerState get _state => widget.state;
  bool get _enabled =>
      !widget.flow.isConfirming && !widget.busy && !_shrink.validating;

  String _reason(ShrinkCandidate candidate) =>
      _state.t(shrinkReasonKey(candidate));

  void _pick(ShrinkCandidate candidate) {
    if (_why != null) setState(() => _why = null);
    _shrink.pick(candidate);
  }

  Widget _option(ShrinkCandidate candidate) {
    final name = candidate.system?.name ?? candidate.label;
    final used = candidate.usedBytes == null
        ? _state.t('replace_used_unreadable')
        : _state.t('shrink_used', {'used': replaceSize(candidate.usedBytes!)});
    final detail = [
      ?shrinkFileSystemLabel(candidate),
      replaceSize(candidate.sizeBytes),
      used,
    ].join(' · ');
    return RehberOption(
      key: ValueKey('shrink-row-${candidate.number}'),
      leading: Icon(
        candidate.selectable ? Icons.content_cut_rounded : Icons.block_rounded,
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
              key: ValueKey('shrink-reason-${candidate.number}'),
              style: const TextStyle(
                fontSize: 13,
                height: 1.35,
                color: RoColors.muted,
              ),
            ),
      selected: _shrink.picked?.number == candidate.number,
      onTap: candidate.selectable && _enabled ? () => _pick(candidate) : null,
    );
  }

  Widget _body(ShrinkCandidates? candidates) {
    if (candidates == null) return const SizedBox.shrink();
    if (candidates.espReason != null) {
      return Text(
        _state.t('shrink_reason_two_esps'),
        key: const ValueKey('shrink-esp-two'),
        style: const TextStyle(fontSize: 14, color: RoColors.danger),
      );
    }
    return RehberStagger(
      children: [for (final c in candidates.candidates) _option(c)],
    );
  }

  @override
  Widget build(BuildContext context) {
    final candidates = _shrink.candidates;
    final picked = candidates == null ? null : _shrink.picked;
    final layout = _layoutOf(widget.flow);
    final slice = layout == null || picked == null
        ? null
        : _sliceOf(layout, picked.number);
    final painted = layout == null
        ? null
        : paintLayout(layout, [
            if (slice != null)
              LayoutMark(
                startSector: slice.startSector,
                endSector: slice.endSector,
                color: RoColors.accent,
                emphasized: true,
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
        _pick(candidate);
      }
    }

    final ring = RoRing(
      diameter: 420,
      segments: painted?.segments ?? const [RingSegment(1, RoColors.surface)],
      onSegmentTap: pickable ? tap : null,
      center: picked == null
          ? null
          : ringCenter(formatGb(picked.sizeBytes), shrinkLabel(picked)),
    );

    final why = _why;
    // Natural size, no outer scaling: the reason a slice cannot be used says
    // what to do. Only the legend fits itself to the ring's width.
    final under = layout == null
        ? null
        : underRingBlock(
            width: 440,
            children: [
              LayoutLegend(entries: layoutLegend(_state, layout)),
              if (pickable) ...[
                const SizedBox(height: 8),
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
      title: _state.t('shrink_q_title'),
      subtitle: _state.t('shrink_guide'),
      body: _body(candidates),
      ring: ring,
      underRing: under,
      underRingHeight: 150,
      underRingWidth: 440,
      backLabel: _state.t('rehber_back'),
      onBack: widget.onBack,
      primaryLabel: _state.t('rehber_continue'),
      onPrimary: picked != null && _enabled ? widget.onContinue : null,
      primaryBusy: widget.busy,
    );
  }
}

/// "Ro-ASD'ye ne kadar yer ayıralım?": three presets, a slider and the ring's
/// dial (the Ro-ASD part is the tail of the partition); Devam asks the helper
/// for the plan of that size, then shows what will happen and the backup tick.
class ShrinkSizeQuestionView extends StatefulWidget {
  const ShrinkSizeQuestionView({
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

  /// Null while the plan is not ticked; confirms the plan.
  final VoidCallback? onContinue;
  final VoidCallback? onBack;
  final bool busy;

  @override
  State<ShrinkSizeQuestionView> createState() => _ShrinkSizeQuestionViewState();
}

class _ShrinkSizeQuestionViewState extends State<ShrinkSizeQuestionView> {
  HelperException? _error;
  // While the knob is dragged: the size it points at, committed on release.
  bool _dragging = false;
  int? _preview;

  ShrinkFlow get _shrink => widget.flow.shrinkFlow;
  InstallerState get _state => widget.state;
  bool get _enabled =>
      !widget.flow.isConfirming && !widget.busy && !_shrink.validating;

  void _set(int bytes) {
    if (_error != null) setState(() => _error = null);
    _shrink.setSize(bytes);
  }

  Future<void> _plan() async {
    setState(() => _error = null);
    final error = await _shrink.plan();
    if (mounted && error != null) setState(() => _error = error);
  }

  Widget _presets(ShrinkCandidate candidate, int ro, bool fixed) {
    final values = [
      ('min', candidate.roMinBytes!, 'size_min'),
      (
        'default',
        clampRoBytes(candidate, candidate.roDefaultBytes!),
        'size_default',
      ),
      ('max', candidate.roMaxBytes!, 'size_max'),
    ];
    return Row(
      children: [
        for (var i = 0; i < values.length; i++) ...[
          if (i > 0) const SizedBox(width: 10),
          Expanded(
            child: _Preset(
              key: ValueKey('shrink-preset-${values[i].$1}'),
              size: formatGb(values[i].$2),
              label: _state.t(values[i].$3),
              selected: ro == values[i].$2,
              onTap: fixed || !_enabled ? null : () => _set(values[i].$2),
            ),
          ),
        ],
      ],
    );
  }

  Widget _slider(ShrinkCandidate candidate, int ro, bool fixed) {
    final min = candidate.roMinBytes!, max = candidate.roMaxBytes!;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: RoColors.accent,
        inactiveTrackColor: RoColors.raised,
        thumbColor: RoColors.accentSoft,
        disabledActiveTrackColor: RoColors.faint,
        disabledInactiveTrackColor: RoColors.surface,
        disabledThumbColor: RoColors.faint,
      ),
      child: Semantics(
        label: _state.t('size_slider_label'),
        child: Slider(
          key: const ValueKey('shrink-slider'),
          min: min.toDouble(),
          max: fixed ? min + 1.0 : max.toDouble(),
          value: ro.clamp(min, fixed ? min + 1 : max).toDouble(),
          onChanged: fixed || !_enabled
              ? null
              : (v) => _set(snapRoBytes(candidate, v.round())),
        ),
      ),
    );
  }

  Widget _controls(
    ShrinkCandidate candidate,
    int ro,
    ShrinkSelection? selection,
    bool compact,
  ) {
    final fixed =
        candidate.resumable || candidate.roMinBytes! >= candidate.roMaxBytes!;
    final keep = selection?.plan.shrunk.targetBytes ?? candidate.sizeBytes - ro;
    return Column(
      key: const ValueKey('shrink-controls'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _presets(candidate, ro, fixed),
        SizedBox(height: compact ? 2 : 8),
        _slider(candidate, ro, fixed),
        _lines([
          _state.t('shrink_ro_size', {'size': replaceSize(ro)}),
          _state.t('shrink_keep_size', {
            'label': shrinkLabel(candidate),
            'size': replaceSize(keep),
          }),
        ], compact: compact),
        if (candidate.resumable)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _lines(
              [_state.t('shrink_resume_note')],
              color: RoColors.warn,
              compact: compact,
            ),
          ),
      ],
    );
  }

  /// The backup tick, for the plan the helper made.
  Widget _tick(ShrinkSelection selection, bool compact) => Column(
    key: const ValueKey('shrink-summary'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SizedBox(height: compact ? 6 : 14),
      RoMorphCheckbox(
        key: const ValueKey('shrink-backup-check'),
        value: selection.acknowledged,
        enabled: _enabled,
        label: _state.t('shrink_backup_check', {
          'label': shrinkLabel(selection.candidate),
        }),
        onChanged: _shrink.acknowledge,
      ),
    ],
  );

  /// What the plan will do (under the ring, where the room is).
  Widget _plan_(ShrinkSelection selection) {
    final notes = shrinkNoteLines(_state, selection)
      ..remove(_state.t('shrink_resume_note'));
    return Column(
      key: const ValueKey('shrink-plan'),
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
        _lines(shrinkLayoutLines(_state, selection.plan), compact: true),
        if (notes.isNotEmpty) ...[
          const SizedBox(height: 6),
          _lines(notes, color: RoColors.warn, compact: true),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final candidate = _shrink.picked;
    final selection = _heldSelection(widget.flow);
    if (candidate == null || !candidate.selectable) {
      return RehberScaffold(
        answers: widget.answers,
        title: _state.t('size_q_title'),
        body: const SizedBox.shrink(),
        ring: const RoRing(
          diameter: 420,
          segments: [RingSegment(1, RoColors.surface)],
        ),
        backLabel: _state.t('rehber_back'),
        onBack: widget.onBack,
        primaryLabel: _state.t('rehber_continue'),
        onPrimary: null,
      );
    }
    final ro = _preview ?? _shrink.roBytes;
    final fixed =
        candidate.resumable || candidate.roMinBytes! >= candidate.roMaxBytes!;
    final layout = _layoutOf(widget.flow);
    final slice = layout == null ? null : _sliceOf(layout, candidate.number);
    final sector = layout?.sectorBytes ?? 512;
    int boundaryFor(int bytes) => slice!.endSector + 1 - bytes ~/ sector;
    final painted = layout == null || slice == null
        ? null
        : paintLayout(layout, [
            LayoutMark(
              startSector: boundaryFor(ro),
              endSector: slice.endSector,
              color: RoColors.accent,
              emphasized: true,
            ),
          ]);

    RingDial? dial;
    if (painted != null && !fixed) {
      int fromFraction(double f) => snapRoBytes(
        candidate,
        (slice!.endSector + 1 - painted.sectorAtFraction(f)) * sector,
      );
      dial = RingDial(
        fraction: painted.fractionAtSector(boundaryFor(ro)),
        onFraction: (f) {
          if (!_enabled) return;
          final next = fromFraction(f);
          if (_dragging) {
            if (next != _preview) setState(() => _preview = next);
          } else {
            _set(next);
          }
        },
        onStep: (direction, {bool big = false}) {
          if (!_enabled) return;
          _set(
            stepRoBytes(candidate, _shrink.roBytes, direction * (big ? 10 : 1)),
          );
        },
        onDragStart: () => _dragging = true,
        onDragEnd: () {
          final next = _preview;
          setState(() {
            _dragging = false;
            _preview = null;
          });
          if (next != null && next != _shrink.roBytes) _set(next);
        },
        semanticLabel: _state.t('size_dial_label'),
        semanticValue: formatGb(ro),
        semanticIncreasedValue: formatGb(stepRoBytes(candidate, ro, 1)),
        semanticDecreasedValue: formatGb(stepRoBytes(candidate, ro, -1)),
      );
    }

    final ring = RoRing(
      diameter: 420,
      segments: painted?.segments ?? const [RingSegment(1, RoColors.surface)],
      center: ringCenter(formatGb(ro), _state.t('ring_center_ro')),
      dial: dial,
    );

    // Natural size, no outer scaling: the notes say what happens to the
    // other partitions. Only the legend fits itself to the ring's width.
    final under = painted == null
        ? null
        : underRingBlock(
            width: 440,
            children: [
              if (selection != null)
                _plan_(selection)
              else ...[
                LayoutLegend(
                  entries: [
                    (
                      color: RoColors.accent,
                      name: _state.t('legend_ro'),
                      bytes: ro,
                    ),
                  ],
                ),
                if (dial != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _state.t('ring_hint_drag'),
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
            ],
          );

    final error = _error;
    final canPlan =
        selection == null && _enabled && widget.flow.systemsFingerprint != null;
    return RehberScaffold(
      answers: widget.answers,
      title: _state.t('size_q_title'),
      // The guide has done its job once there is a plan: the room goes to
      // what will happen (1280x720 shows no scrollbar).
      subtitle: selection == null
          ? _state.t('size_q_sub', {
              'label': shrinkLabel(candidate),
              'size': formatGb(candidate.sizeBytes),
            })
          : null,
      body: Builder(
        builder: (context) {
          final compact = RehberDensity.compactOf(context);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _controls(candidate, ro, selection, compact),
              if (selection != null) _tick(selection, compact),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    helperErrorText(_state, error),
                    key: const ValueKey('shrink-error'),
                    style: const TextStyle(
                      fontSize: 14,
                      color: RoColors.danger,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
      ring: ring,
      underRing: under,
      underRingHeight: 250,
      underRingWidth: 440,
      compactBelow: 700,
      backLabel: _state.t('rehber_back'),
      onBack: widget.onBack,
      primaryLabel: _state.t('rehber_continue'),
      onPrimary: selection == null
          ? (canPlan ? _plan : null)
          : (widget.flow.canContinue ? widget.onContinue : null),
      primaryBusy: widget.busy || _shrink.validating,
    );
  }
}

/// One preset: the size big over its name; the whole tile is the target.
class _Preset extends StatefulWidget {
  const _Preset({
    super.key,
    required this.size,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String size, label;
  final bool selected;

  /// Null: disabled.
  final VoidCallback? onTap;

  @override
  State<_Preset> createState() => _PresetState();
}

class _PresetState extends State<_Preset> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final selected = widget.selected;
    final compact = RehberDensity.compactOf(context);
    Widget text = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            widget.size,
            style: const TextStyle(
              fontSize: 26,
              fontWeight: FontWeight.w800,
              color: RoColors.text,
            ),
          ),
        ),
        Text(
          widget.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13, color: RoColors.muted),
        ),
      ],
    );
    if (!enabled) text = Opacity(opacity: .42, child: text);
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      enabled: enabled,
      label: '${widget.size}, ${widget.label}',
      onTap: widget.onTap,
      child: ExcludeSemantics(
        child: Focus(
          canRequestFocus: enabled,
          skipTraversal: !enabled,
          onFocusChange: (f) => setState(() => _focused = f),
          // Space picks; Enter is left alone for the primary action.
          onKeyEvent: (_, event) {
            if (enabled &&
                event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.space) {
              widget.onTap!();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                padding: EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: compact ? 8 : 14,
                ),
                decoration: BoxDecoration(
                  color: selected
                      ? RoColors.raised
                      : (_hovered && enabled
                            ? const Color(0xFF1D1C27)
                            : RoColors.surface),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    width: 1.5,
                    color: selected
                        ? RoColors.accent
                        : (_focused
                              ? RoColors.accent2
                              : const Color(0x00000000)),
                  ),
                ),
                child: text,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
