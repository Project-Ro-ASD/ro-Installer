import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';

import '../../models/detected_systems.dart';
import '../../models/gpt_disk_snapshot.dart';
import '../../services/disk_service.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../disk/disk_layout.dart';
import '../flow/approval.dart';
import '../flow/approval_dialogs.dart' show reportConfirmResult;
import '../flow/disk_flow_controller.dart';
import '../flow/summary_view.dart';
import '../format.dart';
import '../methods/free_space_question.dart';
import '../methods/manual_v2_question.dart';
import '../methods/method_question.dart';
import '../methods/replace_question.dart';
import '../methods/shrink_questions.dart';
import '../methods/summary_question.dart';
import '../motion_policy.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../shell/stage_progress.dart';
import '../tokens.dart';

/// The questions of the disk step. The sub-questions after the method
/// depend on the method picked.
enum DiskQuestion {
  disk,
  method,
  freeSpace,
  replacePartition,
  shrinkPartition,
  shrinkSize,
  manual,

  /// What will happen, the one tick, the destructive button: the only
  /// question that confirms a plan.
  summary,
}

/// The name a disk is shown under: its model, or the device path.
@visibleForTesting
String diskTitle(Map<String, dynamic> disk) {
  final model = disk['model'];
  return model is String && model.trim().isNotEmpty ? model : '${disk['name']}';
}

/// Questions 2 and 3: which disk, then what to do on it.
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
  DiskQuestion _question = DiskQuestion.disk;
  // A method was tapped on the method question (moves the stage rail on).
  bool _methodPicked = false;
  // A Devam on the method question is reading the disk.
  bool _busy = false;
  HelperException? _error;
  bool _noFreePlans = false;

  // The Summary as the user sees it: built when it opens and again only
  // when what it describes changed (or a confirmation did not go through).
  SummaryView? _summary;
  DiskQuestion _summaryFrom = DiskQuestion.method;
  String? _summaryMethod;
  int? _summaryRevision;
  DetectedSystems? _summaryScan;
  // A new generation is a new Summary widget: its erase tick starts empty.
  int _summaryGeneration = 0;
  // What the shown Summary describes no longer holds; its button is off
  // until it is built again.
  bool _summaryStale = false;
  // The disk changed under a Summary the user had seen: say so.
  bool _summaryChanged = false;
  // The Summary's button is running a confirmation.
  bool _confirmRunning = false;
  // The disk list is read again after a fresh probe disagreed with it.
  bool _reloading = false;
  // After that read the disk is gone or still disagrees: the Summary
  // cannot be built for it; the user goes back to the disk question.
  bool _summaryDiskGone = false;
  // Counts the Summaries opened and left: a reload that started for an
  // earlier one is dropped when it lands.
  int _summaryEpoch = 0;
  // The plan was confirmed from this page, for this step.
  int? _confirmedStep;
  // The shell's rail, to say the Summary is the "Özet" stage.
  StageWithin? _stageWithin;

  /// The disk flow, for tests that change what a Summary describes.
  @visibleForTesting
  DiskFlowController get flow => _flow;

  @override
  void initState() {
    super.initState();
    _state = Provider.of<InstallerState>(context, listen: false)
      ..addListener(_onState);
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
    // The rail leaves "Özet" once this step is gone (after the frame: the
    // rail must not be told to rebuild while the tree is being torn down).
    final rail = _stageWithin;
    if (rail != null && rail.stageOverride != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => rail.stageOverride = null,
      );
    }
    _state.removeListener(_onState);
    _flow
      ..removeListener(_onFlow)
      ..dispose();
    super.dispose();
  }

  void _onFlow() {
    if (!mounted) return;
    final disk = _state.selectedDisk;
    if (disk.isNotEmpty) _flow.loadLayout(disk);
    _checkSummary();
    setState(() {});
  }

  /// Whether the open sub-question belongs to the method in the state.
  bool get _methodMatches => switch (_question) {
    DiskQuestion.disk || DiskQuestion.method => true,
    DiskQuestion.freeSpace => _state.partitionMethod == 'free_space',
    DiskQuestion.replacePartition => _state.partitionMethod == 'replace',
    DiskQuestion.shrinkPartition ||
    DiskQuestion.shrinkSize => _state.partitionMethod == 'shrink',
    DiskQuestion.manual => _state.partitionMethod == 'manual',
    DiskQuestion.summary => _summaryMethod == _state.partitionMethod,
  };

  /// The method changed under a sub-question (not by the user on the method
  /// question): back to the method question, nothing picked, so a Devam
  /// meant for the old method never confirms the new one.
  void _onState() {
    if (!mounted) return;
    if (_confirmedStep != null && _state.currentStep != _confirmedStep) {
      _confirmedStep = null;
    }
    if (_methodMatches && _question != DiskQuestion.summary) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onState());
      return;
    }
    if (_methodMatches) {
      // On the Summary: a disk or plan change makes it build again.
      _checkSummary();
      setState(() {});
      return;
    }
    _methodPicked = false;
    _ask(DiskQuestion.method);
  }

  /// Takes the backup and replace ticks away (the erase tick goes with its
  /// Summary widget).
  void _clearTicks() {
    _flow.replaceFlow.acknowledge(false);
    _flow.shrinkFlow.acknowledge(false);
  }

  void _freeze(SummaryView view) {
    _summary = view;
    _summaryMethod = view.method;
    _summaryRevision = _state.diskSelectionRevision;
    _summaryScan = _flow.systems;
    _summaryStale = false;
  }

  /// Whether the shown Summary still describes the selection: the same
  /// revision, the same systems scan and the same plan object.
  bool get _summaryCurrent {
    final shown = _summary;
    if (shown == null ||
        _state.diskSelectionRevision != _summaryRevision ||
        !identical(_flow.systems, _summaryScan)) {
      return false;
    }
    final now = summaryFor(_state, _flow);
    return now != null &&
        now.method == shown.method &&
        identical(now.planRef, shown.planRef) &&
        now.liveBlocked == shown.liveBlocked &&
        now.diskBytes == shown.diskBytes;
  }

  /// On the Summary, outside a confirmation: if what it shows no longer
  /// holds, its ticks go, it says the disk changed, and it is built again
  /// as soon as the flow is ready.
  void _checkSummary() {
    if (_question != DiskQuestion.summary ||
        _confirmRunning ||
        _reloading ||
        _summaryDiskGone ||
        _flow.isConfirming ||
        _confirmedStep != null) {
      return;
    }
    if (!_summaryStale && !_summaryCurrent) {
      _summaryStale = true;
      _summaryChanged = true;
      _summaryGeneration++;
      _clearTicks();
    }
    if (_summaryStale) {
      final view = summaryFor(_state, _flow);
      if (view != null && view.method == _summaryMethod) {
        _freeze(view);
        _summaryGeneration++;
      }
    }
  }

  /// A Devam that used to confirm: opens the Summary for the selected plan.
  void _toSummary() {
    if (_locked || !_methodMatches) return;
    final view = summaryFor(_state, _flow);
    if (view == null) return;
    _summaryFrom = _question;
    _summaryEpoch++;
    _freeze(view);
    _summaryChanged = false;
    _summaryGeneration++;
    _clearTicks();
    _ask(DiskQuestion.summary);
  }

  /// Manual: the helper admits the plan first (the Summary then lists what
  /// it erases for the user's consent); a refusal stays on the question.
  Future<void> _continueManual() async {
    if (_locked || !_methodMatches) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    var admitted = false;
    try {
      final selection = _state.selectedManualV2;
      if (selection != null && selection.validation == null) {
        final error = await _flow.manualV2Flow.validate();
        if (!mounted) return;
        if (error != null) {
          setState(() => _error = error);
          return;
        }
      }
      admitted = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (admitted &&
        mounted &&
        _question == DiskQuestion.manual &&
        _flow.summaryReady) {
      _toSummary();
    }
  }

  /// A sub-question's Devam, checked again when it runs: a button of a
  /// question already left (its frame not yet rebuilt) does nothing.
  VoidCallback? _subContinue(VoidCallback? run) {
    if (run == null || !_methodMatches) return null;
    final question = _question;
    return () {
      if (_question != question) return;
      if (!_methodMatches) return _onState();
      run();
    };
  }

  /// The selected disk is known to hold nothing: its layout is read and has
  /// only free space, and no system was found on it.
  bool get _diskKnownEmpty {
    final disk = _state.selectedDisk;
    if (disk.isEmpty) return false;
    final entry = _flow.layoutOf(disk);
    if (entry?.status != LayoutStatus.ready) return false;
    if (!entry!.layout!.slices.every((s) => s.kind == LayoutKind.free)) {
      return false;
    }
    return !(_flow.systems?.systems.any((s) => s.disk == disk) ?? false);
  }

  /// The method shown picked on the method question. On a disk with
  /// anything on it none is until the user taps one; an empty disk offers
  /// "full".
  String? get _shownMethod {
    if (_methodPicked) return _state.partitionMethod;
    return _diskKnownEmpty ? 'full' : null;
  }

  double get _within => switch (_question) {
    DiskQuestion.disk => .25,
    DiskQuestion.method => _methodPicked ? .6 : .45,
    DiskQuestion.shrinkSize => .8,
    DiskQuestion.summary => .4,
    _ => .7,
  };

  void _report() {
    if (!mounted) return;
    final rail = _stageWithin = StageWithinScope.read(context);
    rail?.report('Disk', _within);
    rail?.stageOverride = _question == DiskQuestion.summary ? 2 : null;
  }

  void _ask(DiskQuestion question) {
    final leaving =
        _question == DiskQuestion.summary && question != DiskQuestion.summary;
    if (leaving) _summaryEpoch++;
    setState(() {
      _question = question;
      _error = null;
      _noFreePlans = false;
      if (question == DiskQuestion.disk) _methodPicked = false;
      if (leaving) {
        _summary = null;
        _summaryStale = false;
        _summaryChanged = false;
        _summaryDiskGone = false;
      }
    });
    // Leaving the Summary takes its ticks: a tick never carries to the plan
    // the user goes on to make.
    if (leaving) _clearTicks();
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  /// Like `previousStep`: proposals made on the later questions are dropped
  /// and the revision moves on, so nothing approved there survives going back.
  void _jump(DiskQuestion question) {
    if (_question == DiskQuestion.summary && question == _summaryFrom) {
      // Back to the question the Summary came from: nothing is confirmed
      // yet, the plan stays on offer there (the ticks go).
      _ask(question);
      return;
    }
    if (question == DiskQuestion.shrinkPartition &&
        (_question == DiskQuestion.shrinkSize ||
            _question == DiskQuestion.summary)) {
      // The rows of the scan stay on offer; the plan does not.
      _flow.shrinkFlow.backToPartitions();
    } else {
      _state
        ..clearConfirmation()
        ..notifyListeners();
    }
    _ask(question);
  }

  /// Devam shows its spinner: a scan or a confirmation runs.
  bool get _working => _busy || _flow.isConfirming;

  /// Busy with something that must not be interrupted by a jump.
  bool get _locked =>
      _flow.isConfirming ||
      _busy ||
      _flow.shrinkFlow.validating ||
      _flow.replaceFlow.validating != null;

  /// The question before the current one.
  DiskQuestion? get _previous => switch (_question) {
    DiskQuestion.disk => null,
    DiskQuestion.method => DiskQuestion.disk,
    DiskQuestion.shrinkSize => DiskQuestion.shrinkPartition,
    // A Summary whose disk is gone has nothing to go back to but the disk.
    DiskQuestion.summary => _summaryDiskGone ? DiskQuestion.disk : _summaryFrom,
    _ => DiskQuestion.method,
  };

  VoidCallback? get _onBack {
    if (_locked) return null;
    final previous = _previous;
    if (previous == null) return null;
    return () => _jump(previous);
  }

  /// The Summary's button. The controller asks its approval prompt only
  /// what it is about to confirm; the answer is yes only while that is
  /// exactly what the Summary showed (no dialog). Anything else builds the
  /// Summary again, without its ticks.
  Future<void> _confirm() async {
    final view = _summary;
    if (view == null ||
        _question != DiskQuestion.summary ||
        _summaryStale ||
        _confirmRunning ||
        _confirmedStep != null) {
      return;
    }
    // Changed since it was drawn (the frame not yet rebuilt): ask again.
    _checkSummary();
    if (_summaryStale || !identical(view, _summary)) {
      setState(() {});
      return;
    }
    _confirmRunning = true;
    ConfirmResult result;
    // The size the fresh probe read (full disk), for a disagreement below.
    int? probed;
    try {
      result = await _flow.confirm((request) async {
        if (request is FullDiskApproval) probed = request.identity.size;
        return mounted && view.matches(request);
      });
    } finally {
      _confirmRunning = false;
    }
    if (!mounted) return;
    if (result.outcome == ConfirmOutcome.confirmed) {
      setState(() => _confirmedStep = _state.currentStep);
      return;
    }
    final changed =
        result.outcome == ConfirmOutcome.declined ||
        result.outcome == ConfirmOutcome.stale;
    if (_question == DiskQuestion.summary) {
      setState(() {
        if (changed) _summaryChanged = true;
        _summaryGeneration++;
        final now = summaryFor(_state, _flow);
        if (now != null && now.method == _summaryMethod) {
          _freeze(now);
        } else {
          _summaryStale = true;
        }
      });
      _clearTicks();
    }
    reportConfirmResult(context, _state, result);
    final size = probed;
    if (result.outcome == ConfirmOutcome.declined &&
        view.method == 'full' &&
        size != null &&
        size != view.diskBytes &&
        _question == DiskQuestion.summary) {
      await _reloadAfterMismatch(_state.selectedDisk, size);
    }
  }

  /// The fresh probe read another size than the disk list showed: the list
  /// is read again (as the disk question's refresh does), so the Summary is
  /// built from what is there now. A disk that is gone, or whose listing
  /// still disagrees with the probe, gets no Summary: the user goes back to
  /// the disk question.
  Future<void> _reloadAfterMismatch(String path, int probed) async {
    final epoch = _summaryEpoch;
    setState(() => _reloading = true);
    try {
      await _flow.loadDisks();
    } finally {
      if (mounted) setState(() => _reloading = false);
    }
    // Dropped when the Summary was left (or left and opened again) meanwhile.
    if (!mounted ||
        _question != DiskQuestion.summary ||
        epoch != _summaryEpoch) {
      return;
    }
    Map<String, dynamic>? found;
    for (final disk in _flow.disks) {
      if (disk['name'] == path) found = disk;
    }
    if (found == null || _diskBytes(found) != probed) {
      setState(() {
        _summaryDiskGone = true;
        _summaryStale = true;
        _summaryChanged = true;
        _summaryGeneration++;
      });
      _clearTicks();
      // The list put another disk in the selection (or the same disk with a
      // size nobody confirmed): it is not the user's choice, so it goes.
      _state.clearDiskSelection();
      return;
    }
    if (_state.selectedDisk != path) _state.selectDisk(found);
    setState(() {
      _summaryStale = true;
      _summaryChanged = true;
      _summaryGeneration++;
      _checkSummary();
    });
  }

  Future<void> _continueFromMethod() async {
    if (_locked) return;
    final shown = _shownMethod;
    if (shown == null) return;
    if (_state.partitionMethod != shown) _state.updatePartitionMethod(shown);
    setState(() {
      _error = null;
      _noFreePlans = false;
    });
    switch (_state.partitionMethod) {
      case 'full':
        _toSummary();
      case 'free_space':
        var confirmNow = false;
        await _scan(() async {
          final error = await _flow.scanFreeSpace();
          if (error != null || !mounted) return error;
          // A scan that was dropped (the disk or method changed meanwhile)
          // or skipped left nothing to say: only a landed one is acted on.
          if (_flow.freeRevision != _state.diskSelectionRevision) return null;
          final plans = _flow.freePlans;
          if (plans.isEmpty) {
            setState(() => _noFreePlans = true);
          } else if (plans.length == 1) {
            confirmNow = true;
          } else {
            // The method question named the largest gap: it is the one
            // offered first.
            var largest = plans.first;
            for (final plan in plans) {
              if (_extentBytes(plan.selectedExtent) >
                  _extentBytes(largest.selectedExtent)) {
                largest = plan;
              }
            }
            if (!identical(largest, _state.selectedFreeSpacePlan)) {
              _flow.selectFreePlan(largest);
            }
            _ask(DiskQuestion.freeSpace);
          }
          return null;
        });
        if (confirmNow && mounted) _toSummary();
      case 'shrink':
        await _scan(() async {
          final error = await _flow.shrinkFlow.scan();
          if (error != null || !mounted) return error;
          final found = _flow.shrinkFlow.candidates?.candidates;
          if (found == null) return null;
          if (found.length == 1 &&
              found.first.selectable &&
              _flow.shrinkFlow.pick(found.first)) {
            _ask(DiskQuestion.shrinkSize);
          } else {
            _ask(DiskQuestion.shrinkPartition);
          }
          return null;
        });
      case 'replace':
        await _scan(() async {
          final error = await _flow.replaceFlow.scan();
          if (error != null || !mounted) return error;
          if (_flow.replaceFlow.candidates != null) {
            _ask(DiskQuestion.replacePartition);
          }
          return null;
        });
      case 'manual':
        _ask(DiskQuestion.manual);
        // The question scans the disk as it opens; a failure stays on it.
        final error = await _flow.manualV2Flow.scan();
        if (mounted && error != null && _question == DiskQuestion.manual) {
          setState(() => _error = error);
        }
    }
  }

  static int _extentBytes(FreeSectorExtent e) => e.endSector - e.startSector;

  /// Runs a scan with Devam busy; its helper error stays on the question.
  Future<void> _scan(Future<HelperException?> Function() run) async {
    setState(() => _busy = true);
    try {
      final error = await run();
      if (mounted && error != null) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _pickMethod(String method) {
    if (_locked) return;
    _state.updatePartitionMethod(method);
    setState(() {
      _methodPicked = true;
      _error = null;
      _noFreePlans = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  /// The answers above the current question. Each jumps back to its question;
  /// none takes a tap while a confirmation or validation runs.
  List<RehberAnswer> _answers() {
    final locked = _locked;
    VoidCallback? jump(VoidCallback f) => locked ? null : f;
    final disk = _state.selectedDiskDetails;
    final answers = <RehberAnswer>[
      RehberAnswer(
        _state.t('rehber_answer_language'),
        _state.selectedLocale.nativeName,
        onTap: jump(() => _state.goToStep(0)),
      ),
      RehberAnswer(
        _state.t('rehber_answer_disk'),
        disk == null
            ? _state.selectedDisk
            : '${diskTitle(disk)} · ${formatGb(_diskBytes(disk))}',
        onTap: jump(() => _jump(DiskQuestion.disk)),
      ),
    ];
    if (_question == DiskQuestion.method) return answers;
    final method = _state.partitionMethod;
    answers.add(
      RehberAnswer(
        _state.t('rehber_answer_method'),
        _state.t('method_name_$method'),
        // Nothing to pick a method for while the disk is gone.
        onTap: _summaryDiskGone ? null : jump(() => _jump(DiskQuestion.method)),
      ),
    );
    if (_question == DiskQuestion.shrinkSize ||
        (_question == DiskQuestion.summary && method == 'shrink')) {
      final picked = _flow.shrinkFlow.picked;
      if (picked != null) {
        answers.add(
          RehberAnswer(
            _state.t('rehber_answer_partition'),
            '#${picked.number}',
            onTap: jump(() => _jump(DiskQuestion.shrinkPartition)),
          ),
        );
      }
    }
    return answers;
  }

  static int _diskBytes(Map<String, dynamic> disk) {
    final size = disk['size'];
    return size is int ? size : int.tryParse('$size') ?? 0;
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<InstallerState>();
    final key = ValueKey('disk-${_question.name}');
    final Widget child = switch (_question) {
      DiskQuestion.disk => _DiskQuestionView(
        key: const ValueKey('disk-question'),
        flow: _flow,
        state: state,
        onContinue: () => _ask(DiskQuestion.method),
      ),
      DiskQuestion.method => MethodQuestionView(
        key: const ValueKey('disk-method'),
        flow: _flow,
        state: state,
        answers: _answers(),
        selected: _shownMethod,
        onPick: _pickMethod,
        onContinue:
            _flow.canLeaveDiskQuestion &&
                !_flow.systemsLoading &&
                _flow.systems != null &&
                !_busy &&
                _shownMethod != null
            ? _continueFromMethod
            : null,
        onBack: _onBack,
        busy: _working,
        error: _error,
        noFreePlans: _noFreePlans,
      ),
      DiskQuestion.freeSpace => FreeSpaceQuestionView(
        key: key,
        flow: _flow,
        state: state,
        answers: _answers(),
        onContinue: _subContinue(_flow.summaryReady ? _toSummary : null),
        onBack: _onBack,
        busy: _working,
      ),
      DiskQuestion.replacePartition => ReplaceQuestionView(
        key: key,
        flow: _flow,
        state: state,
        answers: _answers(),
        onContinue: _subContinue(_flow.summaryReady ? _toSummary : null),
        onBack: _onBack,
        busy: _working,
      ),
      DiskQuestion.shrinkPartition => ShrinkPartitionQuestionView(
        key: key,
        flow: _flow,
        state: state,
        answers: _answers(),
        onContinue: () {
          if (_question != DiskQuestion.shrinkPartition) return;
          if (!_methodMatches) return _onState();
          _ask(DiskQuestion.shrinkSize);
        },
        onBack: _onBack,
        busy: _working,
      ),
      DiskQuestion.shrinkSize => ShrinkSizeQuestionView(
        key: key,
        flow: _flow,
        state: state,
        answers: _answers(),
        onContinue: _subContinue(_flow.summaryReady ? _toSummary : null),
        onBack: _onBack,
        busy: _working,
      ),
      DiskQuestion.manual => ManualV2QuestionView(
        key: key,
        flow: _flow,
        state: state,
        answers: _answers(),
        onContinue: _subContinue(_flow.canContinue ? _continueManual : null),
        onBack: _onBack,
        busy: _working,
        error: _error,
      ),
      DiskQuestion.summary => KeyedSubtree(
        key: key,
        child: _summaryView(state),
      ),
    };
    return AnimatedSwitcher(
      duration: MotionScope.durationOf(context, RoMotion.step),
      switchInCurve: RoMotion.enter,
      switchOutCurve: RoMotion.inOut,
      transitionBuilder: (child, animation) => IgnoreWhileLeaving(
        animation: animation,
        child: FadeTransition(opacity: animation, child: child),
      ),
      child: child,
    );
  }
}

extension on _DiskStepState {
  Widget _summaryView(InstallerState state) {
    final view = _summary;
    if (view == null) return const SizedBox.shrink();
    return SummaryQuestion(
      key: ValueKey('summary-$_summaryGeneration'),
      flow: _flow,
      view: view,
      state: state,
      answers: _answers(),
      onBack: _onBack,
      changed: _summaryChanged,
      diskGone: _summaryDiskGone,
      onAction:
          _summaryStale ||
              _summaryDiskGone ||
              _reloading ||
              _confirmRunning ||
              _confirmedStep != null ||
              !_flow.summaryReady
          ? null
          : _confirm,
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
                    Flexible(
                      child: Text(
                        _kindName(e.key),
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          color: RoColors.muted,
                        ),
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
