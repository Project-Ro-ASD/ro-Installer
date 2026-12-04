import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/disk_service.dart';
import '../services/helper_client.dart';
import '../services/helper_protocol.dart';
import '../models/approved_full_disk_plan.dart';
import '../models/detected_systems.dart';
import '../models/free_space_installation_plan.dart';
import '../models/manual_installation_plan.dart';
import '../state/installer_state.dart';
import '../theme/app_theme.dart';
import '../widgets/nebula_ui.dart';
import '../widgets/helper_error_text.dart';
import '../widgets/manual_plan_editor.dart';
import '../widgets/replace_partition_picker.dart';
import '../widgets/shrink_partition_picker.dart';

class DiskSelectionScreen extends StatefulWidget {
  const DiskSelectionScreen({super.key, this.diskService, this.helperClient});
  final DiskService? diskService;
  final HelperClient? helperClient;

  @override
  State<DiskSelectionScreen> createState() => _DiskSelectionScreenState();
}

class _DiskSelectionScreenState extends State<DiskSelectionScreen> {
  List<Map<String, dynamic>> _disks = <Map<String, dynamic>>[];
  bool _isLoading = true;
  bool _isConfirming = false;
  DiskDiscoveryResult? _discovery;
  bool _scanningFree = false;
  bool _freeLimit = false;
  List<FreeSpaceInstallationPlan> _freePlans = [];
  int? _freeRevision;
  ReplaceSelection? _replace;
  ShrinkSelection? _shrink;

  // The one scan the user sees; its fingerprint is what gets confirmed.
  DetectedSystems? _systems;
  bool _systemsLoading = false;
  bool _systemsFailed = false;
  int _systemsToken = 0;

  Future<void> _probeSystems(InstallerState state) async {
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
    setState(() {
      _systems = null;
      _systemsFailed = false;
      _systemsLoading = true;
    });
    DetectedSystems? scan;
    var failed = false;
    try {
      scan = await (widget.helperClient ?? HelperClient(protocolVersion: 2))
          .probeSystems();
    } on HelperException {
      failed = true;
    }
    if (!mounted || token != _systemsToken) return;
    setState(() {
      _systems = scan;
      _systemsFailed = failed;
      _systemsLoading = false;
    });
  }

  Future<void> _scanFreeSpace(InstallerState state) async {
    if (_scanningFree ||
        _isConfirming ||
        state.partitionMethod != 'free_space' ||
        state.selectedDisk.isEmpty) {
      return;
    }
    final path = state.selectedDisk;
    final revision = state.diskSelectionRevision;
    setState(() {
      _scanningFree = true;
      _freePlans = [];
      _freeLimit = false;
      _freeRevision = null;
    });
    try {
      final snapshot =
          await (widget.helperClient ?? HelperClient(protocolVersion: 2))
              .probeFreeSpace(path);
      if (!mounted ||
          state.diskSelectionRevision != revision ||
          state.selectedDisk != path ||
          state.partitionMethod != 'free_space') {
        return;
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
      setState(() {
        _freePlans = candidates;
        _freeLimit = snapshot.partitions.length > 30;
        _freeRevision = state.diskSelectionRevision;
      });
    } on HelperException catch (error) {
      if (mounted && state.diskSelectionRevision == revision) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${state.t('helper_error')} (${error.code})')),
        );
      }
    } finally {
      if (mounted) setState(() => _scanningFree = false);
    }
  }

  Widget _freeControls(InstallerState state) {
    final current = _freeRevision == state.diskSelectionRevision;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(state.t('disk_free_space_pick_desc')),
        const SizedBox(height: 12),
        NebulaSecondaryButton(
          label: state.t(
            _scanningFree ? 'disk_free_space_loading' : 'disk_free_space_probe',
          ),
          icon: Icons.search_rounded,
          onPressed: _scanningFree || _isConfirming
              ? null
              : () => _scanFreeSpace(state),
        ),
        if (current && _freePlans.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              state.t(
                _freeLimit ? 'disk_free_space_limit' : 'disk_free_space_empty',
              ),
            ),
          ),
        if (current && _freePlans.isNotEmpty)
          DropdownButton<FreeSpaceInstallationPlan>(
            key: const ValueKey('free-space-extent'),
            isExpanded: true,
            value: state.selectedFreeSpacePlan,
            items: _freePlans.map((plan) {
              final sector = plan.snapshot.logicalSectorBytes;
              final extent = plan.selectedExtent;
              final size =
                  ((extent.endSector - extent.startSector + 1) *
                          sector /
                          (1024 * 1024 * 1024))
                      .toStringAsFixed(1);
              final start = (extent.startSector * sector / (1024 * 1024 * 1024))
                  .toStringAsFixed(1);
              return DropdownMenuItem(
                value: plan,
                child: Text(
                  '$size GiB · $start GiB',
                  overflow: TextOverflow.ellipsis,
                ),
              );
            }).toList(),
            onChanged: (plan) {
              if (plan != null &&
                  !_isConfirming &&
                  state.selectFreeSpacePlan(plan)) {
                setState(() => _freeRevision = state.diskSelectionRevision);
              }
            },
          ),
      ],
    );
  }

  Future<void> _confirmFreeSpace(
    InstallerState state,
    DetectedSystems scan,
  ) async {
    final plan = state.selectedFreeSpacePlan;
    if (plan == null ||
        _isConfirming ||
        _scanningFree ||
        _freeRevision != state.diskSelectionRevision) {
      return;
    }
    final revision = state.diskSelectionRevision;
    setState(() => _isConfirming = true);
    final size =
        ((plan.selectedExtent.endSector - plan.selectedExtent.startSector + 1) *
                plan.snapshot.logicalSectorBytes /
                (1024 * 1024 * 1024))
            .toStringAsFixed(1);
    final confirmed = await _showDecisionDialog(
      accent: const Color(0xFF6BE7B1),
      icon: Icons.add_to_photos_rounded,
      title: state.t('disk_free_space_confirm_title'),
      message: state.t('disk_free_space_confirm_body', {
        'disk': plan.snapshot.device.path,
        'size': '$size GiB',
        'efi': '512 MiB FAT32',
      }),
      confirmLabel: state.t('disk_free_space_confirm_action'),
      cancelLabel: state.t('cancel'),
    );
    if (!mounted) return;
    setState(() => _isConfirming = false);
    if (confirmed == true &&
        identical(scan, _systems) &&
        state.confirmFreeSpacePlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
    }
  }

  Future<void> _confirmManual(
    InstallerState state,
    DetectedSystems scan,
  ) async {
    final plan = state.selectedManualPlan;
    if (plan == null || _isConfirming) return;
    final revision = state.diskSelectionRevision;
    setState(() => _isConfirming = true);
    try {
      await (widget.helperClient ?? HelperClient(protocolVersion: 2))
          .validateManualPlan(plan);
      if (!mounted ||
          revision != state.diskSelectionRevision ||
          !identical(plan, state.selectedManualPlan)) {
        return;
      }
      String describe(ManualPartitionBinding part) {
        final bytes =
            (part.endSector - part.startSector + 1) *
            plan.snapshot.logicalSectorBytes;
        final start =
            part.startSector * plan.snapshot.logicalSectorBytes / 1048576;
        final end =
            (part.endSector + 1) * plan.snapshot.logicalSectorBytes / 1048576;
        return '${part.target} · ${(bytes / 1048576).toStringAsFixed(0)} MiB (${start.round()}–${end.round()} MiB) · '
            // Nothing is erased where a new partition is made.
            '${part.isNew ? state.t('manual_new') : '${state.t('manual_existing')} · ${state.t(part.formatOnInstall ? 'manual_erase' : 'manual_reuse')}'}';
      }

      final accepted = await _showDecisionDialog(
        accent: Colors.orangeAccent,
        icon: Icons.tune_rounded,
        title: state.t('manual_confirm'),
        message:
            '${plan.snapshot.device.path}\nEFI: ${describe(plan.esp)}\n'
            '/boot: ${describe(plan.boot)}\nRoot: ${describe(plan.root)}\n\n'
            '${manualPlanWarnings(plan).map(state.t).join('\n')}',
        confirmLabel: state.t(
          plan.parts.any((p) => !p.isNew && p.formatOnInstall)
              ? 'manual_install'
              : 'manual_install_new',
        ),
        cancelLabel: state.t('cancel'),
      );
      if (mounted &&
          accepted == true &&
          identical(scan, _systems) &&
          state.confirmManualPlan(plan, revision)) {
        state.confirmedSystemsFingerprint = scan.fingerprint;
        state.nextStep();
      }
    } on HelperException catch (error) {
      if (mounted && revision == state.diskSelectionRevision) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(helperErrorText(state, error))));
      }
    } finally {
      if (mounted) setState(() => _isConfirming = false);
    }
  }

  /// The picked plan, ticked, and not blocked by a Fedora folder we may not take.
  bool _replaceReady(InstallerState state) {
    final selection = _replace;
    return selection != null &&
        identical(selection.plan, state.selectedReplacePlan) &&
        selection.acknowledged &&
        !replaceFedoraTaken(selection.plan);
  }

  Future<void> _confirmReplace(
    InstallerState state,
    DetectedSystems scan,
  ) async {
    final selection = _replace;
    final plan = state.selectedReplacePlan;
    if (selection == null ||
        plan == null ||
        !identical(selection.plan, plan) ||
        !_replaceReady(state) ||
        _isConfirming) {
      return;
    }
    final revision = state.diskSelectionRevision;
    setState(() => _isConfirming = true);
    final candidate = selection.candidate;
    final message = [
      state.t('replace_confirm_body', {
        'disk': plan.snapshot.device.path,
        'label': replaceLabel(candidate),
        'size': replaceSize(candidate.sizeBytes),
      }),
      replaceLayoutLines(state, plan).join('\n'),
      ...replaceSystemWarnings(state, candidate),
      ...replaceNoteLines(state, selection),
      replaceLeftoverLines(state, plan).join('\n'),
    ].where((part) => part.isNotEmpty).join('\n\n');
    final accepted = await _showDecisionDialog(
      accent: Colors.redAccent,
      icon: Icons.swap_horiz_rounded,
      title: state.t('replace_confirm_title'),
      message: message,
      confirmLabel: state.t('replace_install'),
      cancelLabel: state.t('cancel'),
    );
    if (!mounted) return;
    setState(() => _isConfirming = false);
    if (accepted == true &&
        identical(scan, _systems) &&
        _replaceReady(state) &&
        identical(_replace?.plan, plan) &&
        state.confirmReplacePlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
    }
  }

  /// The picked plan, for the size the user chose, with the backup ticked.
  bool _shrinkReady(InstallerState state) {
    final selection = _shrink;
    return selection != null &&
        identical(selection.plan, state.selectedShrinkPlan) &&
        selection.acknowledged;
  }

  Future<void> _confirmShrink(
    InstallerState state,
    DetectedSystems scan,
  ) async {
    final selection = _shrink;
    final plan = state.selectedShrinkPlan;
    if (selection == null ||
        plan == null ||
        !identical(selection.plan, plan) ||
        !_shrinkReady(state) ||
        _isConfirming) {
      return;
    }
    final revision = state.diskSelectionRevision;
    setState(() => _isConfirming = true);
    final candidate = selection.candidate;
    final label = shrinkLabel(candidate);
    final message = [
      state.t('shrink_confirm_body', {
        'disk': plan.snapshot.device.path,
        'label': label,
        'size': replaceSize(candidate.sizeBytes),
        'keep': replaceSize(plan.shrunk.targetBytes),
        'ro': replaceSize(selection.roBytes),
      }),
      shrinkLayoutLines(state, plan).join('\n'),
      ...shrinkNoteLines(state, selection),
    ].where((part) => part.isNotEmpty).join('\n\n');
    final accepted = await _showDecisionDialog(
      accent: Colors.redAccent,
      icon: Icons.compress_rounded,
      title: state.t('shrink_confirm_title'),
      message: message,
      confirmLabel: state.t('shrink_install'),
      cancelLabel: state.t('cancel'),
    );
    if (!mounted) return;
    setState(() => _isConfirming = false);
    if (accepted == true &&
        identical(scan, _systems) &&
        _shrinkReady(state) &&
        identical(_shrink?.plan, plan) &&
        state.confirmShrinkPlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
    }
  }

  Future<bool?> _showDecisionDialog({
    required Color accent,
    required IconData icon,
    required String title,
    required String message,
    required String confirmLabel,
    required String cancelLabel,
    bool showCancel = true,
    Widget? extra,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 24,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: NebulaPanel(
              padding: const EdgeInsets.all(28),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 58,
                      height: 58,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: accent.withValues(alpha: 0.14),
                      ),
                      child: Icon(icon, color: accent, size: 28),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      title,
                      style: Theme.of(
                        context,
                      ).textTheme.headlineSmall?.copyWith(color: accent),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      message,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: context.installerVisuals.mutedForeground,
                        height: 1.45,
                      ),
                    ),
                    if (extra != null) ...[const SizedBox(height: 14), extra],
                    const SizedBox(height: 22),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (showCancel)
                          NebulaSecondaryButton(
                            label: cancelLabel,
                            icon: Icons.close_rounded,
                            onPressed: () =>
                                Navigator.pop(dialogContext, false),
                          ),
                        if (showCancel) const SizedBox(height: 12),
                        NebulaPrimaryButton(
                          label: confirmLabel,
                          icon: Icons.arrow_forward_rounded,
                          onPressed: () => Navigator.pop(dialogContext, true),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  void initState() {
    super.initState();
    _loadDisks();
  }

  Future<void> _loadDisks() async {
    setState(() => _isLoading = true);
    final discovery = await (widget.diskService ?? DiskService.instance)
        .discoverDisks();
    final diskList = discovery.disks;

    if (!mounted) {
      return;
    }

    final state = Provider.of<InstallerState>(context, listen: false);

    state.clearDiskSelection();
    setState(() {
      _discovery = discovery;
      _disks = diskList.map((disk) => Map<String, dynamic>.from(disk)).toList();

      if (_disks.isNotEmpty && state.selectedDisk.isEmpty) {
        final safeDisks = _disks
            .where((disk) => disk['isLive'] != true)
            .toList();
        if (safeDisks.isNotEmpty) {
          state.selectDisk(safeDisks.first);
        }
      }

      _isLoading = false;
    });
    if (discovery.succeeded && diskList.isNotEmpty) {
      await _probeSystems(state);
    }
  }

  Future<void> _confirmAndContinue(InstallerState state) async {
    if (state.selectedDisk.isEmpty || state.selectedDiskDetails == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(state.t('disk_missing_target')),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final scan = _systems;
    if (_isConfirming ||
        _isLoading ||
        _systemsLoading ||
        scan == null ||
        _discovery?.succeeded != true) {
      return;
    }
    final selectedPath = state.selectedDisk;
    final isLive = state.selectedDiskDetails!['isLive'] == true;
    final isSafe = state.selectedDiskDetails!['isSafe'] == true;
    final partitionMethod = state.partitionMethod;

    if (isLive) {
      await _showDecisionDialog(
        accent: Colors.redAccent,
        icon: Icons.warning_amber_rounded,
        title: state.t('disk_live_target_title'),
        message: state.t('disk_live_target_body'),
        confirmLabel: state.t('ok'),
        cancelLabel: state.t('cancel'),
        showCancel: false,
      );
      return;
    }

    if (partitionMethod == 'manual') {
      await _confirmManual(state, scan);
      return;
    }
    if (partitionMethod == 'free_space') {
      await _confirmFreeSpace(state, scan);
      return;
    }
    if (partitionMethod == 'replace') {
      await _confirmReplace(state, scan);
      return;
    }
    if (partitionMethod == 'shrink') {
      await _confirmShrink(state, scan);
      return;
    }
    if (partitionMethod != 'full') {
      return;
    }

    setState(() => _isConfirming = true);
    state.clearConfirmation();
    final revision = state.diskSelectionRevision;
    DeviceIdentity identity;
    try {
      identity = await (widget.helperClient ?? HelperClient.instance).probe(
        selectedPath,
      );
    } on HelperException catch (error) {
      if (!mounted) return;
      setState(() => _isConfirming = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${state.t('helper_error')} (${error.code})')),
      );
      return;
    }
    if (!mounted) return;
    final plan = ApprovedFullDiskPlan(identity);
    if (state.diskSelectionRevision != revision ||
        !plan.matchesState({
          'selectedDisk': state.selectedDisk,
          'partitionMethod': state.partitionMethod,
          'fileSystem': state.fileSystem,
        })) {
      setState(() => _isConfirming = false);
      return;
    }

    final confirmed = await _showDecisionDialog(
      accent: isSafe ? const Color(0xFF6BE7B1) : Colors.redAccent,
      icon: isSafe ? Icons.science_rounded : Icons.delete_forever_rounded,
      title: isSafe
          ? state.t('disk_safe_confirm_title')
          : state.t('disk_danger_confirm_title'),
      message:
          '${isSafe ? state.t('disk_safe_confirm_body', {'disk': '$selectedPath (${(identity.size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GiB)'}) : state.t('disk_danger_confirm_body', {'disk': '$selectedPath (${(identity.size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GiB)'})}\n\n${state.t('disk_full_plan_summary')}',
      confirmLabel: isSafe
          ? state.t('disk_safe_confirm_action')
          : state.t('disk_danger_confirm_action'),
      cancelLabel: state.t('cancel'),
      extra: _ErasedSystemsList(
        state: state,
        systems: _erasedSystems(scan, state),
      ),
    );

    if (mounted) setState(() => _isConfirming = false);
    if (confirmed == true &&
        mounted &&
        identical(scan, _systems) &&
        state.confirmPlan(plan, revision)) {
      state.confirmedSystemsFingerprint = scan.fingerprint;
      state.nextStep();
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = Provider.of<InstallerState>(context);
    final theme = Theme.of(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 1120;
        final denseDesktop = !compact && constraints.maxHeight < 840;

        final diskPanel = _DiskInventoryPanel(
          compact: compact,
          dense: denseDesktop,
          isLoading: _isLoading,
          disks: _disks,
          selectedDisk: state.selectedDisk,
          discovery: _discovery,
          onRefresh: _isLoading || _isConfirming ? null : _loadDisks,
          onSelect: (disk) {
            if (!_isConfirming) state.selectDisk(disk);
          },
        );
        final strategyPanel = _InstallationPlanPanel(
          state: state,
          dense: denseDesktop || compact,
          freeControls: state.partitionMethod == 'free_space'
              ? _freeControls(state)
              : state.partitionMethod == 'manual'
              ? ManualPlanEditor(
                  key: ValueKey('manual:${state.selectedDisk}'),
                  state: state,
                  helper:
                      widget.helperClient ?? HelperClient(protocolVersion: 2),
                  enabled: !_isConfirming,
                )
              : state.partitionMethod == 'replace'
              ? ReplacePartitionPicker(
                  key: ValueKey('replace:${state.selectedDisk}'),
                  state: state,
                  helper:
                      widget.helperClient ?? HelperClient(protocolVersion: 2),
                  systemsFingerprint: _systemsLoading
                      ? null
                      : _systems?.fingerprint,
                  selection: _replace,
                  onSelection: (value) => setState(() => _replace = value),
                  enabled: !_isConfirming,
                )
              : state.partitionMethod == 'shrink'
              ? ShrinkPartitionPicker(
                  key: ValueKey('shrink:${state.selectedDisk}'),
                  state: state,
                  helper:
                      widget.helperClient ?? HelperClient(protocolVersion: 2),
                  systemsFingerprint: _systemsLoading
                      ? null
                      : _systems?.fingerprint,
                  selection: _shrink,
                  onSelection: (value) => setState(() => _shrink = value),
                  enabled: !_isConfirming,
                )
              : null,
        );

        final systemsCard = _DetectedSystemsCard(
          state: state,
          scan: _systems,
          loading: _systemsLoading,
          failed: _systemsFailed,
          onRescan: _isConfirming || _systemsLoading
              ? null
              : () => _probeSystems(state),
        );
        final showSystems =
            _systemsLoading || _systemsFailed || _systems != null;
        final compactControls = Column(
          children: [
            strategyPanel,
            if (showSystems) ...[const SizedBox(height: 18), systemsCard],
            const SizedBox(height: 18),
            _StorageSummaryPanel(state: state),
            const SizedBox(height: 18),
            _DeploymentPlanPanel(state: state, dense: true),
          ],
        );

        return Column(
          children: [
            const SizedBox(height: 10),
            NebulaScreenIntro(
              badge: state.t('disk_badge'),
              title: state.t('disk_title'),
              description: state.t('disk_desc'),
            ),
            const SizedBox(height: 28),
            if (compact)
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      diskPanel,
                      const SizedBox(height: 18),
                      compactControls,
                    ],
                  ),
                ),
              )
            else
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 5, child: diskPanel),
                    const SizedBox(width: 16),
                    Expanded(
                      flex: 5,
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            strategyPanel,
                            if (showSystems) ...[
                              SizedBox(height: denseDesktop ? 12 : 18),
                              systemsCard,
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      flex: 6,
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            _StorageSummaryPanel(state: state, dense: true),
                            SizedBox(height: denseDesktop ? 12 : 18),
                            _DeploymentPlanPanel(state: state, dense: true),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 24),
            Row(
              children: [
                NebulaSecondaryButton(
                  label: state.t('prev'),
                  icon: Icons.arrow_back_rounded,
                  onPressed: state.previousStep,
                ),
                const Spacer(),
                if (!compact)
                  Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: Text(
                      state.t('disk_policy_note'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: context.installerVisuals.mutedForeground,
                      ),
                    ),
                  ),
                NebulaPrimaryButton(
                  label: state.t('next'),
                  icon: Icons.arrow_forward_rounded,
                  onPressed:
                      _isLoading ||
                          _systemsLoading ||
                          _systems == null ||
                          _scanningFree ||
                          (state.partitionMethod == 'manual' &&
                              state.selectedManualPlan == null) ||
                          (state.partitionMethod == 'free_space' &&
                              state.selectedFreeSpacePlan == null) ||
                          (state.partitionMethod == 'replace' &&
                              (state.selectedReplacePlan == null ||
                                  !_replaceReady(state))) ||
                          (state.partitionMethod == 'shrink' &&
                              (state.selectedShrinkPlan == null ||
                                  !_shrinkReady(state))) ||
                          _isConfirming ||
                          _discovery?.succeeded != true
                      ? null
                      : () => _confirmAndContinue(state),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _InstallationPlanPanel extends StatelessWidget {
  const _InstallationPlanPanel({
    required this.state,
    this.dense = false,
    this.freeControls,
  });
  final Widget? freeControls;

  final InstallerState state;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return NebulaPanel(
      padding: EdgeInsets.all(dense ? 22 : 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NebulaSectionLabel(state.t('disk_plan_label')),
          const SizedBox(height: 10),
          Text(
            state.t('disk_plan_hint'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.installerVisuals.mutedForeground,
              height: 1.45,
            ),
          ),
          SizedBox(height: dense ? 14 : 18),
          _CompactMethodGrid(state: state),
          ?freeControls,
        ],
      ),
    );
  }
}

class _DiskInventoryPanel extends StatelessWidget {
  const _DiskInventoryPanel({
    required this.compact,
    required this.dense,
    required this.isLoading,
    required this.disks,
    required this.discovery,
    required this.selectedDisk,
    required this.onRefresh,
    required this.onSelect,
  });

  final bool compact;
  final bool dense;
  final bool isLoading;
  final List<Map<String, dynamic>> disks;
  final DiskDiscoveryResult? discovery;
  final String selectedDisk;
  final Future<void> Function()? onRefresh;
  final ValueChanged<Map<String, dynamic>> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = Provider.of<InstallerState>(context, listen: false);

    Widget body;
    if (isLoading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (discovery?.error != null) {
      body = Center(
        child: Text(
          state.t('disk_discovery_${discovery!.error!.name}'),
          key: const ValueKey('disk-discovery-error'),
        ),
      );
    } else if (disks.isEmpty) {
      body = _DiskEmptyState(onRefresh: onRefresh);
    } else {
      body = ListView.separated(
        itemCount: disks.length,
        itemBuilder: (context, index) {
          final disk = disks[index];
          return _DiskCard(
            disk: disk,
            dense: dense,
            selected: selectedDisk == disk['name'],
            onTap: () => onSelect(disk),
          );
        },
        separatorBuilder: (context, index) => const SizedBox(height: 14),
      );
    }

    final viewport = compact
        ? SizedBox(height: 390, child: body)
        : Expanded(child: body);

    return NebulaPanel(
      padding: EdgeInsets.all(dense ? 22 : 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    NebulaSectionLabel(state.t('disk_target_drives')),
                    SizedBox(height: dense ? 8 : 12),
                    Text(
                      state.t('disk_target_hint'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: context.installerVisuals.mutedForeground,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              IconButton(
                onPressed: onRefresh,
                tooltip: state.t('disk_target_refresh'),
                icon: Icon(
                  Icons.refresh_rounded,
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ),
          SizedBox(height: dense ? 14 : 22),
          if ((discovery?.rejectedEntries ?? 0) > 0)
            Text(
              state.t('disk_discovery_partial'),
              key: const ValueKey('disk-discovery-warning'),
            ),
          viewport,
        ],
      ),
    );
  }
}

class _DiskCard extends StatelessWidget {
  const _DiskCard({
    required this.disk,
    required this.dense,
    required this.selected,
    required this.onTap,
  });

  final Map<String, dynamic> disk;
  final bool dense;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = Provider.of<InstallerState>(context, listen: false);
    final tone = _diskTone(theme, state, disk);
    final model = (disk['model'] ?? state.t('disk_unknown_drive'))
        .toString()
        .trim();
    final size = _diskSizeLabel(disk['size']);

    return AnimatedContainer(
      duration: context.installerMotion.medium,
      curve: context.installerMotion.enterCurve,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: selected
              ? tone.color.withValues(alpha: 0.72)
              : theme.colorScheme.outlineVariant.withValues(alpha: 0.38),
          width: selected ? 1.8 : 1,
        ),
        boxShadow: selected
            ? [
                BoxShadow(
                  color: tone.color.withValues(alpha: 0.18),
                  blurRadius: 30,
                  spreadRadius: -10,
                ),
              ]
            : const [],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(24),
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.all(dense ? 14 : 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: dense ? 40 : 48,
                  height: dense ? 40 : 48,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: tone.color.withValues(alpha: 0.14),
                  ),
                  child: Icon(
                    tone.icon,
                    color: tone.color,
                    size: dense ? 20 : 24,
                  ),
                ),
                SizedBox(width: dense ? 12 : 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              (disk['name'] ?? '/dev/unknown').toString(),
                              style: dense
                                  ? theme.textTheme.titleSmall
                                  : theme.textTheme.titleMedium,
                            ),
                          ),
                          if (selected)
                            Icon(
                              Icons.check_circle_rounded,
                              color: tone.color,
                              size: 20,
                            ),
                        ],
                      ),
                      SizedBox(height: dense ? 4 : 6),
                      Text(
                        model.isEmpty ? 'Unknown Drive' : model,
                        style:
                            (dense
                                    ? theme.textTheme.bodySmall
                                    : theme.textTheme.bodyMedium)
                                ?.copyWith(
                                  color:
                                      context.installerVisuals.mutedForeground,
                                ),
                      ),
                      SizedBox(height: dense ? 10 : 14),
                      Wrap(
                        spacing: dense ? 8 : 10,
                        runSpacing: dense ? 8 : 10,
                        children: [
                          _InfoBadge(
                            label: tone.label,
                            color: tone.color,
                            icon: tone.icon,
                            dense: dense,
                          ),
                          _InfoBadge(
                            label: size,
                            color: theme.colorScheme.primary,
                            icon: Icons.storage_rounded,
                            dense: dense,
                          ),
                          _InfoBadge(
                            label: (disk['type'] ?? 'disk')
                                .toString()
                                .toUpperCase(),
                            color: theme.colorScheme.tertiary,
                            icon: Icons.settings_input_component_rounded,
                            dense: dense,
                          ),
                        ],
                      ),
                      SizedBox(height: dense ? 8 : 12),
                      Text(
                        tone.subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: tone.color.withValues(alpha: 0.92),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StorageSummaryPanel extends StatelessWidget {
  const _StorageSummaryPanel({required this.state, this.dense = false});

  final InstallerState state;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = state.selectedDiskDetails;
    final selectedTone = _diskTone(theme, state, selected);
    final sectionGap = dense ? 14.0 : 18.0;
    final metricGap = dense ? 10.0 : 12.0;

    return NebulaPanel(
      padding: EdgeInsets.all(dense ? 22 : 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NebulaSectionLabel(state.t('disk_target_section')),
          SizedBox(height: sectionGap),
          if (selected == null)
            Text(
              state.t('disk_target_empty'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: context.installerVisuals.mutedForeground,
              ),
            )
          else ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    state.selectedDisk,
                    style: dense
                        ? theme.textTheme.titleLarge
                        : theme.textTheme.headlineSmall,
                  ),
                ),
                NebulaStatusChip(
                  label: selectedTone.label,
                  color: selectedTone.color,
                  icon: selectedTone.icon,
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              (selected['model'] ?? state.t('disk_unknown_drive')).toString(),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: context.installerVisuals.mutedForeground,
              ),
            ),
            SizedBox(height: dense ? 16 : 20),
            LayoutBuilder(
              builder: (context, constraints) {
                final singleColumn = constraints.maxWidth < 320;
                final metricWidth = singleColumn
                    ? constraints.maxWidth
                    : (constraints.maxWidth - metricGap) / 2;

                return Wrap(
                  spacing: metricGap,
                  runSpacing: metricGap,
                  children: [
                    SizedBox(
                      width: metricWidth,
                      child: _SummaryMetric(
                        label: state.t('disk_capacity'),
                        value: _diskSizeLabel(selected['size']),
                        icon: Icons.save_rounded,
                        dense: dense,
                      ),
                    ),
                    SizedBox(
                      width: metricWidth,
                      child: _SummaryMetric(
                        label: state.t('disk_filesystem'),
                        value: state.fileSystem.toUpperCase(),
                        icon: Icons.data_object_rounded,
                        dense: dense,
                      ),
                    ),
                    SizedBox(
                      width: metricWidth,
                      child: _SummaryMetric(
                        label: state.t('disk_install_type'),
                        value: state.t(
                          state.partitionMethod == 'manual'
                              ? 'manual_method'
                              : state.partitionMethod == 'replace'
                              ? 'replace_method'
                              : state.partitionMethod == 'shrink'
                              ? 'shrink_option'
                              : state.partitionMethod == 'free_space'
                              ? 'disk_free_space_label'
                              : 'install_type_standard',
                        ),
                        icon: Icons.tune_rounded,
                        dense: dense,
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _DeploymentPlanPanel extends StatelessWidget {
  const _DeploymentPlanPanel({required this.state, this.dense = false});

  final InstallerState state;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final freeGb = state.diskFreeSpaceBytes / (1024 * 1024 * 1024);
    final freeRatio = state.totalDiskSizeGB <= 0
        ? 0.0
        : (freeGb / state.totalDiskSizeGB).clamp(0.0, 1.0);

    return NebulaPanel(
      padding: EdgeInsets.all(dense ? 22 : 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(state.t('disk_analysis'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          if (state.isDetectingOS)
            Text(
              state.t('disk_scanning'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: context.installerVisuals.mutedForeground,
              ),
            )
          else
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                NebulaStatusChip(
                  label: state.hasExistingOS
                      ? state
                            .t('disk_detected_os')
                            .replaceFirst('{os}', state.detectedOS)
                      : state.t('disk_no_secondary_os'),
                  color: state.hasExistingOS
                      ? const Color(0xFF6BE7B1)
                      : theme.colorScheme.outline,
                  icon: state.hasExistingOS
                      ? Icons.computer_rounded
                      : Icons.blur_on_rounded,
                ),
                NebulaStatusChip(
                  label: state.hasExistingEfi
                      ? state.t('disk_efi_ready')
                      : state.t('disk_efi_create'),
                  color: state.hasExistingEfi
                      ? theme.colorScheme.tertiary
                      : theme.colorScheme.secondary,
                  icon: state.hasExistingEfi
                      ? Icons.verified_rounded
                      : Icons.add_rounded,
                ),
                NebulaStatusChip(
                  label: state
                      .t('disk_free')
                      .replaceFirst(
                        '{size}',
                        '${freeGb.toStringAsFixed(1)} GB',
                      ),
                  color: theme.colorScheme.primary,
                  icon: Icons.space_dashboard_rounded,
                ),
                NebulaStatusChip(
                  label: _bootModeChipLabel(state),
                  color: state.diskBootMode == 'uefi'
                      ? theme.colorScheme.secondary
                      : Colors.orangeAccent,
                  icon: state.diskBootMode == 'uefi'
                      ? Icons.usb_rounded
                      : Icons.warning_amber_rounded,
                ),
                NebulaStatusChip(
                  label: _partitionTableChipLabel(state),
                  color: state.diskPartitionTable == 'gpt'
                      ? theme.colorScheme.secondary
                      : Colors.orangeAccent,
                  icon: state.diskPartitionTable == 'gpt'
                      ? Icons.table_chart_rounded
                      : Icons.report_problem_rounded,
                ),
                if (state.shrinkCandidatePartition.isNotEmpty)
                  NebulaStatusChip(
                    label: _shrinkCandidateChipLabel(state),
                    color: const Color(0xFF8CB6FF),
                    icon: Icons.compress_rounded,
                  ),
              ],
            ),
          const SizedBox(height: 18),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              minHeight: dense ? 10 : 12,
              value: freeRatio,
              backgroundColor: theme.colorScheme.surface.withValues(
                alpha: theme.brightness == Brightness.dark ? 0.35 : 0.65,
              ),
              valueColor: AlwaysStoppedAnimation<Color>(
                theme.colorScheme.primary,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            state.t('disk_capacity_note'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.installerVisuals.mutedForeground,
            ),
          ),
        ],
      ),
    );
  }
}

class _CompactMethodGrid extends StatelessWidget {
  const _CompactMethodGrid({required this.state});

  final InstallerState state;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _CompactMethodOption(
          label: state.t('disk_full'),
          caption: state.t('disk_full_caption'),
          icon: Icons.delete_sweep_rounded,
          accent: const Color(0xFFFF8C7A),
          selected: state.partitionMethod == 'full',
          disabled: false,
          onTap: () => state.updatePartitionMethod('full'),
        ),
        const SizedBox(height: 12),
        _CompactMethodOption(
          label: state.t('disk_free_space_method'),
          caption: state.t('disk_free_space_caption'),
          icon: Icons.add_to_photos_rounded,
          accent: const Color(0xFF6BE7B1),
          selected: state.partitionMethod == 'free_space',
          disabled: false,
          onTap: () => state.updatePartitionMethod('free_space'),
        ),
        const SizedBox(height: 12),
        _CompactMethodOption(
          label: state.t('manual_method'),
          caption: state.t('manual_caption'),
          icon: Icons.tune_rounded,
          accent: Colors.orangeAccent,
          selected: state.partitionMethod == 'manual',
          disabled: false,
          onTap: () => state.updatePartitionMethod('manual'),
        ),
        const SizedBox(height: 12),
        _CompactMethodOption(
          label: state.t('replace_method'),
          caption: state.t('replace_caption'),
          icon: Icons.swap_horiz_rounded,
          accent: Colors.purpleAccent,
          selected: state.partitionMethod == 'replace',
          disabled: false,
          onTap: () => state.updatePartitionMethod('replace'),
        ),
        const SizedBox(height: 12),
        _CompactMethodOption(
          label: state.t('shrink_option'),
          caption: state.t('shrink_caption'),
          icon: Icons.compress_rounded,
          accent: Colors.tealAccent,
          selected: state.partitionMethod == 'shrink',
          disabled: false,
          onTap: () => state.updatePartitionMethod('shrink'),
        ),
      ],
    );
  }
}

class _CompactMethodOption extends StatelessWidget {
  const _CompactMethodOption({
    required this.label,
    required this.caption,
    required this.icon,
    required this.accent,
    required this.selected,
    required this.disabled,
    required this.onTap,
  });

  final String label;
  final String caption;
  final IconData icon;
  final Color accent;
  final bool selected;
  final bool disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: disabled ? null : onTap,
        child: AnimatedContainer(
          duration: context.installerMotion.medium,
          curve: context.installerMotion.enterCurve,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: disabled
                  ? theme.colorScheme.outlineVariant.withValues(alpha: 0.26)
                  : selected
                  ? accent.withValues(alpha: 0.82)
                  : theme.colorScheme.outlineVariant.withValues(alpha: 0.34),
            ),
            color: disabled
                ? theme.colorScheme.surface.withValues(alpha: 0.16)
                : theme.colorScheme.surface.withValues(alpha: 0.18),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: accent.withValues(alpha: disabled ? 0.08 : 0.16),
                ),
                child: Icon(
                  icon,
                  size: 18,
                  color: disabled ? theme.colorScheme.outline : accent,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label.replaceAll('\n', ' '),
                      maxLines: 2,
                      overflow: TextOverflow.fade,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: disabled
                            ? theme.colorScheme.outline
                            : theme.colorScheme.onSurface,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      caption,
                      maxLines: 2,
                      overflow: TextOverflow.fade,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: disabled
                            ? theme.colorScheme.outline
                            : context.installerVisuals.mutedForeground,
                        height: 1.25,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Icon(
                disabled
                    ? Icons.lock_outline_rounded
                    : selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_off_rounded,
                color: disabled
                    ? theme.colorScheme.outline
                    : selected
                    ? accent
                    : theme.colorScheme.outline.withValues(alpha: 0.7),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SummaryMetric extends StatelessWidget {
  const _SummaryMetric({
    required this.label,
    required this.value,
    required this.icon,
    this.dense = false,
  });

  final String label;
  final String value;
  final IconData icon;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Container(
      padding: EdgeInsets.all(dense ? 12 : 16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        color: theme.colorScheme.surface.withValues(
          alpha: theme.brightness == Brightness.dark ? 0.22 : 0.56,
        ),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.42),
        ),
      ),
      child: Row(
        children: [
          Icon(icon, color: theme.colorScheme.primary, size: 18),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: context.installerVisuals.mutedForeground,
                  ),
                ),
                SizedBox(height: dense ? 2 : 4),
                Text(
                  value,
                  style: dense
                      ? theme.textTheme.titleSmall
                      : theme.textTheme.titleMedium,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoBadge extends StatelessWidget {
  const _InfoBadge({
    required this.label,
    required this.color,
    required this.icon,
    this.dense = false,
  });

  final String label;
  final Color color;
  final IconData icon;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: dense ? 10 : 12,
        vertical: dense ? 6 : 8,
      ),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: dense ? 12 : 14),
          SizedBox(width: dense ? 6 : 8),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: color,
              fontSize: dense ? 10.5 : null,
            ),
          ),
        ],
      ),
    );
  }
}

class _DiskEmptyState extends StatelessWidget {
  const _DiskEmptyState({required this.onRefresh});

  final Future<void> Function()? onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = Provider.of<InstallerState>(context, listen: false);

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.storage_outlined,
            size: 42,
            color: theme.colorScheme.outline,
          ),
          const SizedBox(height: 14),
          Text(state.t('disk_empty_title'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            state.t('disk_empty_desc'),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: context.installerVisuals.mutedForeground,
            ),
          ),
          const SizedBox(height: 14),
          NebulaSecondaryButton(
            label: state.t('disk_empty_refresh'),
            icon: Icons.refresh_rounded,
            onPressed: onRefresh == null ? null : () => onRefresh!(),
          ),
        ],
      ),
    );
  }
}

class _DiskTone {
  const _DiskTone({
    required this.icon,
    required this.color,
    required this.label,
    required this.subtitle,
  });

  final IconData icon;
  final Color color;
  final String label;
  final String subtitle;
}

String _bootModeChipLabel(InstallerState state) {
  return state.diskBootMode == 'uefi'
      ? state.t('disk_boot_uefi')
      : state.t('disk_boot_legacy');
}

String _partitionTableChipLabel(InstallerState state) {
  final table = state.diskPartitionTable.toUpperCase();
  if (table == 'GPT') {
    return state.t('disk_partition_table_gpt');
  }
  return state.t('disk_partition_table_other', {
    'table': table.isEmpty ? state.t('unknown') : table,
  });
}

String _shrinkCandidateChipLabel(InstallerState state) {
  final sizeGb = state.shrinkCandidateSizeBytes / (1024 * 1024 * 1024);
  return state.t('disk_shrink_candidate', {
    'fs': state.shrinkCandidateFs.toUpperCase(),
    'size': '${sizeGb.toStringAsFixed(0)} GB',
  });
}

_DiskTone _diskTone(
  ThemeData theme,
  InstallerState state,
  Map<String, dynamic>? disk,
) {
  if (disk == null) {
    return _DiskTone(
      icon: Icons.blur_on_rounded,
      color: theme.colorScheme.outline,
      label: state.t('disk_tone_unassigned'),
      subtitle: state.t('disk_tone_unassigned_subtitle'),
    );
  }

  if (disk['isLive'] == true) {
    return _DiskTone(
      icon: Icons.usb_rounded,
      color: Colors.redAccent,
      label: state.t('disk_tone_live'),
      subtitle: state.t('disk_tone_live_subtitle'),
    );
  }

  if (disk['isHostOS'] == true) {
    return _DiskTone(
      icon: Icons.computer_rounded,
      color: Color(0xFFFFB347),
      label: state.t('disk_tone_host'),
      subtitle: state.t('disk_tone_host_subtitle'),
    );
  }

  if (disk['isSafe'] == true) {
    return _DiskTone(
      icon: Icons.science_rounded,
      color: Color(0xFF6BE7B1),
      label: state.t('disk_tone_safe'),
      subtitle: state.t('disk_tone_safe_subtitle'),
    );
  }

  return _DiskTone(
    icon: Icons.storage_rounded,
    color: theme.colorScheme.primary,
    label: state.t('disk_tone_available'),
    subtitle: state.t('disk_tone_available_subtitle'),
  );
}

String _diskSizeLabel(dynamic sizeBytes) {
  final size = sizeBytes is int ? sizeBytes.toDouble() : 0.0;
  final sizeGb = size / (1024 * 1024 * 1024);
  return '${sizeGb.toStringAsFixed(1)} GB';
}

/// Systems on the target disk that a full-disk install erases. Mirrors the
/// helper: only full mode erases, and only systems on the target disk.
List<DetectedSystem> _erasedSystems(
  DetectedSystems scan,
  InstallerState state,
) => state.partitionMethod == 'full'
    ? [
        for (final system in scan.systems)
          if (system.disk == state.selectedDisk) system,
      ]
    : const [];

class _ErasedSystemsList extends StatelessWidget {
  const _ErasedSystemsList({required this.state, required this.systems});
  final InstallerState state;
  final List<DetectedSystem> systems;

  @override
  Widget build(BuildContext context) {
    if (systems.isEmpty) return const SizedBox.shrink();
    final style = Theme.of(
      context,
    ).textTheme.bodyMedium?.copyWith(color: Colors.redAccent, height: 1.45);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(state.t('systems_erased'), style: style),
        for (final system in systems) Text(system.label, style: style),
      ],
    );
  }
}

class _DetectedSystemsCard extends StatelessWidget {
  const _DetectedSystemsCard({
    required this.state,
    required this.scan,
    required this.loading,
    required this.failed,
    required this.onRescan,
  });

  final InstallerState state;
  final DetectedSystems? scan;
  final bool loading;
  final bool failed;
  final VoidCallback? onRescan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: context.installerVisuals.mutedForeground,
      height: 1.45,
    );
    final result = scan;
    final children = <Widget>[];
    if (result != null) {
      final target = state.partitionMethod == 'full' ? state.selectedDisk : '';
      final erased = _erasedSystems(result, state);
      final kept = [
        for (final system in result.systems)
          if (!erased.contains(system)) system,
      ];
      // In full mode the target disk is wiped, so its unreadable ESPs are moot.
      final unreadable = [
        for (final entry in result.unreadable)
          if (target.isEmpty || entry.disk != target) entry,
      ];
      if (erased.isNotEmpty) {
        children.add(_ErasedSystemsList(state: state, systems: erased));
        children.add(const SizedBox(height: 8));
      }
      if (kept.isNotEmpty) {
        children.add(Text(state.t('systems_kept'), style: muted));
        for (final system in kept) {
          children.add(Text(system.label, style: theme.textTheme.bodyMedium));
        }
        children.add(const SizedBox(height: 8));
      }
      if (kept.isEmpty && unreadable.isEmpty) {
        children.add(Text(state.t('systems_none'), style: muted));
      } else {
        if (unreadable.isNotEmpty) {
          children.add(Text(state.t('systems_unreadable'), style: muted));
        }
        children.add(Text(state.t('systems_menu_visible'), style: muted));
      }
      if (kept.any((system) => system.kind == 'windows')) {
        children.add(const SizedBox(height: 8));
        children.add(Text(state.t('systems_bitlocker_note'), style: muted));
      }
    } else if (failed) {
      children.add(Text(state.t('systems_probe_failed'), style: muted));
    } else {
      children.add(
        const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return NebulaPanel(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: NebulaSectionLabel(state.t('systems_title'))),
              TextButton.icon(
                onPressed: onRescan,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(state.t('systems_rescan')),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }
}
