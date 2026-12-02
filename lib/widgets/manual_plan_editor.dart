import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/gpt_disk_snapshot.dart';
import '../models/manual_candidate.dart';
import '../models/manual_installation_plan.dart';
import '../services/helper_client.dart';
import '../state/installer_state.dart';
import 'nebula_ui.dart';

/// What a manual plan does to existing partitions, as text keys.
List<String> manualPlanWarnings(ManualInstallationPlan plan) => [
  if (!plan.boot.isNew || !plan.root.isNew) 'manual_root_warning',
  if (!plan.esp.isNew)
    plan.esp.formatOnInstall ? 'manual_esp_warning' : 'manual_reuse_warning',
  if (plan.parts.every((part) => part.isNew)) 'manual_new_only',
];

/// An editor for typed role selections; legacy partition maps are never read.
class ManualPlanEditor extends StatefulWidget {
  const ManualPlanEditor({
    super.key,
    required this.state,
    required this.helper,
    this.enabled = true,
  });
  final InstallerState state;
  final HelperClient helper;
  final bool enabled;
  @override
  State<ManualPlanEditor> createState() => _ManualPlanEditorState();
}

class _ManualPlanEditorState extends State<ManualPlanEditor> {
  GptDiskSnapshot? _snapshot;
  Map<int, ManualCandidate> _candidates = const {};
  int? _revision;
  bool _loading = false, _invalid = false, _formatEsp = false;
  static const _roles = ['esp', 'boot', 'root'];
  final _selected = <String, String?>{for (final role in _roles) role: null};
  final _start = {for (final role in _roles) role: TextEditingController()};
  final _size = {for (final role in _roles) role: TextEditingController()};

  /// Roles whose range the user typed, as opposed to a suggested one.
  final _typed = <String>{};
  InstallerState get state => widget.state;
  bool get _current =>
      _snapshot != null && _revision == state.diskSelectionRevision;
  @override
  void dispose() {
    for (final controller in [..._start.values, ..._size.values]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _scan() async {
    if (_loading || !widget.enabled || state.selectedDisk.isEmpty) return;
    state.clearConfirmation();
    state.notifyListeners();
    final revision = state.diskSelectionRevision, path = state.selectedDisk;
    setState(() {
      _loading = true;
      _snapshot = null;
      _invalid = false;
    });
    try {
      final snapshot = await widget.helper.probeFreeSpace(path);
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'manual' ||
          state.selectedDisk != path) {
        return;
      }
      // Even injected clients cannot substitute another disk's inventory.
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      // Display only; nothing is offered without it.
      final candidates = snapshot.partitions.any(ManualCandidate.possible)
          ? await widget.helper.describeManualCandidates(snapshot)
          : const <int, ManualCandidate>{};
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'manual' ||
          state.selectedDisk != path) {
        return;
      }
      _snapshot = snapshot;
      _candidates = candidates;
      _revision = revision;
      _formatEsp = false;
      _selectDefaults();
      _publish();
    } on HelperException catch (error) {
      if (mounted && state.diskSelectionRevision == revision) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${state.t('helper_error')} (${error.code})')),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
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
    for (final role in _roles) {
      _selected[role] = null;
    }
    final esp = _options(
      'esp',
    ).entries.where((e) => e.key.startsWith('existing:') && e.value.usable);
    if (esp.isNotEmpty) _selected['esp'] = esp.first.key;
    // An ESP that could not be read may well be the right one: no suggestion.
    final undecided = _unreadEsp != null;
    final open = _roles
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
          _roles.any(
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
    final roles = _roles.where((role) => _selected[role] == selected).toList();
    while (true) {
      final free = [(gapStart, gapEnd)];
      for (final role in roles.where(_typed.contains)) {
        final start = int.tryParse(_start[role]!.text);
        final size = int.tryParse(_size[role]!.text);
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
        _start[role]!.text = '${range.$1}';
        _size[role]!.text = '${range.$2 - range.$1}';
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
    final start = int.parse(_start[role]!.text),
        size = int.parse(_size[role]!.text);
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
    if (!_current || !widget.enabled || state.installationActive) return;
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
    setState(() {});
  }

  Widget _role(String role) {
    final options = _options(role);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(switch (role) {
          'esp' => 'EFI · /boot/efi · FAT32',
          'boot' => 'Boot · /boot · ext4',
          _ => 'Root · / · Btrfs',
        }),
        // Without candidates a dropdown cannot open; say what to do instead.
        if (options.values.every((option) => !option.usable))
          Text(state.t('manual_no_target'), key: ValueKey('manual-$role-none')),
        if (role == 'esp' && _unreadEsp != null)
          Text(_unreadEsp!, key: const ValueKey('manual-esp-unread')),
        if (options.isNotEmpty)
          DropdownButton<String>(
            key: ValueKey('manual-$role'),
            isExpanded: true,
            itemHeight: null, // Wrap: the end of the line says why not.
            value: _selected[role],
            hint: Text(state.t('manual_choose_target')),
            items: options.entries
                .map(
                  (entry) => DropdownMenuItem(
                    value: entry.key,
                    enabled: entry.value.usable,
                    child: Text(
                      entry.value.text,
                      style: entry.value.usable
                          ? null
                          : TextStyle(color: Theme.of(context).disabledColor),
                    ),
                  ),
                )
                .toList(),
            onChanged: !widget.enabled
                ? null
                : (value) {
                    if (value == _selected[role]) return;
                    _selected[role] = value;
                    _typed.remove(role);
                    if (role == 'esp') _formatEsp = false;
                    _layOutGap(value);
                    _publish();
                  },
          ),
        if (_selected[role]?.startsWith('gap:') == true) ...[
          // Room for the floating field labels below the dropdown's line.
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              for (final entry in {
                'start': _start[role]!,
                'size': _size[role]!,
              }.entries)
                SizedBox(
                  width: 155,
                  child: TextField(
                    key: ValueKey('manual-$role-${entry.key}'),
                    enabled: widget.enabled,
                    controller: entry.value,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(10),
                    ],
                    decoration: InputDecoration(
                      labelText: state.t('manual_${entry.key}'),
                    ),
                    onChanged: (_) {
                      _typed.add(role);
                      _publish();
                    },
                  ),
                ),
            ],
          ),
        ],
        if (role == 'esp' && _selected[role]?.startsWith('existing:') == true)
          Material(
            type: MaterialType.transparency,
            child: CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _formatEsp,
              title: Text(state.t('manual_format_esp')),
              onChanged: !widget.enabled
                  ? null
                  : (value) {
                      _formatEsp = value == true;
                      _publish();
                    },
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 12),
      Text(
        state.t('manual_guide_title'),
        style: Theme.of(context).textTheme.titleSmall,
      ),
      for (final part in ['efi', 'boot', 'root', 'warning'])
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(state.t('manual_guide_$part')),
        ),
      const SizedBox(height: 12),
      NebulaSecondaryButton(
        label: state.t(
          _loading ? 'disk_free_space_loading' : 'disk_free_space_probe',
        ),
        icon: Icons.search_rounded,
        onPressed: _loading || !widget.enabled ? null : _scan,
      ),
      if (_current) ...[
        for (final role in _roles) _role(role),
        const SizedBox(height: 8),
        if (!_invalid && state.selectedManualPlan != null)
          Text(
            manualPlanWarnings(
              state.selectedManualPlan!,
            ).map(state.t).join('\n'),
          ),
        if (_invalid)
          Text(
            state.t('manual_invalid'),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
    ],
  );
}
