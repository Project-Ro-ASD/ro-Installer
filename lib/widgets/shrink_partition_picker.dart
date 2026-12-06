import 'package:flutter/material.dart';
import '../models/gpt_disk_snapshot.dart';
import '../models/shrink_candidate.dart';
import '../models/shrink_installation_plan.dart';
import '../services/helper_client.dart';
import '../state/installer_state.dart';
import '../theme/app_theme.dart';
import 'helper_error_text.dart';
import 'nebula_ui.dart';
import 'replace_partition_picker.dart' show replaceSize;

const _gibibyte = 1073741824;

/// A candidate, the Ro-ASD size the user picked, the plan the helper made for
/// exactly that, and whether the backup box is ticked for that plan.
final class ShrinkSelection {
  const ShrinkSelection(
    this.candidate,
    this.plan, {
    required this.roBytes,
    this.acknowledged = false,
  });
  final ShrinkCandidate candidate;
  final ShrinkInstallationPlan plan;
  final int roBytes;
  final bool acknowledged;

  ShrinkSelection withAcknowledged(bool value) =>
      ShrinkSelection(candidate, plan, roBytes: roBytes, acknowledged: value);
}

/// How the user names the partition: what it holds, and its slot number.
String shrinkLabel(ShrinkCandidate candidate) {
  final name = candidate.system?.name ?? candidate.label;
  return name == null ? '#${candidate.number}' : '$name #${candidate.number}';
}

/// The text key for a refusal. A dirty or hibernated Linux has its own wording;
/// the Windows ones (chkdsk, Fast Startup) are shown for NTFS rows only.
String shrinkReasonKey(ShrinkCandidate candidate) {
  final reason = candidate.reason!;
  final linux =
      !candidate.isNtfs &&
      (reason == ShrinkReason.dirty || reason == ShrinkReason.hibernated);
  return 'shrink_reason_${reason.wire}${linux ? '_linux' : ''}';
}

/// The file system as shown on a row, e.g. `NTFS`; null when none was read.
String? shrinkFileSystemLabel(ShrinkCandidate candidate) {
  final fs = candidate.fileSystem;
  return fs == null || fs.isEmpty ? null : fs.toUpperCase();
}

/// The Windows recovery partition type; it must stay where it is.
const shrinkRecoveryTypeGuid = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac';

/// A recovery partition is the next one on the disk after partition [number].
bool shrinkRecoveryFollows(GptDiskSnapshot snapshot, int number) {
  final index = snapshot.partitions.indexWhere((p) => p.number == number);
  if (index < 0) return false;
  final start = snapshot.partitions[index].startSector;
  final later = snapshot.partitions.where((p) => p.startSector > start).toList()
    ..sort((a, b) => a.startSector.compareTo(b.startSector));
  return later.isNotEmpty && later.first.typeGuid == shrinkRecoveryTypeGuid;
}

/// Sizes of what the freed range will hold.
List<String> shrinkLayoutLines(
  InstallerState state,
  ShrinkInstallationPlan plan,
) {
  final sector = plan.snapshot.logicalSectorBytes;
  String size(int start, int end) => replaceSize((end - start + 1) * sector);
  final esp = plan.manual.esp;
  return [
    esp.isNew
        ? state.t('replace_layout_esp_new', {
            'size': size(esp.startSector, esp.endSector),
          })
        : state.t('replace_layout_esp_kept', {
            'number': '${esp.number}',
            'size': size(esp.startSector, esp.endSector),
          }),
    state.t('replace_layout_boot', {
      'size': size(plan.manual.boot.startSector, plan.manual.boot.endSector),
    }),
    state.t('replace_layout_root', {
      'size': size(plan.manual.root.startSector, plan.manual.root.endSector),
    }),
  ];
}

/// Notes that go with the plan, in the summary and the confirmation.
List<String> shrinkNoteLines(InstallerState state, ShrinkSelection s) => [
  if (s.candidate.resumable) state.t('shrink_resume_note'),
  if (s.candidate.isNtfs &&
      shrinkRecoveryFollows(s.plan.snapshot, s.candidate.number))
    state.t('shrink_recovery_note'),
  if (s.candidate.isNtfs) state.t('shrink_chkdsk_note'),
  // Hibernation the probe cannot see (encrypted swap, a swap file it cannot
  // read): the user confirms no Linux system is hibernated.
  if (!s.candidate.isNtfs) state.t('shrink_linux_hibernation_check'),
];

/// Lists the NTFS, ext4 and Btrfs partitions, greys out those that cannot be shrunk (with the
/// reason and what to do), lets the user size the Ro-ASD share and asks the
/// helper for the plan of that size.
class ShrinkPartitionPicker extends StatefulWidget {
  const ShrinkPartitionPicker({
    super.key,
    required this.state,
    required this.helper,
    required this.systemsFingerprint,
    required this.selection,
    required this.onSelection,
    this.enabled = true,
  });
  final InstallerState state;
  final HelperClient helper;

  /// The scan the user sees; null while it is not available.
  final String? systemsFingerprint;
  final ShrinkSelection? selection;
  final ValueChanged<ShrinkSelection?> onSelection;
  final bool enabled;
  @override
  State<ShrinkPartitionPicker> createState() => _ShrinkPartitionPickerState();
}

class _ShrinkPartitionPickerState extends State<ShrinkPartitionPicker> {
  GptDiskSnapshot? _snapshot;
  ShrinkCandidates? _candidates;
  ShrinkCandidate? _picked;
  int _roBytes = 0;
  int? _revision;
  bool _loading = false, _validating = false;
  final _field = TextEditingController();
  InstallerState get state => widget.state;
  bool get _current =>
      _candidates != null && _revision == state.diskSelectionRevision;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  /// The ticked plan must be the one the state currently holds.
  ShrinkSelection? get _selection {
    final selection = widget.selection;
    return selection != null &&
            identical(selection.plan, state.selectedShrinkPlan)
        ? selection
        : null;
  }

  void _void() {
    state.clearConfirmation();
    state.notifyListeners();
    widget.onSelection(null);
  }

  void _error(HelperException error, int revision) {
    if (mounted && state.diskSelectionRevision == revision) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(helperErrorText(state, error))));
    }
  }

  Future<void> _scan() async {
    final fingerprint = widget.systemsFingerprint;
    if (_loading ||
        _validating ||
        !widget.enabled ||
        fingerprint == null ||
        state.selectedDisk.isEmpty) {
      return;
    }
    _void();
    final revision = state.diskSelectionRevision, path = state.selectedDisk;
    setState(() {
      _loading = true;
      _candidates = null;
      _snapshot = null;
      _picked = null;
    });
    bool stale() =>
        !mounted ||
        state.diskSelectionRevision != revision ||
        state.partitionMethod != 'shrink' ||
        state.selectedDisk != path;
    try {
      final snapshot = await widget.helper.probeFreeSpace(path);
      if (stale()) return;
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      final candidates = await widget.helper.describeShrinkCandidates(snapshot);
      if (stale()) return;
      _snapshot = snapshot;
      _candidates = candidates;
      _revision = revision;
    } on HelperException catch (error) {
      _error(error, revision);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _pick(ShrinkCandidate candidate) {
    if (!_current ||
        !widget.enabled ||
        _validating ||
        !candidate.selectable ||
        state.installationActive) {
      return;
    }
    // Any earlier choice is void from here on.
    _void();
    _revision = state.diskSelectionRevision;
    setState(() {
      _picked = candidate;
      _roBytes = clampRoBytes(candidate, candidate.roDefaultBytes!);
      _field.text = _gib(_roBytes);
    });
  }

  String _gib(int bytes) => (bytes / _gibibyte).toStringAsFixed(1);

  /// A new size makes any plan made for the old one void.
  void _setSize(int bytes, {bool rewriteField = true}) {
    final candidate = _picked;
    if (candidate == null) return;
    final clamped = clampRoBytes(candidate, bytes);
    if (clamped != _roBytes && widget.selection != null) {
      _void();
      _revision = state.diskSelectionRevision;
    }
    setState(() {
      _roBytes = clamped;
      if (rewriteField) _field.text = _gib(clamped);
    });
  }

  void _typed(String text) {
    final value = double.tryParse(text.trim().replaceAll(',', '.'));
    if (value == null || value.isNaN || value.isInfinite || value < 0) return;
    _setSize(
      (value * _gibibyte).clamp(0, 1 << 52).round(),
      rewriteField: false,
    );
  }

  Future<void> _plan() async {
    final fingerprint = widget.systemsFingerprint;
    final snapshot = _snapshot, candidate = _picked;
    if (!_current ||
        snapshot == null ||
        candidate == null ||
        fingerprint == null ||
        !widget.enabled ||
        _validating ||
        state.installationActive) {
      return;
    }
    _void();
    final revision = state.diskSelectionRevision;
    _revision = revision;
    final ro = clampRoBytes(candidate, _roBytes);
    setState(() => _validating = true);
    try {
      final plan = await widget.helper.validateShrinkPlan(
        snapshot,
        candidate,
        ro,
        systemsFingerprint: fingerprint,
      );
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'shrink' ||
          !state.selectShrinkPlan(plan)) {
        return;
      }
      _revision = state.diskSelectionRevision;
      widget.onSelection(ShrinkSelection(candidate, plan, roBytes: ro));
    } on HelperException catch (error) {
      _error(error, revision);
    } finally {
      if (mounted) setState(() => _validating = false);
    }
  }

  Widget _row(ShrinkCandidate candidate) {
    final theme = Theme.of(context);
    final muted = context.installerVisuals.mutedForeground;
    final selectable = candidate.selectable && widget.enabled;
    final chosen = _picked?.number == candidate.number;
    final name = candidate.system?.name ?? candidate.label;
    final used = candidate.usedBytes == null
        ? state.t('replace_used_unreadable')
        : state.t('shrink_used', {'used': replaceSize(candidate.usedBytes!)});
    final detail = [
      ?shrinkFileSystemLabel(candidate),
      replaceSize(candidate.sizeBytes),
      used,
    ].join(' · ');
    final reason = candidate.reason;
    final color = candidate.selectable ? null : theme.disabledColor;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: ValueKey('shrink-row-${candidate.number}'),
        borderRadius: BorderRadius.circular(14),
        onTap: selectable ? () => _pick(candidate) : null,
        child: Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: chosen ? Colors.purpleAccent : muted.withAlpha(60),
              width: chosen ? 2 : 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                chosen
                    ? Icons.check_circle_rounded
                    : candidate.selectable
                    ? Icons.radio_button_unchecked_rounded
                    : Icons.block_rounded,
                color: chosen ? Colors.purpleAccent : color,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name == null
                          ? '#${candidate.number}'
                          : '#${candidate.number} · $name',
                      style: theme.textTheme.titleSmall?.copyWith(color: color),
                    ),
                    Text(
                      detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: color ?? muted,
                      ),
                    ),
                    if (reason != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          state.t(shrinkReasonKey(candidate)),
                          key: ValueKey('shrink-reason-${candidate.number}'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: color,
                            height: 1.4,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _lines(List<String> items, {Color? color}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final line in items)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            line,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: color, height: 1.4),
          ),
        ),
    ],
  );

  Widget _controls(ShrinkCandidate candidate, ShrinkSelection? selection) {
    final min = candidate.roMinBytes!, max = candidate.roMaxBytes!;
    final fixed = candidate.resumable || min >= max;
    final keep =
        selection?.plan.shrunk.targetBytes ?? candidate.sizeBytes - _roBytes;
    final busy = _validating || !widget.enabled;
    return Column(
      key: const ValueKey('shrink-controls'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 14),
        MergeSemantics(
          child: Slider(
            key: const ValueKey('shrink-slider'),
            min: min.toDouble(),
            max: fixed ? min + 1.0 : max.toDouble(),
            value: _roBytes.clamp(min, fixed ? min + 1 : max).toDouble(),
            onChanged: fixed || busy ? null : (v) => _setSize(v.round()),
          ),
        ),
        Row(
          children: [
            SizedBox(
              width: 140,
              child: TextField(
                key: const ValueKey('shrink-field'),
                controller: _field,
                enabled: !fixed && !busy,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: state.t('shrink_field_label'),
                  isDense: true,
                ),
                onChanged: _typed,
                onSubmitted: (_) => _setSize(_roBytes),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                state.t('shrink_range', {
                  'min': replaceSize(min),
                  'max': replaceSize(max),
                }),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ),
        _lines([
          state.t('shrink_ro_size', {'size': replaceSize(_roBytes)}),
          state.t('shrink_keep_size', {
            'label': shrinkLabel(candidate),
            'size': replaceSize(keep),
          }),
          if (candidate.resumable) state.t('shrink_resume_note'),
          if (!candidate.isNtfs) state.t('shrink_linux_hibernation_check'),
        ]),
        const SizedBox(height: 10),
        NebulaSecondaryButton(
          key: const ValueKey('shrink-plan-button'),
          label: state.t('shrink_plan_button'),
          icon: Icons.fact_check_rounded,
          onPressed: busy || widget.systemsFingerprint == null ? null : _plan,
        ),
        if (_validating)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: LinearProgressIndicator(),
          ),
      ],
    );
  }

  Widget _summary(ShrinkSelection selection) {
    final theme = Theme.of(context);
    final notes = shrinkNoteLines(state, selection)
      ..remove(state.t('shrink_resume_note'));
    return Column(
      key: const ValueKey('shrink-summary'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 14),
        Text(
          state.t('replace_layout_title'),
          style: theme.textTheme.titleSmall,
        ),
        _lines(shrinkLayoutLines(state, selection.plan)),
        if (notes.isNotEmpty) ...[
          const SizedBox(height: 10),
          _lines(notes, color: Colors.orangeAccent),
        ],
        Material(
          type: MaterialType.transparency,
          child: CheckboxListTile(
            key: const ValueKey('shrink-backup-check'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: selection.acknowledged,
            title: Text(
              state.t('shrink_backup_check', {
                'label': shrinkLabel(selection.candidate),
              }),
            ),
            onChanged: !widget.enabled
                ? null
                : (value) => widget.onSelection(
                    selection.withAcknowledged(value == true),
                  ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final candidates = _candidates;
    final selection = _selection;
    final theme = Theme.of(context);
    final picked = _picked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(state.t('shrink_guide'), style: theme.textTheme.bodySmall),
        const SizedBox(height: 12),
        NebulaSecondaryButton(
          label: state.t(
            _loading ? 'disk_free_space_loading' : 'disk_free_space_probe',
          ),
          icon: Icons.search_rounded,
          onPressed:
              _loading ||
                  _validating ||
                  !widget.enabled ||
                  widget.systemsFingerprint == null
              ? null
              : _scan,
        ),
        if (_current && candidates != null) ...[
          if (candidates.espReason != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                state.t('shrink_reason_two_esps'),
                key: const ValueKey('shrink-esp-two'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            )
          else ...[
            for (final candidate in candidates.candidates) _row(candidate),
            if (picked != null) _controls(picked, selection),
            if (selection != null) _summary(selection),
          ],
        ],
      ],
    );
  }
}
