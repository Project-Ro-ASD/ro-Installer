import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_candidate.dart';
import '../../models/manual_v2_luks.dart';
import '../../models/manual_v2_selection.dart';
import '../../models/manual_v2_target.dart';
import '../../models/manual_v2_validation.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import 'disk_flow_controller.dart';
import 'manual_v2_draft.dart';

/// The manual question (v2) without widgets: scan the disk, hold the
/// [ManualV2Draft] the user edits, publish the plan it builds and have the
/// helper admit it. Like the other method flows it does not notify from
/// [reset] and drops answers of an earlier generation.
class ManualV2Flow implements MethodFlow {
  /// Phase 2a / F: whether new drafts offer LUKS (the build gate). A test
  /// seam only; the app never changes it.
  static bool luksEnabled = manualV2LuksImplemented;

  ManualV2Flow(this._flow);
  final DiskFlowController _flow;
  InstallerState get state => _flow.state;

  ManualV2Draft? _draft;
  int? _revision;
  bool _loading = false, _validating = false, _espTooFull = false;
  int _generation = 0;
  List<Req> _requirements = const [];
  String? _buildError;
  DraftPart? _homeOffer;

  /// Phase 2a / F: the two passphrase fields (only read while a row is
  /// encrypted) and the last published selection (its passphrase buffer is
  /// zeroed when a newer one replaces it).
  String _passphrase = '', _passphraseAgain = '';
  ManualV2Selection? _published;

  /// Review 3: the question view is gone (Summary, install): drop the field
  /// texts. Dart strings cannot be overwritten, only released; the
  /// published selection keeps its own zeroable buffer for the install.
  void forgetPassphraseText() {
    _passphrase = '';
    _passphraseAgain = '';
  }

  /// The question view is shown again after [forgetPassphraseText]: with
  /// encrypted rows the empty fields block until the passphrase is typed
  /// again (the requirement box says so).
  void passphraseShown() {
    if (_passphrase.isEmpty && (draft?.encryptedMounts.isNotEmpty ?? false)) {
      edited();
    }
  }

  /// The passphrase fields changed: requirements and the selection follow.
  void setPassphrase(String value, String again) {
    _passphrase = value;
    _passphraseAgain = again;
    edited();
  }

  bool get loading => _loading;
  bool get validating => _validating;

  /// The scanned and edited disk, null unless read for the current revision.
  ManualV2Draft? get draft =>
      _draft != null && _revision == state.diskSelectionRevision
      ? _draft
      : null;
  List<Req> get requirements => _requirements;
  String? get buildError => _buildError;

  /// An old /home to offer (once per scan).
  DraftPart? get homeOffer => _homeOffer;

  /// The last validation said the kept EFI partition has too little room:
  /// "Öneri ile doldur" then proposes a new one.
  bool get espTooFull => _espTooFull;

  bool _live(int generation) => !_flow.disposed && generation == _generation;

  @override
  void reset() {
    _generation++;
    _draft = null;
    _revision = null;
    _loading = false;
    _validating = false;
    _espTooFull = false;
    _homeOffer = null;
    _requirements = const [];
    _buildError = null;
    _passphrase = '';
    _passphraseAgain = '';
  }

  Set<int> _foreignEsps(String path) {
    final scan = _flow.systems;
    if (scan == null) return const {};
    return {
      for (final s in scan.systems)
        if (s.disk == path) s.partitionNumber,
      for (final u in scan.unreadable)
        if (u.disk == path) u.partitionNumber,
    };
  }

  /// Returns the helper error the view should report, or null.
  Future<HelperException?> scan() async {
    if (_loading || _flow.isConfirming || state.selectedDisk.isEmpty) {
      return null;
    }
    state.clearConfirmation();
    state.notifyListeners();
    final generation = _generation;
    final revision = state.diskSelectionRevision, path = state.selectedDisk;
    _loading = true;
    _draft = null;
    _flow.changed();
    bool stale() =>
        !_live(generation) ||
        state.diskSelectionRevision != revision ||
        state.partitionMethod != 'manual' ||
        state.selectedDisk != path;
    try {
      final snapshot = await _flow.read(
        () => _flow.helperV2.probeManualV2(path),
      );
      if (stale()) return null;
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      var candidates = const <int, ManualCandidate>{};
      if (snapshot is GptDiskSnapshot) {
        // Display only: what is on each partition. A failure leaves them
        // unknown (nothing is then offered as reusable).
        try {
          candidates = snapshot.partitions.any(ManualCandidate.possible)
              ? await _flow.read(
                  () => _flow.helperV2.describeManualCandidates(snapshot),
                )
              : const <int, ManualCandidate>{};
        } on HelperException {
          candidates = ManualCandidate.listFromJson(null, snapshot);
        }
        if (stale()) return null;
      }
      _draft = ManualV2Draft(
        snapshot: snapshot,
        candidates: candidates,
        foreignEsps: _foreignEsps(path),
        luksEnabled: luksEnabled,
      );
      _revision = revision;
      _espTooFull = false;
      _homeOffer = _draft!.oldHome;
      _publish();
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

  /// Rebuilds the plan and requirements after an edit, and publishes the plan
  /// when nothing blocks it. Every edit makes a new selection, so a
  /// validation never outlives the plan it was made for.
  void _publish() {
    final draft = _draft;
    if (draft == null || _flow.isConfirming || state.installationActive) return;
    final built = draft.build();
    _buildError = built.error;
    _requirements = draft.requirements(
      buildError: built.error,
      passphrase: _passphrase,
      passphraseAgain: _passphraseAgain,
    );
    // Also the check the install makes before its first write.
    final blocked =
        _requirements.any((r) => r.level == ReqLevel.err) ||
        built.plan == null ||
        manualV2TargetProblem(built.plan!) != null;
    final selection = blocked
        ? null
        : ManualV2Selection(built.plan!, unsignedErased: draft.unsignedErased);
    if (selection != null &&
        built.plan!.partitions.any((p) => p.encrypt) &&
        ManualV2Luks.validPassphrase(_passphrase)) {
      selection.passphrase = LuksPassphrase.fromText(_passphrase);
    }
    if (selection == null || !state.selectManualV2(selection)) {
      selection?.passphrase?.dispose();
      // Review 3: nothing published any more; its buffer goes too.
      _published?.passphrase?.dispose();
      _published = null;
      state.clearConfirmation();
      state.notifyListeners();
    } else {
      _published?.passphrase?.dispose();
      _published = selection;
    }
    // The revision moved with the selection; this draft is still the current.
    _revision = state.diskSelectionRevision;
    _flow.changed();
  }

  /// The view changed the draft; republish.
  void edited() {
    if (draft == null || _validating) return;
    _publish();
  }

  void resetDraft() {
    final d = draft;
    if (d == null || _validating) return;
    d.reset();
    _espTooFull = false;
    _publish();
  }

  void wipe() {
    final d = draft;
    if (d == null || _validating) return;
    d.wipe();
    _publish();
  }

  FillResult fill() {
    final d = draft;
    if (d == null || _validating) return FillResult.noSpace;
    final result = d.fillRecommended(newEsp: _espTooFull);
    _publish();
    return result;
  }

  /// The user answered the old /home question.
  void answerHome({required bool use}) {
    final home = _homeOffer;
    _homeOffer = null;
    final d = draft;
    if (use &&
        home != null &&
        d != null &&
        !home.deleted &&
        home.mount == null) {
      home.mount = '/home';
      home.format = false;
      d.normalise(home);
      d.version++;
      _publish();
    } else {
      _flow.changed();
    }
  }

  /// The helper's admission of the selected plan (up to minutes). Asks first
  /// without the erase confirmation; if the plan erases systems, asks again
  /// with it so the helper lists them: the Summary shows that list for the
  /// user's consent. Returns the helper error, or null (also when the answer
  /// is dropped because the plan changed meanwhile).
  Future<HelperException?> validate() async {
    final selection = state.selectedManualV2;
    final fingerprint = _flow.systemsFingerprint;
    if (selection == null || _validating || _flow.isConfirming) return null;
    if (fingerprint == null) return const HelperException('INVALID_REQUEST');
    final generation = _generation;
    final revision = state.diskSelectionRevision;
    _validating = true;
    _flow.changed();
    try {
      ManualV2Validation answer;
      try {
        answer = await _flow.read(
          () => _flow.helperV2.validateManualPlanV2(
            selection.plan,
            systemsFingerprint: fingerprint,
          ),
        );
      } on HelperException catch (error) {
        if (ManualV2Refusal.parse(error.code, error.message)?.code !=
            'erase_systems') {
          rethrow;
        }
        answer = await _flow.read(
          () => _flow.helperV2.validateManualPlanV2(
            selection.plan,
            systemsFingerprint: fingerprint,
            eraseSystems: true,
          ),
        );
      }
      if (!_live(generation) ||
          revision != state.diskSelectionRevision ||
          !identical(selection, state.selectedManualV2) ||
          fingerprint != _flow.systemsFingerprint) {
        return null;
      }
      selection
        ..validation = answer
        ..validatedSystems = fingerprint;
      return null;
    } on HelperException catch (error) {
      if (!_live(generation) || revision != state.diskSelectionRevision) {
        return null;
      }
      final code = ManualV2Refusal.parse(error.code, error.message)?.code;
      if (code == 'esp_space' || code == 'esp_unusable') _espTooFull = true;
      return error;
    } finally {
      if (_live(generation)) {
        _validating = false;
        _flow.changed();
      }
    }
  }
}
