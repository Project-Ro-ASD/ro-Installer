import '../../models/gpt_disk_snapshot.dart';
import '../../models/replace_candidate.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../../widgets/replace_partition_picker.dart';
import 'disk_flow_controller.dart';

/// The replace question without widgets: scan the disk and ask the helper
/// for the plan of the partition the user picks.
///
/// Moved verbatim from `_ReplacePartitionPickerState`: `mounted` became
/// "not disposed and not reset since" ([reset] replaces the picker being
/// disposed), `setState` became [DiskFlowController.changed], `widget.x` the
/// controller's field (`enabled` is `!isConfirming`, as the screen passed it)
/// and helper reads go through [DiskFlowController.read]. Errors the picker
/// showed are returned instead.
class ReplaceFlow implements MethodFlow {
  ReplaceFlow(this._flow);
  final DiskFlowController _flow;
  InstallerState get state => _flow.state;

  GptDiskSnapshot? _snapshot;
  ReplaceCandidates? _candidates;
  int? _revision, _validating;
  bool _loading = false;
  // Bumped by [reset]: an answer for an earlier generation is dropped.
  int _generation = 0;

  bool get loading => _loading;

  /// The number of the partition being validated, or null.
  int? get validating => _validating;
  GptDiskSnapshot? get snapshot => _snapshot;

  /// The scanned candidates, null unless read for the current revision.
  ReplaceCandidates? get candidates => _current ? _candidates : null;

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
    _revision = null;
    _validating = null;
    _loading = false;
  }

  /// Returns the helper error the view should report, or null.
  Future<HelperException?> scan() async {
    final fingerprint = _flow.systemsFingerprint;
    if (_loading ||
        _validating != null ||
        _flow.isConfirming ||
        fingerprint == null ||
        state.selectedDisk.isEmpty) {
      return null;
    }
    state.clearConfirmation();
    state.notifyListeners();
    _flow.replace = null;
    final generation = _generation;
    final revision = state.diskSelectionRevision, path = state.selectedDisk;
    _loading = true;
    _candidates = null;
    _snapshot = null;
    _flow.changed();
    try {
      final snapshot = await _flow.read(
        () => _flow.helperV2.probeFreeSpace(path),
      );
      if (!_live(generation) ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'replace' ||
          state.selectedDisk != path) {
        return null;
      }
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      final candidates = await _flow.read(
        () => _flow.helperV2.describeReplaceCandidates(snapshot),
      );
      if (!_live(generation) ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'replace' ||
          state.selectedDisk != path) {
        return null;
      }
      _snapshot = snapshot;
      _candidates = candidates;
      _revision = revision;
      return null;
    } on HelperException catch (error) {
      if (_live(generation) && state.diskSelectionRevision == revision) {
        return error;
      }
      return null;
    } finally {
      if (_live(generation)) {
        _loading = false;
        _flow.changed();
      }
    }
  }

  /// Returns the helper error the view should report, or null.
  Future<HelperException?> choose(ReplaceCandidate candidate) async {
    final fingerprint = _flow.systemsFingerprint;
    final snapshot = _snapshot;
    if (!_current ||
        snapshot == null ||
        fingerprint == null ||
        _flow.isConfirming ||
        _validating != null ||
        !candidate.selectable ||
        state.installationActive) {
      return null;
    }
    // Any earlier choice is void from here on, whatever the answer is.
    state.clearConfirmation();
    state.notifyListeners();
    _flow.replace = null;
    final generation = _generation;
    final revision = state.diskSelectionRevision;
    _revision = revision;
    _validating = candidate.number;
    _flow.changed();
    try {
      final plan = await _flow.read(
        () => _flow.helperV2.validateReplacePlan(
          snapshot,
          candidate,
          systemsFingerprint: fingerprint,
        ),
      );
      if (!_live(generation) ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'replace' ||
          !state.selectReplacePlan(plan)) {
        return null;
      }
      _revision = state.diskSelectionRevision;
      _flow.replace = ReplaceSelection(
        candidate,
        plan,
        others: _candidates?.candidates ?? const [],
      );
      return null;
    } on HelperException catch (error) {
      if (_live(generation) && state.diskSelectionRevision == revision) {
        return error;
      }
      return null;
    } finally {
      if (_live(generation)) {
        _validating = null;
        _flow.changed();
      }
    }
  }

  /// The "I understand" tick, for the plan the state currently holds; never
  /// for a plan whose old Fedora folder we may not take.
  void acknowledge(bool value) {
    final selection = _flow.replace;
    if (_flow.isConfirming ||
        selection == null ||
        !identical(selection.plan, state.selectedReplacePlan) ||
        replaceFedoraTaken(selection.plan)) {
      return;
    }
    _flow.replace = selection.withAcknowledged(value);
  }
}
