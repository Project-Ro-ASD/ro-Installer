import '../../models/gpt_disk_snapshot.dart';
import '../../models/shrink_candidate.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../../widgets/shrink_partition_picker.dart';
import 'disk_flow_controller.dart';

/// The shrink question without widgets: scan the disk, pick a partition, size
/// the Ro-ASD share and ask the helper for the plan of that size.
///
/// Moved verbatim from `_ShrinkPartitionPickerState`: `mounted` became
/// "not disposed and not reset since" ([reset] replaces the picker being
/// disposed), `setState` became [DiskFlowController.changed], `widget.x` the
/// controller's field (`enabled` is `!isConfirming`, as the screen passed it)
/// and helper reads go through [DiskFlowController.read]. Errors the picker
/// showed are returned instead.
class ShrinkFlow implements MethodFlow {
  ShrinkFlow(this._flow);
  final DiskFlowController _flow;
  InstallerState get state => _flow.state;

  GptDiskSnapshot? _snapshot;
  ShrinkCandidates? _candidates;
  ShrinkCandidate? _picked;
  int _roBytes = 0;
  int? _revision;
  bool _loading = false, _validating = false;
  // Bumped by [reset]: an answer for an earlier generation is dropped.
  int _generation = 0;

  bool get loading => _loading;
  bool get validating => _validating;
  GptDiskSnapshot? get snapshot => _snapshot;
  ShrinkCandidate? get picked => _picked;
  int get roBytes => _roBytes;

  /// The scanned candidates, null unless read for the current revision.
  ShrinkCandidates? get candidates => _current ? _candidates : null;

  bool get _current =>
      _candidates != null && _revision == state.diskSelectionRevision;

  bool _live(int generation) => !_flow.disposed && generation == _generation;

  /// Does not notify: it runs inside the state's notification, which views
  /// already listen to. Notifying here would run the controller's listeners
  /// in the middle of `loadDisks` (before the systems scan is marked as
  /// running), so a layout read would race the scan for the helper's lock.
  @override
  void reset() {
    _generation++;
    _snapshot = null;
    _candidates = null;
    _picked = null;
    _roBytes = 0;
    _revision = null;
    _loading = false;
    _validating = false;
  }

  void _void() {
    state.clearConfirmation();
    state.notifyListeners();
    _flow.shrink = null;
  }

  HelperException? _error(HelperException error, int revision, int gen) {
    if (_live(gen) && state.diskSelectionRevision == revision) return error;
    return null;
  }

  /// Returns the helper error the view should report, or null.
  Future<HelperException?> scan() async {
    final fingerprint = _flow.systemsFingerprint;
    if (_loading ||
        _validating ||
        _flow.isConfirming ||
        fingerprint == null ||
        state.selectedDisk.isEmpty) {
      return null;
    }
    _void();
    final generation = _generation;
    final revision = state.diskSelectionRevision, path = state.selectedDisk;
    _loading = true;
    _candidates = null;
    _snapshot = null;
    _picked = null;
    _flow.changed();
    bool stale() =>
        !_live(generation) ||
        state.diskSelectionRevision != revision ||
        state.partitionMethod != 'shrink' ||
        state.selectedDisk != path;
    try {
      final snapshot = await _flow.read(
        () => _flow.helperV2.probeFreeSpace(path),
      );
      if (stale()) return null;
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      final candidates = await _flow.read(
        () => _flow.helperV2.describeShrinkCandidates(snapshot),
      );
      if (stale()) return null;
      _snapshot = snapshot;
      _candidates = candidates;
      _revision = revision;
      return null;
    } on HelperException catch (error) {
      return _error(error, revision, generation);
    } finally {
      if (_live(generation)) {
        _loading = false;
        _flow.changed();
      }
    }
  }

  /// A jump back from the size question to the partition question: whatever
  /// was planned or confirmed is void, but the scan is still the disk's, so
  /// the rows stay on offer (like [pick] and [setSize], this keeps the
  /// scan's revision in step with the one the void moved on). A scan that
  /// was no longer current stays stale.
  void backToPartitions() {
    final wasCurrent = _current;
    _void();
    if (wasCurrent) _revision = state.diskSelectionRevision;
    _flow.changed();
  }

  /// Picks [candidate] at its default size; false when nothing was picked.
  bool pick(ShrinkCandidate candidate) {
    if (!_current ||
        _flow.isConfirming ||
        _validating ||
        !candidate.selectable ||
        state.installationActive) {
      return false;
    }
    // Any earlier choice is void from here on.
    _void();
    _revision = state.diskSelectionRevision;
    _picked = candidate;
    _roBytes = clampRoBytes(candidate, candidate.roDefaultBytes!);
    _flow.changed();
    return true;
  }

  /// A new size makes any plan made for the old one void, and one being
  /// made. False when nothing is picked (the size did not change).
  bool setSize(int bytes) {
    final candidate = _picked;
    if (candidate == null) return false;
    final clamped = clampRoBytes(candidate, bytes);
    if (clamped != _roBytes && (_flow.shrink != null || _validating)) {
      _void();
      _revision = state.diskSelectionRevision;
    }
    _roBytes = clamped;
    _flow.changed();
    return true;
  }

  /// Returns the helper error the view should report, or null.
  Future<HelperException?> plan() async {
    final fingerprint = _flow.systemsFingerprint;
    final snapshot = _snapshot, candidate = _picked;
    if (!_current ||
        snapshot == null ||
        candidate == null ||
        fingerprint == null ||
        _flow.isConfirming ||
        _validating ||
        state.installationActive) {
      return null;
    }
    _void();
    final generation = _generation;
    final revision = state.diskSelectionRevision;
    _revision = revision;
    final ro = clampRoBytes(candidate, _roBytes);
    _validating = true;
    _flow.changed();
    try {
      final plan = await _flow.read(
        () => _flow.helperV2.validateShrinkPlan(
          snapshot,
          candidate,
          ro,
          systemsFingerprint: fingerprint,
        ),
      );
      if (!_live(generation) ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'shrink' ||
          !state.selectShrinkPlan(plan)) {
        return null;
      }
      _revision = state.diskSelectionRevision;
      _flow.shrink = ShrinkSelection(candidate, plan, roBytes: ro);
      return null;
    } on HelperException catch (error) {
      return _error(error, revision, generation);
    } finally {
      if (_live(generation)) {
        _validating = false;
        _flow.changed();
      }
    }
  }

  /// The backup tick, for the plan the state currently holds.
  void acknowledge(bool value) {
    final selection = _flow.shrink;
    if (_flow.isConfirming ||
        selection == null ||
        !identical(selection.plan, state.selectedShrinkPlan)) {
      return;
    }
    _flow.shrink = selection.withAcknowledged(value);
  }
}
