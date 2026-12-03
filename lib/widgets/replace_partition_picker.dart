import 'package:flutter/material.dart';
import '../models/gpt_disk_snapshot.dart';
import '../models/replace_candidate.dart';
import '../models/replace_installation_plan.dart';
import '../services/helper_client.dart';
import '../state/installer_state.dart';
import '../theme/app_theme.dart';
import 'helper_error_text.dart';
import 'nebula_ui.dart';

/// A candidate the helper validated into a plan, and whether the user has
/// ticked the second confirmation for exactly that plan.
final class ReplaceSelection {
  const ReplaceSelection(
    this.candidate,
    this.plan, {
    this.others = const [],
    this.acknowledged = false,
  });
  final ReplaceCandidate candidate;

  /// The disk's other partitions, to name what this system also uses.
  final List<ReplaceCandidate> others;
  final ReplaceInstallationPlan plan;
  final bool acknowledged;

  ReplaceSelection withAcknowledged(bool value) =>
      ReplaceSelection(candidate, plan, others: others, acknowledged: value);
}

/// "12.0 GiB" from one GiB up, whole MiB below (as the other confirmations).
String replaceSize(int bytes) => bytes >= 1073741824
    ? '${(bytes / 1073741824).toStringAsFixed(1)} GiB'
    : '${(bytes / 1048576).toStringAsFixed(0)} MiB';

/// How the user names the partition: what it holds, and its slot number.
String replaceLabel(ReplaceCandidate candidate) {
  final name = candidate.system?.name ?? candidate.label;
  return name == null ? '#${candidate.number}' : '$name #${candidate.number}';
}

/// The old Fedora/Ro-ASD folder cannot be proven to belong to the replaced
/// partition: the backend refuses, so the user is told before.
bool replaceFedoraTaken(ReplaceInstallationPlan plan) => plan.leftovers.any(
  (l) =>
      l.directory.toLowerCase() == 'fedora' &&
      l.action == ReplaceLeftoverAction.keep,
);

/// Sizes of what the freed range will hold.
List<String> replaceLayoutLines(
  InstallerState state,
  ReplaceInstallationPlan plan,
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

/// What happens to each boot-loader folder of the removed system.
List<String> replaceLeftoverLines(
  InstallerState state,
  ReplaceInstallationPlan plan,
) => [
  for (final leftover in plan.leftovers)
    state.t(
      switch (leftover.action) {
        ReplaceLeftoverAction.delete => 'replace_leftover_delete',
        ReplaceLeftoverAction.hide => 'replace_leftover_hide',
        ReplaceLeftoverAction.keep => 'replace_leftover_keep',
      },
      {'name': leftover.directory},
    ),
];

/// Extra warnings when the partition holds an operating system.
List<String> replaceSystemWarnings(
  InstallerState state,
  ReplaceCandidate candidate,
) {
  final system = candidate.system;
  if (system == null) return const [];
  return [
    state.t('replace_os_warning', {'system': system.name}),
    if (system.kind == 'windows') state.t('replace_windows_firmware_note'),
  ];
}

/// What else the removed system touches: the partition its /boot lives on
/// (kept), and old Ro-ASD partitions that stay.
List<String> replaceNoteLines(InstallerState state, ReplaceSelection s) {
  final linked = s.candidate.linkedBoot;
  final boot = linked == null
      ? null
      : s.others
            .where((o) => o.number != s.candidate.number && o.fsUuid == linked)
            .firstOrNull;
  final old = [
    for (final o in s.others)
      if (o.number != s.candidate.number &&
          (o.label?.startsWith('RoASD_') ?? false))
        '#${o.number} ${o.label}',
  ];
  return [
    if (linked != null)
      boot == null
          ? state.t('replace_linked_boot_missing')
          : state.t('replace_linked_boot', {'n': '${boot.number}'}),
    if (old.isNotEmpty) state.t('replace_kept_roasd', {'list': old.join(', ')}),
  ];
}

/// Lists the disk's partitions, greys out those that cannot be replaced (with
/// the reason) and asks the helper for the plan of the one the user picks.
class ReplacePartitionPicker extends StatefulWidget {
  const ReplacePartitionPicker({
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
  final ReplaceSelection? selection;
  final ValueChanged<ReplaceSelection?> onSelection;
  final bool enabled;
  @override
  State<ReplacePartitionPicker> createState() => _ReplacePartitionPickerState();
}

class _ReplacePartitionPickerState extends State<ReplacePartitionPicker> {
  GptDiskSnapshot? _snapshot;
  ReplaceCandidates? _candidates;
  int? _revision, _validating;
  bool _loading = false;
  InstallerState get state => widget.state;
  bool get _current =>
      _candidates != null && _revision == state.diskSelectionRevision;

  /// The ticked plan must be the one the state currently holds.
  ReplaceSelection? get _selection {
    final selection = widget.selection;
    return selection != null &&
            identical(selection.plan, state.selectedReplacePlan)
        ? selection
        : null;
  }

  Future<void> _scan() async {
    final fingerprint = widget.systemsFingerprint;
    if (_loading ||
        _validating != null ||
        !widget.enabled ||
        fingerprint == null ||
        state.selectedDisk.isEmpty) {
      return;
    }
    state.clearConfirmation();
    state.notifyListeners();
    widget.onSelection(null);
    final revision = state.diskSelectionRevision, path = state.selectedDisk;
    setState(() {
      _loading = true;
      _candidates = null;
      _snapshot = null;
    });
    try {
      final snapshot = await widget.helper.probeFreeSpace(path);
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'replace' ||
          state.selectedDisk != path) {
        return;
      }
      if (snapshot.device.path != path) {
        throw const HelperException('DEVICE_CHANGED');
      }
      final candidates = await widget.helper.describeReplaceCandidates(
        snapshot,
      );
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'replace' ||
          state.selectedDisk != path) {
        return;
      }
      _snapshot = snapshot;
      _candidates = candidates;
      _revision = revision;
    } on HelperException catch (error) {
      if (mounted && state.diskSelectionRevision == revision) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(helperErrorText(state, error))));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _choose(ReplaceCandidate candidate) async {
    final fingerprint = widget.systemsFingerprint;
    final snapshot = _snapshot;
    if (!_current ||
        snapshot == null ||
        fingerprint == null ||
        !widget.enabled ||
        _validating != null ||
        !candidate.selectable ||
        state.installationActive) {
      return;
    }
    // Any earlier choice is void from here on, whatever the answer is.
    state.clearConfirmation();
    state.notifyListeners();
    widget.onSelection(null);
    final revision = state.diskSelectionRevision;
    _revision = revision;
    setState(() => _validating = candidate.number);
    try {
      final plan = await widget.helper.validateReplacePlan(
        snapshot,
        candidate,
        systemsFingerprint: fingerprint,
      );
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.partitionMethod != 'replace' ||
          !state.selectReplacePlan(plan)) {
        return;
      }
      _revision = state.diskSelectionRevision;
      widget.onSelection(
        ReplaceSelection(
          candidate,
          plan,
          others: _candidates?.candidates ?? const [],
        ),
      );
    } on HelperException catch (error) {
      if (mounted && state.diskSelectionRevision == revision) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(helperErrorText(state, error))));
      }
    } finally {
      if (mounted) setState(() => _validating = null);
    }
  }

  Widget _row(ReplaceCandidate candidate, ReplaceSelection? selection) {
    final theme = Theme.of(context);
    final muted = context.installerVisuals.mutedForeground;
    final selectable = candidate.selectable && widget.enabled;
    final chosen = selection?.candidate.number == candidate.number;
    final name = candidate.system?.name ?? candidate.label;
    final used = candidate.usedBytes == null
        ? state.t('replace_used_unreadable')
        : state.t('replace_used', {'used': replaceSize(candidate.usedBytes!)});
    final detail = [
      if (candidate.fileSystem != null) candidate.fileSystem!,
      replaceSize(candidate.sizeBytes),
      used,
    ].join(' · ');
    final reason = candidate.reason;
    final color = candidate.selectable ? null : theme.disabledColor;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: ValueKey('replace-row-${candidate.number}'),
        borderRadius: BorderRadius.circular(14),
        onTap: selectable ? () => _choose(candidate) : null,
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
                          state.t('replace_reason_${reason.wire}'),
                          key: ValueKey('replace-reason-${candidate.number}'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: color,
                            height: 1.4,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (_validating == candidate.number)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _summary(ReplaceSelection selection) {
    final plan = selection.plan, candidate = selection.candidate;
    final theme = Theme.of(context);
    final taken = replaceFedoraTaken(plan);
    final warnings = [
      ...replaceSystemWarnings(state, candidate),
      ...replaceNoteLines(state, selection),
    ];
    Widget lines(List<String> items, {Color? color}) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in items)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              line,
              style: theme.textTheme.bodySmall?.copyWith(
                color: color,
                height: 1.4,
              ),
            ),
          ),
      ],
    );
    return Column(
      key: const ValueKey('replace-summary'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 14),
        Text(
          state.t('replace_layout_title'),
          style: theme.textTheme.titleSmall,
        ),
        lines(replaceLayoutLines(state, plan)),
        if (plan.leftovers.isNotEmpty) ...[
          const SizedBox(height: 10),
          lines(replaceLeftoverLines(state, plan)),
        ],
        if (warnings.isNotEmpty) ...[
          const SizedBox(height: 10),
          lines(warnings, color: Colors.orangeAccent),
        ],
        if (taken) ...[
          const SizedBox(height: 10),
          Text(
            state.t('replace_fedora_taken'),
            key: const ValueKey('replace-fedora-taken'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
              height: 1.4,
            ),
          ),
        ],
        Material(
          type: MaterialType.transparency,
          child: CheckboxListTile(
            key: const ValueKey('replace-confirm-check'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: selection.acknowledged && !taken,
            title: Text(
              state.t('replace_confirm_check', {
                'label': replaceLabel(candidate),
                'size': replaceSize(candidate.sizeBytes),
              }),
            ),
            onChanged: !widget.enabled || taken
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(state.t('replace_guide'), style: theme.textTheme.bodySmall),
        const SizedBox(height: 12),
        NebulaSecondaryButton(
          label: state.t(
            _loading ? 'disk_free_space_loading' : 'disk_free_space_probe',
          ),
          icon: Icons.search_rounded,
          onPressed:
              _loading ||
                  _validating != null ||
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
                state.t('replace_esp_two'),
                key: const ValueKey('replace-esp-two'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            )
          else
            for (final candidate in candidates.candidates)
              _row(candidate, selection),
          if (selection != null) _summary(selection),
        ],
      ],
    );
  }
}
