import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_candidate.dart';
import '../../models/manual_installation_plan.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import 'disk_flow_controller.dart';

/// The manual question without widgets: scan the disk, choose a target for
/// each role (an existing partition or a range in a free gap) and publish the
/// plan those choices make.
///
/// Moved verbatim from `_ManualPlanEditorState`: `mounted` became "not
/// disposed and not reset since" ([reset] replaces the editor being
/// disposed), `setState` became [DiskFlowController.changed], `widget.x` the
/// controller's field (`enabled` is `!isConfirming`, as the screen passed it)
/// and helper reads go through [DiskFlowController.read]. The start and size
/// of each role live here as the strings the editor's fields showed; the
/// editor copies them into its fields. Errors the editor showed are
/// returned instead.
class ManualFlow implements MethodFlow {
  ManualFlow(this._flow);
  final DiskFlowController _flow;
  InstallerState get state => _flow.state;

  static const roles = ['esp', 'boot', 'root'];

  GptDiskSnapshot? _snapshot;
  Map<int, ManualCandidate> _candidates = const {};
  int? _revision;
  bool _loading = false, _invalid = false, _formatEsp = false;
  final _selected = <String, String?>{for (final role in roles) role: null};
  final _start = <String, String>{for (final role in roles) role: ''};
  final _size = <String, String>{for (final role in roles) role: ''};

  /// Roles whose range the user typed, as opposed to a suggested one.
  final _typed = <String>{};
  // Bumped by [reset]: an answer for an earlier generation is dropped.
  int _generation = 0;

  bool get loading => _loading;
  bool get invalid => _invalid;
  bool get formatEsp => _formatEsp;

  /// The scanned disk, null unless read for the current revision.
  GptDiskSnapshot? get snapshot => _current ? _snapshot : null;
  Map<int, ManualCandidate> get candidates => _candidates;
  String? selected(String role) => _selected[role];
  String start(String role) => _start[role]!;
  String size(String role) => _size[role]!;
  bool typed(String role) => _typed.contains(role);
  Map<String, ({String text, bool usable})> options(String role) =>
      _options(role);
  String? get unreadEsp => _unreadEsp;

  bool get _current =>
      _snapshot != null && _revision == state.diskSelectionRevision;

  bool _live(int generation) => !_flow.disposed && generation == _generation;

  /// Does not notify, like the other method flows: it runs inside the
  /// state's notification, which views already listen to.
  @override
  void reset() {
    _generation++;
    _snapshot = null;
    _candidates = const {};
    _revision = null;
    _loading = false;
    _invalid = false;
    _formatEsp = false;
    for (final role in roles) {
      _selected[role] = null;
      _start[role] = '';
      _size[role] = '';
    }
    _typed.clear();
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
    _snapshot = null;
    _invalid = false;
    _flow.changed();
    try {
      final snapshot = await _flow.read(
        () => _flow.helperV2.probeFreeSpace(path),
      );
      if (!_live(generation) ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'manual' ||
          state.selectedDisk != path) {
        return null;
      }
      // Even injected clients cannot substitute another disk's inventory.
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      // Display only; nothing is offered without it.
      final candidates = snapshot.partitions.any(ManualCandidate.possible)
          ? await _flow.read(
              () => _flow.helperV2.describeManualCandidates(snapshot),
            )
          : const <int, ManualCandidate>{};
      if (!_live(generation) ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'manual' ||
          state.selectedDisk != path) {
        return null;
      }
      _snapshot = snapshot;
      _candidates = candidates;
      _revision = revision;
      _formatEsp = false;
      _selectDefaults();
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

  int get _sectorsPerMiB => 1048576 ~/ _snapshot!.logicalSectorBytes;
  (int, int) _gapMiB(int index) {
    final gap = _snapshot!.freeExtents[index];
    return (
      (gap.startSector + _sectorsPerMiB - 1) ~/ _sectorsPerMiB,
      (gap.endSector + 1) ~/ _sectorsPerMiB,
    );
  }

  int _minMiB(String role) =>
      ManualInstallationPlan.minimumBytesOf(
        ManualPartitionRole.values.byName(role),
      ) ~/
      1048576;

  /// Choosing an existing partition for boot or root means erasing it, so only
  /// the user does that; by default they go to free space or stay empty. An
  /// existing ESP is preselected because it is kept, not formatted.
  void _selectDefaults() {
    _typed.clear();
    for (final role in roles) {
      _selected[role] = null;
    }
    final esp = _options(
      'esp',
    ).entries.where((e) => e.key.startsWith('existing:') && e.value.usable);
    if (esp.isNotEmpty) _selected['esp'] = esp.first.key;
    // An ESP that could not be read may well be the right one: no suggestion.
    final undecided = _unreadEsp != null;
    final open = roles
        .where(
          (role) => _selected[role] == null && !(role == 'esp' && undecided),
        )
        .toList();
    final total = open.fold(0, (sum, role) => sum + _minMiB(role));
    final left = [
      for (var i = 0; i < _snapshot!.freeExtents.length; i++)
        _gapMiB(i).$2 - _gapMiB(i).$1,
    ];
    final together = left.indexWhere((size) => size >= total);
    // Largest role first, so a small one cannot take the only gap it needs.
    for (final role in open.reversed) {
      final gap = together >= 0
          ? together
          : left.indexWhere((size) => size >= _minMiB(role));
      if (gap < 0) continue;
      left[gap] -= _minMiB(role);
      _selected[role] = 'gap:$gap';
    }
    _selected.values.toSet().forEach(_layOutGap);
  }

  bool _tooSmall(String role, int number) {
    final p = _snapshot!.partitions.firstWhere((p) => p.number == number);
    return (p.endSector - p.startSector + 1) * _snapshot!.logicalSectorBytes <
        _minMiB(role) * 1048576;
  }

  /// The line of an ESP that could not be read, while no ESP is chosen.
  String? get _unreadEsp {
    if (_selected['esp'] != null) return null;
    for (final entry in _options('esp').entries) {
      if (!entry.key.startsWith('existing:')) continue;
      final number = int.parse(entry.key.split(':').last);
      if (_tooSmall('esp', number)) continue;
      if (const {
        ManualCandidateState.unknown,
        ManualCandidateState.busy,
      }.contains(_candidates[number]!.state)) {
        return entry.value.text;
      }
    }
    return null;
  }

  /// Filesystem and label, then why it cannot be chosen if the helper would
  /// refuse it. The label is disk content: isolated, so that its direction
  /// cannot rearrange the rest of the line.
  String _content(String role, ManualCandidate candidate) {
    final fileSystem = candidate.fileSystem;
    final unsupported = state.t('manual_fs_unusable', {
      'types': role == 'esp' ? 'FAT32' : 'ext4, XFS, Btrfs',
    });
    return [
      ...switch (candidate.state) {
        ManualCandidateState.known => [fileSystem!],
        ManualCandidateState.unrecognized => [
          state.t('manual_fs_none'),
          unsupported,
        ],
        ManualCandidateState.unknown => [
          state.t('manual_fs_unknown'),
          state.t('manual_fs_unverified'),
        ],
        ManualCandidateState.busy => [state.t('manual_fs_busy')],
      },
      if (candidate.label != null) '“\u2068${candidate.label}\u2069”',
      if (fileSystem != null && !candidate.usable)
        switch (fileSystem) {
          // The type is right, but it was not confirmed: several disks, damage,
          // or a check that could not run.
          'btrfs' when role != 'esp' => state.t('manual_fs_btrfs'),
          'ext4' || 'xfs' when role != 'esp' => state.t('manual_fs_unverified'),
          _ => unsupported,
        },
    ].join(' · ');
  }

  Map<String, ({String text, bool usable})> _options(String role) {
    final snapshot = _snapshot!;
    final options = <String, ({String text, bool usable})>{};
    final type = ManualInstallationPlan.typeGuidOf(
      ManualPartitionRole.values.byName(role),
    );
    final minMiB = _minMiB(role);
    for (final p in snapshot.partitions) {
      if (p.typeGuid != type ||
          roles.any(
            (other) =>
                other != role && _selected[other] == 'existing:${p.number}',
          ) ||
          p.attributesHex != '0000000000000000') {
        continue;
      }
      final small = _tooSmall(role, p.number);
      // Windows often makes a 100 MiB ESP: say why it is not offered. Every
      // Linux partition is a boot or root candidate, so those stay hidden.
      if (small && role != 'esp') continue;
      final suffix = RegExp(r'[0-9]$').hasMatch(snapshot.device.path)
          ? 'p'
          : '';
      final size =
          ((p.endSector - p.startSector + 1) *
                  snapshot.logicalSectorBytes /
                  1048576)
              .toStringAsFixed(0);
      final candidate = _candidates[p.number]!;
      options['existing:${p.number}'] = (
        text:
            '${snapshot.device.path}$suffix${p.number} · $size MiB · '
            '${small ? state.t('manual_too_small', {'size': '$minMiB'}) : _content(role, candidate)}',
        usable: candidate.usable && !small,
      );
    }
    for (var i = 0; i < snapshot.freeExtents.length; i++) {
      final (start, end) = _gapMiB(i);
      if (end - start < minMiB) continue;
      options['gap:$i'] = (
        text: '${state.t('manual_new')} · $start–$end MiB',
        usable: true,
      );
    }
    return options;
  }

  /// Suggested ranges for the roles placed in one gap: ESP, boot, root = rest.
  /// Typed ranges stay where they are, unless nothing fits beside them.
  void _layOutGap(String? selected) {
    if (selected == null || !selected.startsWith('gap:')) return;
    final (gapStart, gapEnd) = _gapMiB(int.parse(selected.split(':').last));
    final roles = ManualFlow.roles
        .where((role) => _selected[role] == selected)
        .toList();
    while (true) {
      final free = [(gapStart, gapEnd)];
      for (final role in roles.where(_typed.contains)) {
        final start = int.tryParse(_start[role]!);
        final size = int.tryParse(_size[role]!);
        if (start != null && size != null) _take(free, start, start + size);
      }
      final ranges = <String, (int, int)>{};
      var fits = true;
      for (final role in roles.where((role) => !_typed.contains(role))) {
        final minimum = _minMiB(role);
        final open = free.where((r) => r.$2 - r.$1 >= minimum).toList();
        if (open.isEmpty) {
          fits = false;
          break;
        }
        final (start, end) = role == 'root'
            ? open.reduce((a, b) => b.$2 - b.$1 > a.$2 - a.$1 ? b : a)
            : open.reduce((a, b) => b.$2 - b.$1 < a.$2 - a.$1 ? b : a);
        ranges[role] = (start, role == 'root' ? end : start + minimum);
        _take(free, start, ranges[role]!.$2);
      }
      if (!fits && roles.any(_typed.contains)) {
        _typed.removeAll(roles);
        continue;
      }
      ranges.forEach((role, range) {
        _start[role] = '${range.$1}';
        _size[role] = '${range.$2 - range.$1}';
      });
      return;
    }
  }

  static void _take(List<(int, int)> free, int start, int end) {
    for (var i = free.length - 1; i >= 0; i--) {
      final (from, to) = free[i];
      if (end <= from || start >= to) continue;
      free.replaceRange(i, i + 1, [
        if (start > from) (from, start),
        if (end < to) (end, to),
      ]);
    }
  }

  ManualPartitionChoice _choice(String role) {
    final selected = _selected[role];
    if (selected == null) throw const FormatException('Missing role');
    if (selected.startsWith('existing:')) {
      return ManualPartitionChoice.existing(
        number: int.parse(selected.split(':').last),
        formatOnInstall: role != 'esp' || _formatEsp,
      );
    }
    final start = int.parse(_start[role]!), size = int.parse(_size[role]!);
    if (start < 0 ||
        size <= 0 ||
        start > maximumSnapshotBytes ~/ 1048576 ||
        size > maximumSnapshotBytes ~/ 1048576) {
      throw const FormatException('Invalid range');
    }
    return ManualPartitionChoice.create(
      startSector: start * _sectorsPerMiB,
      endSector: (start + size) * _sectorsPerMiB - 1,
    );
  }

  void _publish() {
    if (!_current || _flow.isConfirming || state.installationActive) return;
    try {
      final plan = ManualInstallationPlan.build(
        snapshot: _snapshot!,
        esp: _choice('esp'),
        boot: _choice('boot'),
        root: _choice('root'),
      );
      if (!state.selectManualPlan(plan)) return;
      _invalid = false;
    } on FormatException {
      state.clearConfirmation();
      state.notifyListeners();
      _invalid = true;
    }
    _revision = state.diskSelectionRevision;
    _flow.changed();
  }

  /// A role's target: the old dropdown's `onChanged`.
  void choose(String role, String? value) {
    if (value == _selected[role]) return;
    _selected[role] = value;
    _typed.remove(role);
    if (role == 'esp') _formatEsp = false;
    _layOutGap(value);
    _publish();
  }

  /// A typed start or size: the old text field's `onChanged`.
  void type(String role, String field, String text) {
    switch (field) {
      case 'start':
        _start[role] = text;
      case 'size':
        _size[role] = text;
      default:
        throw ArgumentError.value(field, 'field');
    }
    _typed.add(role);
    _publish();
  }

  /// The "format the EFI partition" tick: the old checkbox's `onChanged`.
  void setFormatEsp(bool value) {
    _formatEsp = value;
    _publish();
  }
}
