import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../screens/disk_selection_screen.dart';
import '../../services/disk_service.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../disk/disk_layout.dart';
import '../flow/disk_flow_controller.dart';
import '../format.dart';
import '../motion_policy.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../shell/stage_progress.dart';
import '../tokens.dart';

enum _DiskQuestion { disk, method }

/// The name a disk is shown under: its model, or the device path.
@visibleForTesting
String diskTitle(Map<String, dynamic> disk) {
  final model = disk['model'];
  return model is String && model.trim().isNotEmpty ? model : '${disk['name']}';
}

/// Question 2: which disk. The partitioning method that follows keeps the
/// old disk page (without its inventory), driven by the same flow controller.
class DiskStep extends StatefulWidget {
  const DiskStep({super.key, this.diskService, this.helperClient});

  final DiskService? diskService;
  final HelperClient? helperClient;

  @override
  State<DiskStep> createState() => _DiskStepState();
}

class _DiskStepState extends State<DiskStep> {
  late final DiskFlowController _flow;
  late final InstallerState _state;
  _DiskQuestion _question = _DiskQuestion.disk;

  @override
  void initState() {
    super.initState();
    _state = Provider.of<InstallerState>(context, listen: false);
    _flow = DiskFlowController(
      state: _state,
      helperClient: widget.helperClient,
      diskService: widget.diskService,
    )..addListener(_onFlow);
    _flow.loadDisks();
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  @override
  void dispose() {
    _flow
      ..removeListener(_onFlow)
      ..dispose();
    super.dispose();
  }

  void _onFlow() {
    if (!mounted) return;
    final disk = _state.selectedDisk;
    if (disk.isNotEmpty) _flow.loadLayout(disk);
    setState(() {});
  }

  void _report() {
    if (!mounted) return;
    StageWithinScope.read(
      context,
    )?.report('Disk', _question == _DiskQuestion.disk ? .25 : .6);
  }

  void _ask(_DiskQuestion question) {
    setState(() => _question = question);
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  /// Like `previousStep`: proposals made on the method page are dropped and
  /// the revision moves on, so nothing approved there survives going back.
  void _backToDiskQuestion() {
    _state
      ..clearConfirmation()
      ..notifyListeners();
    _ask(_DiskQuestion.disk);
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<InstallerState>();
    final disk = _question == _DiskQuestion.disk;
    final child = disk
        ? _DiskQuestionView(
            key: const ValueKey('disk-question'),
            flow: _flow,
            state: state,
            onContinue: () => _ask(_DiskQuestion.method),
          )
        : DiskSelectionScreen(
            key: const ValueKey('disk-method'),
            flow: _flow,
            showInventory: false,
            onBack: _backToDiskQuestion,
            helperClient: widget.helperClient,
            diskService: widget.diskService,
          );
    return AnimatedSwitcher(
      duration: MotionScope.durationOf(context, RoMotion.step),
      switchInCurve: RoMotion.enter,
      switchOutCurve: Curves.easeIn,
      transitionBuilder: (child, animation) => IgnoreWhileLeaving(
        animation: animation,
        child: FadeTransition(opacity: animation, child: child),
      ),
      child: child,
    );
  }
}

class _DiskQuestionView extends StatelessWidget {
  const _DiskQuestionView({
    super.key,
    required this.flow,
    required this.state,
    required this.onContinue,
  });

  final DiskFlowController flow;
  final InstallerState state;
  final VoidCallback onContinue;

  static const _subtle = Color(0xFF6F6D84);

  int _size(Map<String, dynamic> disk) {
    final size = disk['size'];
    return size is int ? size : int.tryParse('$size') ?? 0;
  }

  String _subtitle(Map<String, dynamic> disk) {
    if (disk['isLive'] == true) return state.t('disk_row_live');
    final name = '${disk['name']}';
    final labels = [
      for (final s in flow.systems?.systems ?? const [])
        if (s.disk == name) s.label,
    ];
    final base = '${formatGb(_size(disk))} · $name';
    if (labels.isEmpty) return base;
    return '$base · ${state.t('disk_row_systems', {'systems': labels.join(', ')})}';
  }

  Widget _status(String text, {Key? key, Color color = RoColors.muted}) =>
      Padding(
        key: key,
        padding: const EdgeInsets.only(top: 10),
        child: Text(text, style: TextStyle(fontSize: 14, color: color)),
      );

  Widget _body() {
    final discovery = flow.discovery;
    final error = discovery?.error;
    final children = <Widget>[];
    if (flow.isLoading) {
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  state.t('disk_q_scanning'),
                  style: const TextStyle(fontSize: 14, color: RoColors.muted),
                ),
              ),
            ],
          ),
        ),
      );
    } else if (error != null) {
      children.add(
        _status(
          state.t('disk_discovery_${error.name}'),
          key: const ValueKey('disk-discovery-error'),
          color: RoColors.danger,
        ),
      );
    } else if (flow.disks.isEmpty) {
      children.add(_status(state.t('disk_q_none')));
    } else {
      children.add(
        RehberStagger(
          children: [
            for (final disk in flow.disks)
              RehberOption(
                key: ValueKey('disk-${disk['name']}'),
                leading: Icon(
                  disk['isLive'] == true
                      ? Icons.usb_rounded
                      : Icons.storage_rounded,
                  size: 24,
                  color: RoColors.accentSoft,
                ),
                title: diskTitle(disk),
                subtitle: _subtitle(disk),
                footer: disk['isHostOS'] == true && disk['isLive'] != true
                    ? Text(
                        state.t('disk_tone_host_subtitle'),
                        style: const TextStyle(
                          fontSize: 13,
                          color: RoColors.warn,
                        ),
                      )
                    : null,
                semanticHint: disk['isHostOS'] == true && disk['isLive'] != true
                    ? state.t('disk_tone_host_subtitle')
                    : null,
                selected: state.selectedDisk == disk['name'],
                onTap: disk['isLive'] == true
                    ? null
                    : () {
                        if (flow.isConfirming) return;
                        state.selectDisk(disk);
                        // Picking a disk again retries a layout that failed
                        // only for now (helper busy, timed out...).
                        flow.loadLayout('${disk['name']}', retry: true);
                      },
              ),
          ],
        ),
      );
    }
    if (!flow.isLoading && (discovery?.rejectedEntries ?? 0) > 0) {
      children.add(
        _status(
          state.t('disk_discovery_partial'),
          key: const ValueKey('disk-discovery-warning'),
          color: RoColors.warn,
        ),
      );
    }
    children
      ..add(const SizedBox(height: 8))
      ..add(
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: flow.isLoading || flow.isConfirming
                ? null
                : flow.loadDisks,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(state.t('disk_q_refresh')),
            style: TextButton.styleFrom(foregroundColor: RoColors.accentSoft),
          ),
        ),
      )
      ..add(const SizedBox(height: 10))
      ..add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(
              Icons.warning_amber_rounded,
              size: 18,
              color: RoColors.warn,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                state.t('welcome_warning_body'),
                style: const TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: RoColors.muted,
                ),
              ),
            ),
          ],
        ),
      );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  String _kindName(LayoutKind kind) => state.t(switch (kind) {
    LayoutKind.efi => 'layout_efi',
    LayoutKind.windows => 'layout_windows',
    LayoutKind.windowsSystem => 'layout_windows_system',
    LayoutKind.linux => 'layout_linux',
    LayoutKind.other => 'layout_other',
    LayoutKind.free => 'layout_free',
  });

  @override
  Widget build(BuildContext context) {
    final selected = state.selectedDisk;
    final details = state.selectedDiskDetails;
    final entry = selected.isEmpty ? null : flow.layoutOf(selected);
    final layout = entry?.status == LayoutStatus.ready ? entry!.layout : null;

    // No layout yet (or none to show): the bare track, not "free space".
    final segments = layout == null
        ? const [RingSegment(1, RoColors.surface)]
        : [
            for (final s in layout.slices)
              RingSegment(s.bytes.toDouble(), layoutColor(s.kind)),
          ];

    final ring = RoRing(
      diameter: 420,
      segments: segments,
      center: details == null
          ? null
          : SizedBox(
              width: 420 * .6,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      formatGb(_size(details)),
                      style: const TextStyle(
                        fontFamily: 'Inter Display',
                        fontFamilyFallback: ['Inter'],
                        fontSize: 52,
                        fontWeight: FontWeight.w800,
                        color: RoColors.text,
                      ),
                    ),
                  ),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      diskTitle(details),
                      style: const TextStyle(
                        fontSize: 14,
                        color: RoColors.muted,
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );

    Widget? underRing;
    if (layout != null) {
      underRing = FittedBox(
        fit: BoxFit.scaleDown,
        child: SizedBox(
          width: 420,
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: 16,
            runSpacing: 6,
            children: [
              for (final e in layout.totals.entries)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: layoutColor(e.key),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _kindName(e.key),
                      style: const TextStyle(
                        fontSize: 13,
                        color: RoColors.muted,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      formatGb(e.value),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: RoColors.text,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      );
    } else if ((entry == null && selected.isNotEmpty) ||
        entry?.status == LayoutStatus.loading) {
      underRing = Text(
        state.t('layout_loading'),
        style: const TextStyle(fontSize: 13, color: _subtle),
      );
    } else if (entry?.status == LayoutStatus.unavailable) {
      underRing = Text(
        state.t('layout_unavailable'),
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 13, color: _subtle),
      );
    }

    return RehberScaffold(
      answers: [
        RehberAnswer(
          state.t('rehber_answer_language'),
          state.selectedLocale.nativeName,
          onTap: () => state.goToStep(0),
        ),
      ],
      title: state.t('disk_q_title'),
      subtitle: flow.isLoading
          ? null
          : state.t('disk_q_found', {'count': '${flow.disks.length}'}),
      body: _body(),
      ring: ring,
      underRing: underRing,
      backLabel: state.t('rehber_back'),
      onBack: state.previousStep,
      primaryLabel: state.t('rehber_continue'),
      onPrimary: flow.canLeaveDiskQuestion ? onContinue : null,
    );
  }
}
