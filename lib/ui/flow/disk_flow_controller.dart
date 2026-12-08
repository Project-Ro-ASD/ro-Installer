import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/approved_full_disk_plan.dart';
import '../../models/detected_systems.dart';
import '../../models/free_space_installation_plan.dart';
import '../../services/disk_service.dart';
import '../../services/helper_client.dart';
import '../../services/helper_protocol.dart';
import '../../state/installer_state.dart';
import '../../widgets/replace_partition_picker.dart';
import '../../widgets/shrink_partition_picker.dart';
import '../disk/disk_layout.dart';
import 'approval.dart';
import 'manual_flow.dart';
import 'manual_v2_flow.dart';
import 'replace_flow.dart';
import 'shrink_flow.dart';

/// Helper answers that mean "not now" rather than "not possible": a layout
/// that failed with one of these is not remembered as unavailable for good.
const _transientCodes = {
  'BUSY',
  'TIMEOUT',
  'REQUEST_TIMEOUT',
  'TRANSPORT_ERROR',
  'HELPER_FAILED',
  'AUTH_CANCELLED',
};

/// A question's flow that belongs to one partition method on one disk.
abstract interface class MethodFlow {
  /// Forgets what was read and drops any answer still in flight.
  void reset();
}

/// The disk step's flow without any widgets: discovery, the systems scan the
/// user confirms, the free-space scan and the method selections.
///
/// Moved verbatim from `_DiskSelectionScreenState`; `mounted` became
/// [_disposed] and `setState` became [notifyListeners].
class DiskFlowController extends ChangeNotifier {
  DiskFlowController({
    required this.state,
    HelperClient? helperClient,
    DiskService? diskService,
  }) : _helperClient = helperClient,
       _diskService = diskService {
    shrinkFlow = ShrinkFlow(this);
    replaceFlow = ReplaceFlow(this);
    manualFlow = ManualFlow(this);
    manualV2Flow = ManualV2Flow(this);
    _flowMethod = state.partitionMethod;
    _flowDisk = state.selectedDisk;
    state.addListener(_onState);
  }

  final InstallerState state;

  /// The shrink partition question: its scan, pick, size and plan.
  late final ShrinkFlow shrinkFlow;

  /// The replace partition question: its scan and the validated choice.
  late final ReplaceFlow replaceFlow;

  /// The manual question: its scan and the role targets.
  late final ManualFlow manualFlow;

  /// The manual v2 screen's scan, draft and admission.
  late final ManualV2Flow manualV2Flow;

  /// Flows whose answers belong to one method on one disk. The old pickers
  /// were keyed by disk and disposed when the method changed; these are
  /// reset instead, which drops what they read and any answer in flight.
  List<MethodFlow> get _methodFlows => [
    shrinkFlow,
    replaceFlow,
    manualFlow,
    manualV2Flow,
  ];
  late String _flowMethod, _flowDisk;

  void _onState() {
    if (state.partitionMethod == _flowMethod &&
        state.selectedDisk == _flowDisk) {
      return;
    }
    _flowMethod = state.partitionMethod;
    _flowDisk = state.selectedDisk;
    for (final flow in _methodFlows) {
      flow.reset();
    }
  }

  final HelperClient? _helperClient;
  final DiskService? _diskService;

  /// Client for protocol v2 operations (as the screen used it).
  HelperClient get helperV2 =>
      _helperClient ?? HelperClient(protocolVersion: 2);

  /// Client for the fresh device probe (as the screen used it).
  HelperClient get helperProbe => _helperClient ?? HelperClient.instance;

  bool _disposed = false;
  bool get disposed => _disposed;

  List<Map<String, dynamic>> _disks = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> get disks => _disks;
  bool _isLoading = true;
  bool get isLoading => _isLoading;
  DiskDiscoveryResult? _discovery;
  DiskDiscoveryResult? get discovery => _discovery;

  // The one scan the user sees; its fingerprint is what gets confirmed.
  DetectedSystems? _systems;
  DetectedSystems? get systems => _systems;
  bool _systemsLoading = false;
  bool get systemsLoading => _systemsLoading;

  /// The scan the user sees; null while it is not available.
  String? get systemsFingerprint =>
      systemsLoading ? null : systems?.fingerprint;
  bool _systemsFailed = false;
  bool get systemsFailed => _systemsFailed;
  int _systemsToken = 0;

  bool _scanningFree = false;
  bool get scanningFree => _scanningFree;
  bool _freeLimit = false;
  bool get freeLimit => _freeLimit;
  List<FreeSpaceInstallationPlan> _freePlans = [];
  List<FreeSpaceInstallationPlan> get freePlans => _freePlans;
  int? _freeRevision;
  int? get freeRevision => _freeRevision;

  ReplaceSelection? _replace;
  ReplaceSelection? get replace => _replace;
  set replace(ReplaceSelection? value) {
    _replace = value;
    changed();
  }

  ShrinkSelection? _shrink;
  ShrinkSelection? get shrink => _shrink;
  set shrink(ShrinkSelection? value) {
    _shrink = value;
    changed();
  }

  bool _isConfirming = false;
  bool get isConfirming => _isConfirming;
  @protected
  set isConfirming(bool value) {
    _isConfirming = value;
    changed();
  }

  /// Tells listeners something changed, unless disposed. Internal: for the
  /// method flows of this controller.
  void changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    state.removeListener(_onState);
    super.dispose();
  }

  /// How long a read waits before asking again when the helper's lock is
  /// held, and how often it asks.
  static const Duration _busyRetryDelay = Duration(milliseconds: 250);
  static const int _busyRetries = 12;

  /// Runs a read-only helper call, asking again while the helper answers
  /// BUSY: its lock is non-blocking, so two privileged calls that overlap
  /// (ours or another process's) fail instead of waiting. Internal: for the
  /// method flows of this controller.
  Future<T> read<T>(Future<T> Function() call) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await call();
      } on HelperException catch (error) {
        if (error.code != 'BUSY' || attempt >= _busyRetries || _disposed) {
          rethrow;
        }
      }
      await Future<void>.delayed(_busyRetryDelay);
    }
  }

  Future<void> loadDisks() async {
    _layouts.clear();
    _transientLayouts.clear();
    _deferredLayouts.clear();
    _layoutGeneration++;
    _isLoading = true;
    changed();
    final result = await (_diskService ?? DiskService.instance).discoverDisks();
    final diskList = result.disks;
    if (_disposed) return;

    state.clearDiskSelection();
    _discovery = result;
    _disks = diskList.map((disk) => Map<String, dynamic>.from(disk)).toList();
    if (_disks.isNotEmpty && state.selectedDisk.isEmpty) {
      final safeDisks = _disks.where((disk) => disk['isLive'] != true).toList();
      if (safeDisks.isNotEmpty) {
        state.selectDisk(safeDisks.first);
      }
    }
    final probe = result.succeeded && diskList.isNotEmpty;
    _isLoading = false;
    // Said before listeners run, so a layout asked for now waits for the scan
    // instead of racing it for the helper's lock.
    if (probe) _systemsLoading = true;
    changed();
    if (probe) {
      await probeSystems();
    }
  }

  // Per-disk layout cache for the disk question; a rescan clears it and the
  // generation drops answers that were still in flight.
  final Map<String, DiskLayoutEntry> _layouts = {};
  int _layoutGeneration = 0;
  // Unavailable only for now (helper busy, timed out...): asking again with
  // `retry` (the user picking the disk) tries once more.
  final Set<String> _transientLayouts = {};
  // Asked for while the systems scan held the helper; read after it.
  final List<String> _deferredLayouts = [];

  DiskLayoutEntry? layoutOf(String disk) => _layouts[disk];

  /// Loads [disk]'s layout once. [retry] asks again after a transient
  /// failure; a permanent one (not GPT, unreadable...) stays cached.
  Future<void> loadLayout(String disk, {bool retry = false}) async {
    if (_layouts.containsKey(disk) &&
        !(retry && _transientLayouts.contains(disk))) {
      return;
    }
    _transientLayouts.remove(disk);
    final generation = _layoutGeneration;
    _layouts[disk] = const DiskLayoutEntry(LayoutStatus.loading);
    changed();
    if (_systemsLoading) {
      if (!_deferredLayouts.contains(disk)) _deferredLayouts.add(disk);
      return;
    }
    await _fetchLayout(disk, generation);
  }

  Future<void> _fetchLayout(String disk, int generation) async {
    DiskLayoutEntry entry;
    var transient = false;
    try {
      final snapshot = await read(() => helperV2.probeFreeSpace(disk));
      entry = DiskLayoutEntry(
        LayoutStatus.ready,
        DiskLayout.fromSnapshot(snapshot),
      );
    } on HelperException catch (error) {
      transient = _transientCodes.contains(error.code);
      entry = const DiskLayoutEntry(LayoutStatus.unavailable);
    } catch (_) {
      entry = const DiskLayoutEntry(LayoutStatus.unavailable);
    }
    if (_disposed || generation != _layoutGeneration) return;
    _layouts[disk] = entry;
    if (transient) _transientLayouts.add(disk);
    changed();
  }

  /// Reads the layouts asked for during the systems scan, one at a time and
  /// the selected disk first. A scan that starts meanwhile reads the rest.
  Future<void> _loadDeferredLayouts() async {
    while (_deferredLayouts.isNotEmpty) {
      if (_disposed || _systemsLoading) return;
      final selected = state.selectedDisk;
      final disk = _deferredLayouts.remove(selected)
          ? selected
          : _deferredLayouts.removeAt(0);
      await _fetchLayout(disk, _layoutGeneration);
    }
  }

  bool get canLeaveDiskQuestion =>
      !isLoading &&
      discovery?.succeeded == true &&
      state.selectedDisk.isNotEmpty &&
      state.selectedDiskDetails?['isLive'] != true &&
      !isConfirming;

  Future<void> probeSystems() async {
    final token = ++_systemsToken;
    state.confirmedSystemsFingerprint = null;
    // A replace plan was validated against the scan being replaced.
    if (state.partitionMethod == 'replace') {
      state.clearConfirmation();
      _replace = null;
    }
    if (state.partitionMethod == 'shrink') {
      state.clearConfirmation();
      _shrink = null;
    }
    _systems = null;
    _systemsFailed = false;
    _systemsLoading = true;
    changed();
    DetectedSystems? scan;
    var failed = false;
    try {
      scan = await read(helperV2.probeSystems);
    } on HelperException {
      failed = true;
    }
    if (_disposed || token != _systemsToken) return;
    _systems = scan;
    _systemsFailed = failed;
    _systemsLoading = false;
    changed();
    if (_deferredLayouts.isNotEmpty) unawaited(_loadDeferredLayouts());
  }

  /// Returns the helper error the view should report, or null.
  Future<HelperException?> scanFreeSpace() async {
    if (_scanningFree ||
        _isConfirming ||
        state.partitionMethod != 'free_space' ||
        state.selectedDisk.isEmpty) {
      return null;
    }
    final path = state.selectedDisk;
    final revision = state.diskSelectionRevision;
    _scanningFree = true;
    _freePlans = [];
    _freeLimit = false;
    _freeRevision = null;
    changed();
    try {
      final snapshot = await read(() => helperV2.probeFreeSpace(path));
      if (_disposed ||
          state.diskSelectionRevision != revision ||
          state.selectedDisk != path ||
          state.partitionMethod != 'free_space') {
        return null;
      }
      final candidates = <FreeSpaceInstallationPlan>[];
      if (snapshot.partitions.length <= 30) {
        for (final extent in snapshot.freeExtents) {
          try {
            candidates.add(FreeSpaceInstallationPlan.build(snapshot, extent));
          } on FormatException {
            /* Not a deployable gap. */
          }
        }
      }
      if (candidates.isNotEmpty) state.selectFreeSpacePlan(candidates.first);
      _freePlans = candidates;
      _freeLimit = snapshot.partitions.length > 30;
      _freeRevision = state.diskSelectionRevision;
      return null;
    } on HelperException catch (error) {
      if (!_disposed && state.diskSelectionRevision == revision) return error;
      return null;
    } finally {
      if (!_disposed) {
        _scanningFree = false;
        changed();
      }
    }
  }

  bool selectFreePlan(FreeSpaceInstallationPlan plan) {
    if (_isConfirming || !state.selectFreeSpacePlan(plan)) return false;
    _freeRevision = state.diskSelectionRevision;
    changed();
    return true;
  }

  /// The picked plan, ticked, and not blocked by a Fedora folder we may not take.
  bool get replaceReady {
    final selection = _replace;
    return selection != null &&
        identical(selection.plan, state.selectedReplacePlan) &&
        selection.acknowledged &&
        !replaceFedoraTaken(selection.plan);
  }

  /// The picked plan, for the size the user chose, with the backup ticked.
  bool get shrinkReady {
    final selection = _shrink;
    return selection != null &&
        identical(selection.plan, state.selectedShrinkPlan) &&
        selection.acknowledged;
  }

  /// The disk step's "Next" enable condition.
  bool get canContinue =>
      !(_isLoading ||
          _systemsLoading ||
          _systems == null ||
          _scanningFree ||
          (state.partitionMethod == 'manual' &&
              state.selectedManualPlan == null &&
              state.selectedManualV2 == null) ||
          (state.partitionMethod == 'free_space' &&
              state.selectedFreeSpacePlan == null) ||
          (state.partitionMethod == 'replace' &&
              (state.selectedReplacePlan == null || !replaceReady)) ||
          (state.partitionMethod == 'shrink' &&
              (state.selectedShrinkPlan == null || !shrinkReady)) ||
          _isConfirming ||
          _discovery?.succeeded != true);

  /// What [canContinue] checks, except the replace and shrink ticks: the
  /// Summary asks for those. True when the plan for the method is selected
  /// and the flow is ready for that tick.
  bool get summaryReady =>
      !(_isLoading ||
          _systemsLoading ||
          _systems == null ||
          _scanningFree ||
          (state.partitionMethod == 'manual' &&
              state.selectedManualPlan == null &&
              state.selectedManualV2?.validation == null) ||
          (state.partitionMethod == 'free_space' &&
              state.selectedFreeSpacePlan == null) ||
          (state.partitionMethod == 'replace' &&
              (state.selectedReplacePlan == null ||
                  _replace == null ||
                  !identical(_replace!.plan, state.selectedReplacePlan) ||
                  replaceFedoraTaken(_replace!.plan))) ||
          (state.partitionMethod == 'shrink' &&
              (state.selectedShrinkPlan == null ||
                  _shrink == null ||
                  !identical(_shrink!.plan, state.selectedShrinkPlan))) ||
          _isConfirming ||
          _discovery?.succeeded != true);

  /// Systems on the selected disk that a full-disk install erases.
  List<DetectedSystem> erasedSystems(DetectedSystems scan) =>
      state.partitionMethod == 'full'
      ? [
          for (final system in scan.systems)
            if (system.disk == state.selectedDisk) system,
        ]
      : const [];

  /// Asks [approve]; if the prompt itself fails (its page is gone), the
  /// confirmation ends instead of staying "in progress" forever.
  Future<bool> _ask(ApprovalPrompt approve, ApprovalRequest request) async {
    try {
      return await approve(request);
    } catch (_) {
      if (!_disposed) isConfirming = false;
      rethrow;
    }
  }

  /// Confirms the selected plan exactly as the disk screen always did: the
  /// same guards, the fresh probe (full disk), the helper validation
  /// (manual), the revision and scan-identity checks, then
  /// `confirm*Plan`, the systems fingerprint and the next step.
  Future<ConfirmResult> confirm(ApprovalPrompt approve) async {
    if (state.selectedDisk.isEmpty || state.selectedDiskDetails == null) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final scan = _systems;
    if (_isConfirming ||
        _isLoading ||
        _systemsLoading ||
        scan == null ||
        _discovery?.succeeded != true) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final selectedPath = state.selectedDisk;
    final isLive = state.selectedDiskDetails!['isLive'] == true;
    final isSafe = state.selectedDiskDetails!['isSafe'] == true;

    if (isLive) {
      await approve(const LiveTargetNotice());
      return const ConfirmResult(ConfirmOutcome.blocked);
    }
    switch (state.partitionMethod) {
      case 'manual':
        return _confirmManual(scan, approve);
      case 'free_space':
        return _confirmFreeSpace(scan, approve);
      case 'replace':
        return _confirmReplace(scan, approve);
      case 'shrink':
        return _confirmShrink(scan, approve);
      case 'full':
        break;
      default:
        return const ConfirmResult(ConfirmOutcome.notReady);
    }

    isConfirming = true;
    state.clearConfirmation();
    final revision = state.diskSelectionRevision;
    DeviceIdentity identity;
    try {
      identity = await helperProbe.probe(selectedPath);
    } on HelperException catch (error) {
      if (_disposed) return ConfirmResult(ConfirmOutcome.failed, error);
      isConfirming = false;
      return ConfirmResult(ConfirmOutcome.failed, error);
    }
    if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
    final plan = ApprovedFullDiskPlan(identity);
    if (state.diskSelectionRevision != revision ||
        !plan.matchesState({
          'selectedDisk': state.selectedDisk,
          'partitionMethod': state.partitionMethod,
          'fileSystem': state.fileSystem,
        })) {
      isConfirming = false;
      return const ConfirmResult(ConfirmOutcome.stale);
    }
    final confirmed = await _ask(
      approve,
      FullDiskApproval(
        identity: identity,
        isSafe: isSafe,
        erasedSystems: erasedSystems(scan),
      ),
    );
    if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
    isConfirming = false;
    if (!confirmed) return const ConfirmResult(ConfirmOutcome.declined);
    if (identical(scan, _systems) && state.confirmPlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
      return const ConfirmResult(ConfirmOutcome.confirmed);
    }
    return const ConfirmResult(ConfirmOutcome.stale);
  }

  Future<ConfirmResult> _confirmFreeSpace(
    DetectedSystems scan,
    ApprovalPrompt approve,
  ) async {
    final plan = state.selectedFreeSpacePlan;
    if (plan == null ||
        _isConfirming ||
        _scanningFree ||
        _freeRevision != state.diskSelectionRevision) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final revision = state.diskSelectionRevision;
    isConfirming = true;
    final confirmed = await _ask(approve, FreeSpaceApproval(plan));
    if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
    isConfirming = false;
    if (!confirmed) return const ConfirmResult(ConfirmOutcome.declined);
    if (identical(scan, _systems) &&
        state.confirmFreeSpacePlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
      return const ConfirmResult(ConfirmOutcome.confirmed);
    }
    return const ConfirmResult(ConfirmOutcome.stale);
  }

  /// Manual v2: the helper admitted the plan when the user left the question
  /// ([ManualV2Flow.validate]); here the Summary's approval ends the step. The
  /// install admits it again, and again at its ready gate.
  Future<ConfirmResult> _confirmManualV2(
    DetectedSystems scan,
    ApprovalPrompt approve,
  ) async {
    final selection = state.selectedManualV2;
    if (selection == null ||
        selection.validation == null ||
        selection.validatedSystems != scan.fingerprint ||
        _isConfirming) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final revision = state.diskSelectionRevision;
    isConfirming = true;
    final accepted = await _ask(approve, ManualV2Approval(selection));
    if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
    isConfirming = false;
    if (!accepted) return const ConfirmResult(ConfirmOutcome.declined);
    if (identical(scan, _systems) &&
        identical(selection, state.selectedManualV2) &&
        state.confirmManualV2(selection, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
      return const ConfirmResult(ConfirmOutcome.confirmed);
    }
    return const ConfirmResult(ConfirmOutcome.stale);
  }

  Future<ConfirmResult> _confirmManual(
    DetectedSystems scan,
    ApprovalPrompt approve,
  ) async {
    if (state.selectedManualV2 != null) {
      return _confirmManualV2(scan, approve);
    }
    final plan = state.selectedManualPlan;
    if (plan == null || _isConfirming) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final revision = state.diskSelectionRevision;
    isConfirming = true;
    try {
      await helperV2.validateManualPlan(plan);
      if (_disposed ||
          revision != state.diskSelectionRevision ||
          !identical(plan, state.selectedManualPlan)) {
        return const ConfirmResult(ConfirmOutcome.stale);
      }
      final accepted = await approve(ManualApproval(plan));
      if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
      if (!accepted) return const ConfirmResult(ConfirmOutcome.declined);
      if (identical(scan, _systems) &&
          state.confirmManualPlan(plan, revision)) {
        state.confirmedSystemsFingerprint = scan.fingerprint;
        state.nextStep();
        return const ConfirmResult(ConfirmOutcome.confirmed);
      }
      return const ConfirmResult(ConfirmOutcome.stale);
    } on HelperException catch (error) {
      if (!_disposed && revision == state.diskSelectionRevision) {
        return ConfirmResult(ConfirmOutcome.failed, error);
      }
      return const ConfirmResult(ConfirmOutcome.stale);
    } finally {
      if (!_disposed) isConfirming = false;
    }
  }

  Future<ConfirmResult> _confirmReplace(
    DetectedSystems scan,
    ApprovalPrompt approve,
  ) async {
    final selection = _replace;
    final plan = state.selectedReplacePlan;
    if (selection == null ||
        plan == null ||
        !identical(selection.plan, plan) ||
        !replaceReady ||
        _isConfirming) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final revision = state.diskSelectionRevision;
    isConfirming = true;
    final accepted = await _ask(approve, ReplaceApproval(selection, plan));
    if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
    isConfirming = false;
    if (!accepted) return const ConfirmResult(ConfirmOutcome.declined);
    if (identical(scan, _systems) &&
        replaceReady &&
        identical(_replace?.plan, plan) &&
        state.confirmReplacePlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
      return const ConfirmResult(ConfirmOutcome.confirmed);
    }
    return const ConfirmResult(ConfirmOutcome.stale);
  }

  Future<ConfirmResult> _confirmShrink(
    DetectedSystems scan,
    ApprovalPrompt approve,
  ) async {
    final selection = _shrink;
    final plan = state.selectedShrinkPlan;
    if (selection == null ||
        plan == null ||
        !identical(selection.plan, plan) ||
        !shrinkReady ||
        _isConfirming) {
      return const ConfirmResult(ConfirmOutcome.notReady);
    }
    final revision = state.diskSelectionRevision;
    isConfirming = true;
    final accepted = await _ask(approve, ShrinkApproval(selection, plan));
    if (_disposed) return const ConfirmResult(ConfirmOutcome.stale);
    isConfirming = false;
    if (!accepted) return const ConfirmResult(ConfirmOutcome.declined);
    if (identical(scan, _systems) &&
        shrinkReady &&
        identical(_shrink?.plan, plan) &&
        state.confirmShrinkPlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
      return const ConfirmResult(ConfirmOutcome.confirmed);
    }
    return const ConfirmResult(ConfirmOutcome.stale);
  }
}
