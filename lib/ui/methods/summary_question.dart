import 'package:flutter/material.dart';

import '../../models/free_space_installation_plan.dart';
import '../../models/manual_installation_plan.dart';
import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_selection.dart';
import '../../models/gpt_disk_snapshot.dart';
import '../../state/installer_state.dart';
import '../../widgets/replace_partition_picker.dart';
import '../../widgets/shrink_partition_picker.dart';
import '../controls/morph_checkbox.dart';
import '../disk/disk_layout.dart';
import '../disk/layout_marks.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/summary_view.dart';
import '../format.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';

/// "Özet": what the plan will do, the one tick it needs, and the destructive
/// button. The only place the disk step confirms a plan.
///
/// The erase tick lives here (it is gone when the Summary is left or shows
/// another [view]); the backup and replace ticks stay in their flows. The
/// button works only with the tick given, on a disk that is not the live
/// medium, while nothing is being confirmed and [onAction] is set.
class SummaryQuestion extends StatefulWidget {
  const SummaryQuestion({
    super.key,
    required this.flow,
    required this.view,
    required this.onBack,
    required this.state,
    this.answers = const [],
    this.onAction,
    this.changed = false,
    this.diskGone = false,
  });

  final DiskFlowController flow;

  /// What the Summary shows; a new object clears the erase tick.
  final SummaryView view;
  final VoidCallback? onBack;
  final InstallerState state;
  final List<RehberAnswer> answers;

  /// Confirms [view]; null while that is not possible.
  final VoidCallback? onAction;

  /// The disk changed since the user last saw a Summary: say so.
  final bool changed;

  /// The disk is gone or still not what the Summary showed: say to go back
  /// to the disk question (in place of the [changed] note).
  final bool diskGone;

  @override
  State<SummaryQuestion> createState() => _SummaryQuestionState();
}

class _SummaryQuestionState extends State<SummaryQuestion> {
  bool _erase = false;

  DiskFlowController get _flow => widget.flow;
  SummaryView get _view => widget.view;
  InstallerState get _state => widget.state;

  @override
  void didUpdateWidget(SummaryQuestion old) {
    super.didUpdateWidget(old);
    // A tick never carries to another Summary.
    if (!identical(old.view, widget.view)) _erase = false;
  }

  ShrinkSelection? get _shrink {
    final selection = _flow.shrink;
    return selection != null && identical(selection.plan, _view.planRef)
        ? selection
        : null;
  }

  ReplaceSelection? get _replace {
    final selection = _flow.replace;
    return selection != null && identical(selection.plan, _view.planRef)
        ? selection
        : null;
  }

  bool get _ticked => switch (_view.tick) {
    null => true,
    SummaryTick.erase => _erase,
    SummaryTick.backup => _shrink?.acknowledged ?? false,
    SummaryTick.replace =>
      (_replace?.acknowledged ?? false) && !replaceFedoraTaken(_replace!.plan),
  };

  bool get _canAct =>
      widget.onAction != null &&
      !_view.liveBlocked &&
      !_flow.isConfirming &&
      _ticked;

  /// Checked again when it runs: a second tap or a held Enter queued before
  /// the button was rebuilt does nothing.
  void _act() {
    if (!_canAct) return;
    widget.onAction!();
  }

  static Color _toneColor(SummaryTone tone) => switch (tone) {
    SummaryTone.erase => RoColors.danger,
    SummaryTone.ro => RoColors.accentSoft,
    SummaryTone.keep => RoColors.ok,
    SummaryTone.info => RoColors.muted,
  };

  bool get _rtl => Directionality.of(context) == TextDirection.rtl;
  String _ltr(String text) => isolateLtr(text, rtl: _rtl);

  Widget _line(SummaryLine line, bool compact) => Padding(
    padding: EdgeInsets.only(top: compact ? 3 : 5),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: _toneColor(line.tone),
              shape: BoxShape.circle,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            _ltr(line.text),
            style: TextStyle(
              fontSize: 13.5,
              height: 1.35,
              // A manual plan's deletes, formats and shrinks read red.
              color: line.tone == SummaryTone.info
                  ? RoColors.muted
                  : line.tone == SummaryTone.erase &&
                        _view.planRef is ManualV2Selection
                  ? RoColors.danger
                  : RoColors.text,
            ),
          ),
        ),
      ],
    ),
  );

  Widget? _tick() {
    final enabled = !_flow.isConfirming;
    switch (_view.tick) {
      case null:
        return null;
      case SummaryTick.erase:
        return RoMorphCheckbox(
          key: const ValueKey('summary-erase-check'),
          value: _erase,
          enabled: enabled,
          label: _ltr(
            _state.t(
              _view.planRef is ManualV2Selection
                  ? 'm2_erase_check'
                  : _view.method == 'manual'
                  ? 'summary_erase_check_manual'
                  : 'summary_erase_check',
            ),
          ),
          onChanged: (value) => setState(() => _erase = value),
        );
      case SummaryTick.backup:
        final selection = _shrink;
        if (selection == null) return null;
        return RoMorphCheckbox(
          key: const ValueKey('shrink-backup-check'),
          value: selection.acknowledged,
          enabled: enabled,
          label: _ltr(
            _state.t('shrink_backup_check', {
              'label': shrinkLabel(selection.candidate),
            }),
          ),
          onChanged: _flow.shrinkFlow.acknowledge,
        );
      case SummaryTick.replace:
        final selection = _replace;
        if (selection == null) return null;
        final taken = replaceFedoraTaken(selection.plan);
        return RoMorphCheckbox(
          key: const ValueKey('replace-confirm-check'),
          value: selection.acknowledged && !taken,
          enabled: enabled && !taken,
          label: _ltr(
            _state.t('replace_confirm_check', {
              'label': replaceLabel(selection.candidate),
              'size': replaceSize(selection.candidate.sizeBytes),
            }),
          ),
          onChanged: _flow.replaceFlow.acknowledge,
        );
    }
  }

  Widget _body(bool compact) {
    final view = _view;
    const red = TextStyle(fontSize: 14, height: 1.4, color: RoColors.danger);
    final tick = view.liveBlocked ? null : _tick();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (view.liveBlocked)
          Container(
            key: const ValueKey('summary-live'),
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: RoColors.danger.withValues(alpha: .12),
              border: Border.all(color: RoColors.danger),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(_state.t('disk_live_target_body'), style: red),
          ),
        if (widget.changed || widget.diskGone)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _state.t(
                widget.diskGone
                    ? 'summary_disk_gone_note'
                    : 'summary_changed_note',
              ),
              key: const ValueKey('summary-changed-note'),
              style: const TextStyle(
                fontSize: 14,
                height: 1.4,
                fontWeight: FontWeight.w600,
                color: RoColors.warn,
              ),
            ),
          ),
        if (view.intro != null)
          Text(
            _ltr(view.intro!),
            key: const ValueKey('summary-intro'),
            style: const TextStyle(
              fontSize: 14,
              height: 1.4,
              color: RoColors.text,
            ),
          ),
        for (final line in view.lines) _line(line, compact),
        if (view.erased.isNotEmpty)
          Padding(
            key: const ValueKey('summary-erased'),
            padding: EdgeInsets.only(top: compact ? 6 : 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _state.t('systems_erased'),
                  style: red.copyWith(fontWeight: FontWeight.w700),
                ),
                for (final system in view.erased)
                  Text(_ltr(system.label), style: red),
              ],
            ),
          ),
        if (tick != null) ...[SizedBox(height: compact ? 8 : 14), tick],
      ],
    );
  }

  ({
    PaintedLayout? painted,
    int bytes,
    String caption,
    List<LegendEntry> legend,
  })
  _ring() {
    final view = _view;
    final erase = _state.t('legend_erase');
    final ro = _state.t('legend_ro');
    switch (view.method) {
      case 'full':
        final disk = _state.selectedDisk;
        final entry = disk.isEmpty ? null : _flow.layoutOf(disk);
        final layout = entry?.status == LayoutStatus.ready
            ? entry!.layout
            : null;
        final bytes = view.diskBytes ?? layout?.sizeBytes ?? 0;
        return (
          painted: layout == null || layout.slices.isEmpty
              ? null
              : paintLayout(layout, [
                  LayoutMark(
                    startSector: layout.slices.first.startSector,
                    endSector: layout.slices.last.endSector,
                    color: RoColors.danger,
                    emphasized: true,
                    hatched: true,
                  ),
                ]),
          bytes: bytes,
          caption: _state.t('ring_center_erase'),
          legend: [(color: RoColors.danger, name: erase, bytes: bytes)],
        );
      case 'free_space':
        final plan = view.planRef! as FreeSpaceInstallationPlan;
        final e = plan.selectedExtent;
        final bytes =
            (e.endSector - e.startSector + 1) *
            plan.snapshot.logicalSectorBytes;
        return (
          painted: paintLayout(DiskLayout.fromSnapshot(plan.snapshot), [
            LayoutMark(
              startSector: e.startSector,
              endSector: e.endSector,
              color: RoColors.accent,
              emphasized: true,
            ),
          ]),
          bytes: bytes,
          caption: ro,
          legend: [(color: RoColors.accent, name: ro, bytes: bytes)],
        );
      case 'manual' when view.planRef is ManualV2Selection:
        final plan = (view.planRef! as ManualV2Selection).plan;
        final snapshot = plan.snapshot;
        final sector = snapshot.logicalSectorBytes;
        int size(int a, int b) => (b - a + 1) * sector;
        var erased = 0;
        // What Ro-ASD occupies: new and formatted partitions, each sector once
        // (a deleted partition and the new one in its place do not add up).
        final roRanges = <(int, int)>[];
        final marks = <LayoutMark>[];
        if (snapshot is! GptDiskSnapshot || plan.newTable) {
          erased = snapshot.device.size;
        } else {
          for (final p in plan.removed) {
            erased += size(p.startSector, p.endSector);
            marks.add(
              LayoutMark(
                startSector: p.startSector,
                endSector: p.endSector,
                color: RoColors.danger,
                emphasized: true,
                hatched: true,
              ),
            );
          }
        }
        if (!plan.newTable || snapshot is GptDiskSnapshot) {
          for (final p in plan.partitions) {
            final bytes = size(p.startSector, p.endSector);
            if (p.operation == ManualV2Kind.create) {
              roRanges.add((p.startSector, p.endSector));
              marks.add(
                LayoutMark(
                  startSector: p.startSector,
                  endSector: p.endSector,
                  color: RoColors.accent,
                  emphasized: true,
                ),
              );
            } else if (p.operation == ManualV2Kind.format) {
              erased += bytes;
              roRanges.add((p.startSector, p.endSector));
              marks.add(
                LayoutMark(
                  startSector: p.startSector,
                  endSector: p.endSector,
                  color: RoColors.danger,
                  emphasized: true,
                  hatched: true,
                ),
              );
            }
          }
        }
        roRanges.sort((a, b) => a.$1.compareTo(b.$1));
        var occupied = 0, reached = -1;
        for (final (a, b) in roRanges) {
          final from = a > reached ? a : reached + 1;
          if (b >= from) occupied += (b - from + 1) * sector;
          if (b > reached) reached = b;
        }
        return (
          painted: snapshot is GptDiskSnapshot && !plan.newTable
              ? paintLayout(DiskLayout.fromSnapshot(snapshot), marks)
              : null,
          bytes: occupied,
          caption: ro,
          legend: [
            if (erased > 0)
              (color: RoColors.danger, name: erase, bytes: erased),
            if (occupied > 0)
              (color: RoColors.accent, name: ro, bytes: occupied),
          ],
        );
      case 'manual':
        final plan = view.planRef! as ManualInstallationPlan;
        final sector = plan.snapshot.logicalSectorBytes;
        int size(ManualPartitionBinding p) =>
            (p.endSector - p.startSector + 1) * sector;
        var made = 0, erased = 0;
        final marks = <LayoutMark>[];
        for (final part in plan.parts) {
          if (part.isNew) {
            made += size(part);
            marks.add(
              LayoutMark(
                startSector: part.startSector,
                endSector: part.endSector,
                color: RoColors.accent,
                emphasized: true,
              ),
            );
          } else if (part.formatOnInstall) {
            erased += size(part);
            marks.add(
              LayoutMark(
                startSector: part.startSector,
                endSector: part.endSector,
                color: RoColors.danger,
                emphasized: true,
                hatched: true,
              ),
            );
          }
        }
        return (
          painted: paintLayout(DiskLayout.fromSnapshot(plan.snapshot), marks),
          // All Ro-ASD roles, as the legend sums them (new + formatted).
          bytes: made + erased,
          caption: ro,
          legend: [
            if (erased > 0)
              (color: RoColors.danger, name: erase, bytes: erased),
            if (made > 0) (color: RoColors.accent, name: ro, bytes: made),
          ],
        );
      case 'replace':
        final selection = _replace;
        if (selection == null) break;
        final layout = DiskLayout.fromSnapshot(selection.plan.snapshot);
        final slice = _sliceOf(layout, selection.candidate.number);
        final bytes = selection.candidate.sizeBytes;
        return (
          painted: paintLayout(layout, [
            if (slice != null)
              LayoutMark(
                startSector: slice.startSector,
                endSector: slice.endSector,
                color: RoColors.danger,
                emphasized: true,
                hatched: true,
              ),
          ]),
          bytes: bytes,
          caption: _state.t('ring_center_erase'),
          legend: [(color: RoColors.danger, name: erase, bytes: bytes)],
        );
      case 'shrink':
        final selection = _shrink;
        if (selection == null) break;
        final layout = DiskLayout.fromSnapshot(selection.plan.snapshot);
        final slice = _sliceOf(layout, selection.candidate.number);
        final bytes = selection.roBytes;
        return (
          painted: paintLayout(layout, [
            if (slice != null)
              LayoutMark(
                startSector: slice.endSector + 1 - bytes ~/ layout.sectorBytes,
                endSector: slice.endSector,
                color: RoColors.accent,
                emphasized: true,
              ),
          ]),
          bytes: bytes,
          caption: _state.t('ring_center_ro'),
          legend: [(color: RoColors.accent, name: ro, bytes: bytes)],
        );
    }
    return (painted: null, bytes: 0, caption: '', legend: const []);
  }

  static LayoutSlice? _sliceOf(DiskLayout layout, int number) {
    for (final slice in layout.slices) {
      if (slice.partitionNumber == number) return slice;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final view = _view;
    final ring = _ring();
    final confirming = _flow.isConfirming;
    return RehberScaffold(
      answers: widget.answers,
      title: _state.t('summary_q_title'),
      body: Builder(
        builder: (context) => _body(RehberDensity.compactOf(context)),
      ),
      ring: RoRing(
        diameter: 420,
        segments:
            ring.painted?.segments ?? const [RingSegment(1, RoColors.surface)],
        center: ring.bytes > 0
            ? ringCenter(formatGb(ring.bytes), ring.caption)
            : null,
      ),
      underRing: underRingBlock(
        width: 440,
        children: [
          if (ring.legend.isNotEmpty) LayoutLegend(entries: ring.legend),
          const SizedBox(height: 8),
          Text(
            _state.t('summary_nothing_written'),
            key: const ValueKey('summary-nothing-written'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 13,
              height: 1.35,
              color: RoColors.muted,
            ),
          ),
        ],
      ),
      underRingHeight: 110,
      underRingWidth: 440,
      compactBelow: 700,
      backLabel: _state.t('rehber_back'),
      onBack: confirming ? null : widget.onBack,
      backKey: const ValueKey('summary-back'),
      backAutofocus: true,
      primaryLabel: _state.t(view.actionKey),
      primaryKey: const ValueKey('summary-action'),
      primaryDanger: view.destructive,
      onPrimary: _canAct ? _act : null,
      primaryBusy: confirming,
    );
  }
}
