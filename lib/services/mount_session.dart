import 'dart:convert';
import 'helper_protocol.dart';
import '../models/approved_full_disk_plan.dart';
import 'dart:io';
import '../models/approved_free_space_plan.dart';
import '../models/approved_manual_plan.dart';
import '../models/manual_v2_mount_layout.dart';
import 'install_stages/leftover_cleanup.dart';
import '../models/standard_storage_layout.dart';
import 'command_runner.dart';
import 'session_command_runner.dart';

class CleanupReport {
  const CleanupReport(
    this.success, {
    this.remaining = const [],
    this.reason = '',
  });
  final bool success;
  final List<String> remaining;
  final String reason;
}

class MountRecord {
  MountRecord(
    this.id,
    this.parent,
    this.device,
    this.root,
    this.target,
    this.type,
    this.source, [
    Iterable<String> options = const ['rw'],
  ]) : options = Set.unmodifiable(options);
  final Set<String> options;
  final int id, parent;
  final String device, root, target, type, source;
  bool sameIdentity(MountRecord other) =>
      id == other.id &&
      parent == other.parent &&
      device == other.device &&
      root == other.root &&
      target == other.target &&
      type == other.type &&
      source == other.source;
  bool same(MountRecord other) =>
      sameIdentity(other) &&
      options.length == other.options.length &&
      options.containsAll(other.options);
  static String unescape(String value) => value.replaceAllMapped(
    RegExp(r'\\(040|011|012|134)'),
    (match) => String.fromCharCode(int.parse(match[1]!, radix: 8)),
  );
  static bool _canonical(String path) =>
      path == '/' ||
      (path.startsWith('/') &&
          !RegExp(r'[\x00-\x1f\x7f]').hasMatch(path) &&
          path
              .substring(1)
              .split('/')
              .every((p) => p.isNotEmpty && p != '.' && p != '..'));
  static List<MountRecord> parse(String text) {
    final result = <MountRecord>[];
    final ids = <int>{};
    for (final line in text.trim().split('\n')) {
      final fields = line.split(' ');
      final split = fields.indexOf('-');
      if (split < 6 ||
          fields.length != split + 4 ||
          fields
              .sublist(6, split)
              .any(
                (f) =>
                    f.startsWith('shared:') ||
                    f.startsWith('master:') ||
                    f.startsWith('propagate_from:'),
              )) {
        throw const FormatException('Invalid/private mount inventory');
      }
      final id = int.parse(fields[0]), parent = int.parse(fields[1]);
      final target = unescape(fields[4]);
      final options = fields[5].split(',');
      if (options.toSet().length != options.length ||
          options.any((o) => o.isEmpty) ||
          options.contains('ro') == options.contains('rw')) {
        throw const FormatException('Invalid mount options');
      }
      if (id <= 0 ||
          parent < 0 ||
          !ids.add(id) ||
          !target.startsWith('/') ||
          !_canonical(target) ||
          !_canonical(unescape(fields[3])) ||
          !RegExp(r'^\d+:\d+$').hasMatch(fields[2])) {
        throw const FormatException('Invalid mount identity');
      }
      result.add(
        MountRecord(
          id,
          parent,
          fields[2],
          unescape(fields[3]),
          target,
          fields[split + 1],
          unescape(fields[split + 2]),
          fields[5].split(','),
        ),
      );
    }
    if (result.where((m) => m.target == '/').length != 1) {
      throw const FormatException('Missing/stacked root');
    }
    return result;
  }
}

/// A private owner of the approved manual plan whose reused ESP is mounted
/// read-only for inspection and later protected-mounted.
final class _EspReuseApproval {
  const _EspReuseApproval.forManual(ApprovedManualPlan plan) : manual = plan;
  final ApprovedManualPlan manual;
  String get disk => manual.plan.snapshot.device.path;
  String get target => manual.plan.esp.target;

  bool matchesManual(ApprovedManualPlan value) =>
      samePlanValue(manual.json, value.json);
}

abstract class MountSession {
  /// Selects partitions 1/2/3 of the validated disk. Without this or a bound
  /// layout no target partition can be mounted.
  void useFullDiskLayout();
  void bindCreatedManualLayout(CreatedManualLayout layout);

  /// A manual v2 layout: its allowlist (generated from the approved plan)
  /// bound to the nodes the table writer proved. Excludes every other layout.
  void bindManualV2Layout(ManualV2BoundMounts layout);
  Future<bool> mountReadOnlyEspProbe(ApprovedManualPlan plan);
  Future<bool> inspectEspReuse(ApprovedManualPlan plan);
  Future<bool> finishEspProbe();
  Future<bool> mountProtectedEsp();

  /// Replace installs: what [mountProtectedEsp] did with the proven leftover
  /// folders; null when there were none (or it did not get that far).
  LeftoverCleanup? get leftoverCleanup;

  /// True when [mountProtectedEsp] refused because the ESP lacks room for
  /// Ro-ASD's boot files (measured after any leftover removal).
  bool get espSpaceShort;
  Future<bool> verifyProtectedEsp();
  void bindCreatedFreeSpaceLayout(CreatedFreeSpaceLayout layout);
  Future<void> initialize();
  Future<void> validateTarget(String disk, {bool commit = false});
  Future<void> assertEmpty();
  Future<bool> mount(List<String> args);
  Future<bool> unmount(String target);
  Future<CleanupReport> cleanup();
  static Future<MountSession> open(CommandRunner runner) async {
    if (runner is! SessionCommandRunner) {
      throw StateError('Isolated root session required');
    }
    final session = VerifiedMountSession(
      runner,
      inventory: () => File('/proc/self/mountinfo').readAsString(),
      namespace: () => Link('/proc/self/ns/mnt').target(),
      control: runner.control,
    );
    return session;
  }
}

/// Ownership is established by the isolated, private session, NOT snapshot
/// differences alone. Injected readers are for controlled tests, never GUI input.
class VerifiedMountSession implements MountSession {
  VerifiedMountSession(
    this.runner, {
    required this.inventory,
    required this.namespace,
    required this.control,
  });
  final CommandRunner runner;
  final Future<String> Function() inventory, namespace;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) control;
  final Map<int, MountRecord> _owned = {};
  String? _namespace, _disk;
  CreatedFreeSpaceLayout? _freeLayout;
  CreatedManualLayout? _manualLayout;
  ManualV2BoundMounts? _v2;
  bool _fullDisk = false;
  _EspReuseApproval? _espProbe, _espInspected;
  bool get _reusesEsp =>
      _manualLayout?.reusesEsp == true || _v2?.layout.reusesEsp == true;
  bool _espProtected = false, _preparingEsp = false;
  LeftoverCleanup? _leftoverCleanup;
  bool _espSpaceShort = false;
  @override
  LeftoverCleanup? get leftoverCleanup => _leftoverCleanup;
  @override
  bool get espSpaceShort => _espSpaceShort;
  static const espProbeTarget = '/mnt/.ro-installer-esp-probe';
  static const espStageTarget = '/mnt/.ro-installer-esp-stage';

  /// The EFI budget worker walks the live image's EFI payload: on a cold live
  /// system it took over 10 s (VM triage hr2), like the rsync inventories it
  /// gets 60 s. A timeout is still no measurement (fail closed).
  static const espBudgetTimeout = Duration(seconds: 60);
  static const bootTarget = '/mnt/boot';
  static const espTarget = '/mnt/boot/efi';
  static const espOwnedTarget = '/mnt/boot/efi/EFI/fedora';
  bool _unsafe = false, _attempted = false, _verified = false;
  CleanupReport? _report;
  static bool below(String path, String root) =>
      path == root || path.startsWith('$root/');
  Future<List<MountRecord>> _read() async {
    if (_namespace == null || await namespace() != _namespace) {
      throw StateError('Session namespace changed');
    }
    return MountRecord.parse(await inventory());
  }

  List<MountRecord> _targets(List<MountRecord> rows) =>
      rows.where((m) => below(m.target, '/mnt')).toList();
  bool _known(List<MountRecord> rows) {
    final targets = _targets(rows);
    return targets.length == _owned.length &&
        targets.every((m) => _owned[m.id]?.same(m) == true);
  }

  @override
  Future<void> initialize() async {
    final description = await control({'op': 'describe'});
    _namespace = await namespace();
    if (description['namespace'] != _namespace ||
        description['parentNamespace'] == _namespace ||
        description['lease'] != true ||
        description['targetSafe'] != true) {
      throw StateError('Unverified isolated root session');
    }
    await assertEmpty();
    _verified = true;
  }

  @override
  Future<void> assertEmpty() async {
    if (_targets(await _read()).isNotEmpty) {
      throw StateError('Foreign target mounts; no mutation allowed');
    }
  }

  @override
  Future<void> validateTarget(String disk, {bool commit = false}) async {
    await assertEmpty();
    final value = await control({
      'op': 'validate-target',
      'disk': disk,
      'commit': commit,
    });
    if (value['device'] is! Map || value['device']['path'] != disk) {
      throw StateError('Target identity rejected');
    }
    if (commit && disk != _disk) throw StateError('Target identity changed');
    _disk = disk;
  }

  String? _fullPart(int n) => !_fullDisk
      ? null
      : '${_disk!}${_disk!.contains('nvme') || _disk!.contains('mmcblk') || _disk!.contains('loop') ? 'p' : ''}$n';

  /// All three are null until a layout is bound.
  String? get _espPart =>
      _manualLayout?.espPath ??
      _freeLayout?.espPath ??
      _fullPart(1) ??
      _v2ReusedEsp;

  /// A v2 layout's kept ESP node (only ever mounted the protected way).
  String? get _v2ReusedEsp {
    final v2 = _v2;
    if (v2 == null || !v2.layout.reusesEsp) return null;
    return v2.node(v2.layout.mounts.firstWhere((m) => m.protectedEsp));
  }

  String? get _bootPart =>
      _manualLayout?.bootPath ?? _freeLayout?.bootPath ?? _fullPart(2);
  String? get _rootPart =>
      _manualLayout?.rootPath ?? _freeLayout?.rootPath ?? _fullPart(3);

  /// The final root subvolume, not the temporary top-level (subvolid=5) mount.
  bool get _rootMounted => _owned.values.any(
    (m) => m.target == '/mnt' && m.type == 'btrfs' && m.root == '/root',
  );
  bool get _bootMounted => _owned.values.any(
    (m) => m.target == bootTarget && m.type == 'ext4' && m.root == '/',
  );
  bool get _espParentMounted => _v2 != null
      ? _v2!.layout.reusesEsp &&
            _v2MountedBefore(
              _v2!.layout.mounts.indexWhere((m) => m.protectedEsp),
            )
      : _rootMounted && _bootMounted;

  @override
  void useFullDiskLayout() {
    if (!_verified ||
        _attempted ||
        _unsafe ||
        _owned.isNotEmpty ||
        _disk == null ||
        _fullDisk ||
        _freeLayout != null ||
        _manualLayout != null ||
        _v2 != null ||
        _espProbe != null ||
        _espInspected != null) {
      throw StateError('Cannot select the full-disk layout');
    }
    _fullDisk = true;
  }

  @override
  void bindCreatedFreeSpaceLayout(CreatedFreeSpaceLayout layout) {
    if (!_verified ||
        _attempted ||
        _unsafe ||
        _owned.isNotEmpty ||
        _disk != layout.snapshot.device.path ||
        _fullDisk ||
        _freeLayout != null ||
        _manualLayout != null ||
        _v2 != null ||
        _espProbe != null ||
        _espInspected != null) {
      throw StateError('Cannot bind an unverified storage layout');
    }
    _freeLayout = layout;
  }

  @override
  void bindCreatedManualLayout(CreatedManualLayout layout) {
    if (!_verified ||
        _attempted ||
        _unsafe ||
        _owned.isNotEmpty ||
        _disk != layout.snapshot.device.path ||
        _fullDisk ||
        _freeLayout != null ||
        _manualLayout != null ||
        _v2 != null ||
        _espProbe != null) {
      throw StateError('Cannot bind an unverified manual layout');
    }
    if ((layout.reusesEsp && _espInspected == null) ||
        (_espInspected != null &&
            !_espInspected!.matchesManual(layout.approved))) {
      throw StateError('Reusable ESP preflight is missing or stale');
    }
    _manualLayout = layout;
  }

  @override
  void bindManualV2Layout(ManualV2BoundMounts layout) {
    if (!_verified ||
        _attempted ||
        _unsafe ||
        _owned.isNotEmpty ||
        _disk == null ||
        _disk != layout.disk ||
        _fullDisk ||
        _freeLayout != null ||
        _manualLayout != null ||
        _v2 != null ||
        _espProbe != null ||
        _espInspected != null) {
      throw StateError('Cannot bind an unverified manual v2 layout');
    }
    _v2 = layout;
  }

  /// Whether every v2 mount before [index] (in mount order) is mounted.
  bool _v2MountedBefore(int index) => _v2!.layout.mounts
      .take(index)
      .every((m) => _owned.values.any((o) => o.target == m.target));

  /// The allowlist entry [args] is exactly, if any (never a protected ESP).
  ManualV2Mount? _v2Entry(List<String> args) {
    final v2 = _v2;
    if (v2 == null) return null;
    for (final m in v2.layout.mounts) {
      if (!m.protectedEsp && _sameArgs(args, v2.argv(m))) return m;
    }
    return null;
  }

  static bool _sameArgs(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<bool> _checked(String command, List<String> args) async {
    final result = await runner.run(command, args);
    return result.started && result.exitCode == 0;
  }

  @override
  Future<bool> mountReadOnlyEspProbe(ApprovedManualPlan plan) async {
    if (plan.plan.esp.formatOnInstall ||
        plan.plan.esp.existingPartition == null) {
      return false;
    }
    return _mountReadOnlyEspProbe(_EspReuseApproval.forManual(plan));
  }

  Future<bool> _mountReadOnlyEspProbe(_EspReuseApproval plan) async {
    if (!_verified ||
        _attempted ||
        _unsafe ||
        _fullDisk ||
        _owned.isNotEmpty ||
        _espProbe != null ||
        _manualLayout != null ||
        _freeLayout != null ||
        _v2 != null ||
        _disk != plan.disk) {
      return false;
    }
    _espProbe = plan;
    try {
      if (!await _checked('mkdir', ['-p', espProbeTarget])) return false;
      return await mount([
        '-t',
        'vfat',
        '-o',
        'ro,nosuid,nodev,noexec',
        plan.target,
        espProbeTarget,
      ]);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> finishEspProbe() async {
    if (_espProbe == null || !await unmount(espProbeTarget)) return false;
    _espProbe = null;
    return true;
  }

  /// true: room for Ro-ASD's EFI files; false: a well-formed budget that is
  /// short; null: no trustworthy measurement.
  /// [credit]: bytes the approved plan frees before anything is written.
  Future<bool?> _espBudget(
    String target,
    String device, {
    int credit = 0,
  }) async {
    final result = await runner.run('/usr/bin/python3', [
      '-I',
      '/usr/libexec/ro_installer_manual.py',
      '--efi-budget',
      target,
      device,
    ], timeout: espBudgetTimeout);
    if (result.started &&
        result.exitCode == 0 &&
        utf8.encode(result.stdout).length <= 4096) {
      final value = decodeProtocolObject(result.stdout);
      final wellFormed =
          exactFields(value, {
            'requiredBytes',
            'availableBytes',
            'sourceBytes',
            'fileCount',
            'clusterBytes',
            'sufficient',
          }) &&
          value['requiredBytes'] is int &&
          value['requiredBytes'] >= 16 * 1024 * 1024 &&
          value['requiredBytes'] <= 9007199254740991 &&
          value['availableBytes'] is int &&
          value['availableBytes'] >= 0 &&
          value['availableBytes'] <= 9007199254740991 &&
          value['sourceBytes'] is int &&
          value['sourceBytes'] > 0 &&
          value['sourceBytes'] <= 1024 * 1024 * 1024 &&
          value['requiredBytes'] >= value['sourceBytes'] + 16 * 1024 * 1024 &&
          value['fileCount'] is int &&
          value['fileCount'] >= 2 &&
          value['fileCount'] <= 4096 &&
          value['clusterBytes'] is int &&
          value['clusterBytes'] >= 512 &&
          value['clusterBytes'] <= 1024 * 1024 &&
          (value['clusterBytes'] & (value['clusterBytes'] - 1)) == 0 &&
          value['sufficient'] is bool;
      if (!wellFormed) return null;
      final fits = value['availableBytes'] >= value['requiredBytes'];
      // The flag must agree with the numbers it was computed from.
      if (fits != value['sufficient']) return null;
      return (value['availableBytes'] as int) + credit >=
          (value['requiredBytes'] as int);
    }
    return null;
  }

  @override
  Future<bool> inspectEspReuse(ApprovedManualPlan plan) async {
    if (plan.plan.esp.formatOnInstall ||
        plan.plan.esp.existingPartition == null) {
      return false;
    }
    return _inspectEspReuse(_EspReuseApproval.forManual(plan));
  }

  Future<bool> _inspectEspReuse(_EspReuseApproval plan) async {
    if (_espInspected != null) return false;
    var valid = false;
    try {
      if (await _mountReadOnlyEspProbe(plan)) {
        final rows = await _read();
        if (!_known(rows)) throw StateError('ESP probe ownership changed');
        final mounted = rows.singleWhere((m) => m.target == espProbeTarget);
        if (await _fedoraUsable(espProbeTarget, plan.manual) &&
            (!await _exists('-e', '$espProbeTarget/EFI') ||
                await _exists('-d', '$espProbeTarget/EFI'))) {
          // A replace plan was admitted counting the bytes of its proven
          // leftover folders; mountProtectedEsp re-measures after removing
          // them.
          valid =
              await _espBudget(
                espProbeTarget,
                mounted.device,
                credit: leftoverCredit(plan.manual),
              ) ==
              true;
        }
      }
    } catch (_) {
      valid = false;
    }
    final closed = _espProbe != null && await finishEspProbe();
    if (valid && closed) _espInspected = plan;
    return valid && closed;
  }

  Future<bool> _exists(String flag, String path) async {
    final result = await runner.run('test', [flag, path]);
    if (!result.started || !const [0, 1].contains(result.exitCode)) {
      throw StateError('ESP inspection failed');
    }
    return result.exitCode == 0;
  }

  Future<bool> _remountEspReadOnly() async {
    final before = await _read();
    if (!_known(before)) return false;
    final original = _owned.values.singleWhere((m) => m.target == espTarget);
    var ok = false;
    try {
      ok = await _checked('mount', [
        '-o',
        'remount,bind,ro,nosuid,nodev,noexec',
        espTarget,
      ]);
    } catch (_) {
      /* Reconcile partial remount before cleanup. */
    }
    final after = await _read();
    final rows = after.where((m) => m.id == original.id).toList();
    if (rows.length != 1 ||
        !rows.single.sameIdentity(original) ||
        _targets(after).length != _owned.length ||
        _owned.values
            .where((m) => m.id != original.id)
            .any((m) => !after.any((n) => n.same(m)))) {
      _unsafe = true;
      return false;
    }
    final current = rows.single;
    _owned[current.id] = current;
    return ok &&
        current.options.containsAll({'ro', 'nosuid', 'nodev', 'noexec'}) &&
        !current.options.contains('rw');
  }

  @override
  Future<bool> mountProtectedEsp() async {
    if (!_verified ||
        _attempted ||
        _unsafe ||
        _espProtected ||
        _espProbe != null ||
        !_reusesEsp ||
        !_espParentMounted ||
        _owned.values.any(
          (m) => const [
            espTarget,
            espOwnedTarget,
            espStageTarget,
            espProbeTarget,
          ].contains(m.target),
        )) {
      return false;
    }
    _preparingEsp = true;
    try {
      if (!await _checked('mkdir', ['-p', espStageTarget, espTarget])) {
        return false;
      }
      if (!await mount([
        '-t',
        'vfat',
        '-o',
        'rw,nosuid,nodev,noexec,umask=0077',
        _espPart!,
        espStageTarget,
      ])) {
        return false;
      }
      final rows = await _read();
      if (!_known(rows)) return false;
      final staged = rows.singleWhere((m) => m.target == espStageTarget);
      // FAT lookup is case insensitive. Never take over an existing namespace,
      // except the replaced system's own EFI/fedora, which is rewritten.
      final approved = _manualLayout?.approved;
      if (!await _fedoraUsable(espStageTarget, approved)) return false;
      final fedoraExists = await _exists('-e', '$espStageTarget/EFI/fedora');
      if (await _exists('-e', '$espStageTarget/EFI') &&
          !await _exists('-d', '$espStageTarget/EFI')) {
        return false;
      }
      final leftovers = deletableLeftoverDirectories(approved);
      if (leftovers.isNotEmpty) {
        if (!_known(await _read())) return false;
        _leftoverCleanup = await _removeLeftovers(leftovers)
            ? LeftoverCleanup.done
            : LeftoverCleanup.failed;
      }
      final budget = await _espBudget(espStageTarget, staged.device);
      if (budget != true) {
        _espSpaceShort = budget == false;
        return false;
      }
      if (!_known(await _read())) return false;
      if (!await _checked('mkdir', ['-p', '$espStageTarget/EFI']) ||
          (!fedoraExists &&
              !await _checked('mkdir', ['$espStageTarget/EFI/fedora']))) {
        return false;
      }
      if (!await mount(['--bind', espStageTarget, espTarget]) ||
          !await _remountEspReadOnly()) {
        return false;
      }
      if (!await mount([
        '--bind',
        '$espStageTarget/EFI/fedora',
        espOwnedTarget,
      ])) {
        return false;
      }
      // No full writable view may remain reachable when chroot work begins.
      if (!await unmount(espStageTarget)) return false;
      _espProtected = true;
      return await verifyProtectedEsp();
    } catch (_) {
      return false;
    } finally {
      _preparingEsp = false;
    }
  }

  /// No EFI/fedora at all, or the erased system's own one as a plain
  /// directory, rewritten in place: replace ('hide' of Ro-ASD's folder) or a
  /// manual v2 plan the helper approved with `reusesEspFedora` (D2).
  Future<bool> _fedoraUsable(String root, ApprovedManualPlan? approved) async {
    final path = '$root/EFI/fedora';
    if (await _exists('-L', path)) return false;
    if (!await _exists('-e', path)) return true;
    return (replacesRoAsdDirectory(approved) || _v2?.reusesEspFedora == true) &&
        await _exists('-d', path);
  }

  /// Removes each proven leftover folder through the writable stage view.
  /// One mount only (`--one-file-system`); a folder already gone counts as
  /// removed. False when any folder is still there afterwards.
  Future<bool> _removeLeftovers(List<String> directories) async {
    var removed = true;
    for (final directory in directories) {
      final path = '$espStageTarget/EFI/$directory';
      try {
        if (!await _exists('-e', path)) continue;
        final result = await runner.run('rm', [
          '-r',
          '--one-file-system',
          '--',
          path,
        ], timeout: const Duration(seconds: 60));
        if (!result.started ||
            result.exitCode != 0 ||
            await _exists('-e', path)) {
          removed = false;
        }
      } catch (_) {
        removed = false;
      }
    }
    return removed;
  }

  @override
  Future<bool> verifyProtectedEsp() async {
    if (!_espProtected || !_reusesEsp) return false;
    try {
      final rows = await _read();
      if (!_known(rows) ||
          rows.any(
            (m) => m.target == espStageTarget || m.target == espProbeTarget,
          )) {
        return false;
      }
      final bases = rows.where((m) => m.target == espTarget).toList();
      final owned = rows.where((m) => m.target == espOwnedTarget).toList();
      if (bases.length != 1 || owned.length != 1) return false;
      final base = bases.single, child = owned.single;
      return base.root == '/' &&
          base.type == 'vfat' &&
          base.options.containsAll({'ro', 'nosuid', 'nodev', 'noexec'}) &&
          !base.options.contains('rw') &&
          child.type == 'vfat' &&
          child.device == base.device &&
          child.source == base.source &&
          child.root.toLowerCase() == '/efi/fedora' &&
          child.options.containsAll({'rw', 'nosuid', 'nodev', 'noexec'}) &&
          !child.options.contains('ro');
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> mount(List<String> args) async {
    if (!_verified || _attempted || _unsafe || _disk == null) return false;
    final target = args.isEmpty ? '' : args.last;
    final private = args.length == 2 && args.first == '--make-rprivate';
    // /run is bound non-recursively: importing live per-user submounts
    // (fuse portal) would create mounts this session cannot unmount.
    final bind =
        args.length == 3 &&
        ((args.first == '--rbind' &&
                const ['/dev', '/proc', '/sys'].contains(args[1])) ||
            (args.first == '--bind' && args[1] == '/run')) &&
        target == '/mnt${args[1]}';
    // A v2 plan with its own /tmp partition: that is the target's /tmp, the
    // installer's scratch tmpfs never stacks on it.
    final tmp =
        args.join(' ') == '-t tmpfs tmpfs /mnt/tmp' &&
        _v2?.layout.ownsTmp != true;
    // Only a Btrfs root has a top level to mount (to create subvolumes).
    final v2Top =
        _v2 != null &&
        _v2!.layout.subvolumes.isNotEmpty &&
        _owned.isEmpty &&
        _sameArgs(args, _v2!.topLevelArgv);
    final v2Entry = _v2Entry(args);
    if (v2Entry != null &&
        !_v2MountedBefore(_v2!.layout.mounts.indexOf(v2Entry))) {
      return false;
    }
    final v2 = v2Top || v2Entry != null;
    final rootOptions = [
      'subvolid=5',
      ...StandardStorageLayout.subvolumes.keys.map(
        StandardStorageLayout.mountOptions,
      ),
    ];
    final root =
        args.length == 4 &&
        args[0] == '-o' &&
        rootOptions.contains(args[1]) &&
        args[2] == _rootPart &&
        const [
          '/mnt',
          '/mnt/home',
          '/mnt/var/log',
          '/mnt/var/cache',
          '/mnt/var/tmp',
        ].contains(target);
    final efi =
        !_reusesEsp &&
        args.length == 2 &&
        args[0] == _espPart &&
        target == espTarget;
    final boot =
        args.length == 2 && args[0] == _bootPart && target == bootTarget;
    // Root, then /boot, then the ESP: mounted in any other order, files would
    // land in a directory that a later mount hides.
    if ((boot && !_rootMounted) || (efi && !_espParentMounted)) return false;
    final probe =
        _espProbe != null &&
        _owned.isEmpty &&
        args.length == 6 &&
        args.join(' ') ==
            '-t vfat -o ro,nosuid,nodev,noexec ${_espProbe!.target} $espProbeTarget';
    final stage =
        _preparingEsp &&
        _reusesEsp &&
        args.length == 6 &&
        args.join(' ') ==
            '-t vfat -o rw,nosuid,nodev,noexec,umask=0077 $_espPart $espStageTarget';
    final espBind =
        _preparingEsp &&
        _reusesEsp &&
        args.length == 3 &&
        args.first == '--bind' &&
        ((args[1] == espStageTarget && target == espTarget) ||
            (args[1] == '$espStageTarget/EFI/fedora' &&
                target == espOwnedTarget &&
                _owned.values.any(
                  (m) =>
                      m.target == espTarget &&
                      m.options.contains('ro') &&
                      !m.options.contains('rw'),
                ))) &&
        _owned.values.any(
          (m) => m.target == espStageTarget && m.type == 'vfat',
        );
    if (!bind &&
        !tmp &&
        !v2 &&
        !root &&
        !efi &&
        !boot &&
        !private &&
        !probe &&
        !stage &&
        !espBind) {
      return false;
    }
    List<MountRecord> before;
    try {
      before = await _read();
      if (!_known(before) ||
          (private
              ? !_owned.values.any((m) => m.target == target)
              : before.any((m) => m.target == target))) {
        _unsafe = true;
        return false;
      }
    } catch (_) {
      _unsafe = true;
      return false;
    }
    String? device;
    if (v2) {
      final node = v2Top ? args[4] : _v2!.node(v2Entry!);
      final expected = v2Top
          ? _v2!.majorMinor(
              _v2!.layout.mounts.firstWhere((m) => m.mountPoint == '/'),
            )
          : _v2!.majorMinor(v2Entry!);
      final read = await runner.run('lsblk', ['-dnro', 'MAJ:MIN', node]);
      device = read.stdout.trim();
      // The node still names the partition the writer proved.
      if (!read.started || read.exitCode != 0 || device != expected) {
        return false;
      }
    } else if (root || boot || efi || probe || stage || espBind) {
      final read = await runner.run('lsblk', [
        '-dnro',
        'MAJ:MIN',
        root
            ? _rootPart!
            : boot
            ? _bootPart!
            : probe
            ? _espProbe!.target
            : _espPart!,
      ]);
      device = read.stdout.trim();
      if (!read.started ||
          read.exitCode != 0 ||
          !RegExp(r'^\d+:\d+$').hasMatch(device)) {
        return false;
      }
    }
    var ok = false;
    try {
      final result = await runner.run('mount', args);
      ok = result.started && result.exitCode == 0;
    } catch (_) {
      ok = false;
    }
    try {
      final after = await _read();
      final old = {for (final m in before) m.id: m};
      final fresh = _targets(
        after,
      ).where((m) => !old.containsKey(m.id)).toList();
      if (_targets(
            after,
          ).any((m) => old.containsKey(m.id) && !old[m.id]!.same(m)) ||
          _owned.values.any((m) => !after.any((n) => n.same(m)))) {
        _unsafe = true;
        return false;
      }
      for (final m in fresh) {
        final sourceMatches = bind
            ? before.any(
                (s) =>
                    s.target ==
                        '${args[1]}${m.target.substring(target.length)}' &&
                    s.device == m.device &&
                    s.root == m.root &&
                    s.type == m.type &&
                    s.source == m.source,
              )
            : tmp
            ? m.type == 'tmpfs' && m.target == target
            : v2
            ? _v2Matches(m, target, device!, v2Top ? null : v2Entry, args[4])
            : probe || stage || espBind
            ? m.device == device &&
                  m.target == target &&
                  m.type == 'vfat' &&
                  (target == espOwnedTarget
                      ? m.root.toLowerCase() == '/efi/fedora'
                      : m.root == '/') &&
                  m.options.containsAll({
                    probe ? 'ro' : 'rw',
                    'nosuid',
                    'nodev',
                    'noexec',
                  }) &&
                  !m.options.contains(probe ? 'rw' : 'ro')
            : (root
                      // btrfs reports an anonymous 0:NN device, never the
                      // partition MAJ:MIN; bind to the exact source instead.
                      ? RegExp(r'^0:\d+$').hasMatch(m.device) &&
                            m.source == args[2]
                      : m.device == device) &&
                  m.target == target &&
                  m.root ==
                      (root && args[1] != 'subvolid=5'
                          ? '/${args[1].split('subvol=').last}'
                          : '/') &&
                  m.type ==
                      (root
                          ? 'btrfs'
                          : boot
                          ? 'ext4'
                          : 'vfat');
        if (!below(m.target, target) || !sourceMatches || private) {
          _unsafe = true;
          return false;
        }
        _owned[m.id] = m; // Includes partial mount/rbind failure resources.
      }
      if (!private && !fresh.any((m) => m.target == target)) return false;
      return ok;
    } catch (_) {
      _unsafe = true;
      return false;
    }
  }

  /// The kernel's record of a fresh v2 mount is exactly the allowlisted one.
  /// [entry] null: the root's top level (subvolid=5).
  bool _v2Matches(
    MountRecord m,
    String target,
    String device,
    ManualV2Mount? entry,
    String node,
  ) {
    final type = entry?.type ?? 'btrfs';
    final options = entry?.options ?? const ['rw'];
    final ro = options.contains('ro');
    return (type == 'btrfs'
            // btrfs reports an anonymous 0:NN device; bind to the source.
            ? RegExp(r'^0:\d+$').hasMatch(m.device) && m.source == node
            : m.device == device && m.source == node) &&
        m.target == target &&
        m.type == type &&
        m.root == (entry?.subvolume == null ? '/' : '/${entry!.subvolume}') &&
        m.options.contains(ro ? 'ro' : 'rw') &&
        !m.options.contains(ro ? 'rw' : 'ro') &&
        const [
          'nosuid',
          'nodev',
          'noexec',
        ].every((f) => !options.contains(f) || m.options.contains(f));
  }

  @override
  Future<bool> unmount(String target) async {
    if (!_verified) return false;
    try {
      if ((await control({'op': 'idle'}))['idle'] != true) return false;
      final rows = await _read();
      final match = _owned.values.where((m) => m.target == target).toList();
      if (_unsafe ||
          !_known(rows) ||
          match.length != 1 ||
          rows.any((m) => m.target != target && below(m.target, target))) {
        return false;
      }
      final result = await runner.run('umount', [target]);
      final after = await _read();
      if (after.any((m) => m.id == match.single.id || m.target == target)) {
        return false;
      }
      _owned.remove(match.single.id);
      return result.started && result.exitCode == 0 && _known(after);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<CleanupReport> cleanup() async {
    if (!_verified) {
      return const CleanupReport(
        false,
        reason: 'Session initialization not verified',
      );
    }
    if (_attempted && _report?.success == false) return _report!;
    try {
      final rows = await _read();
      if (_unsafe || !_known(rows)) {
        _attempted = true;
        return _report = CleanupReport(
          false,
          remaining: _targets(rows).map((m) => m.target).toList(),
          reason: 'Unverified mount ownership; no unmount attempted',
        );
      }
      if (_attempted) {
        return _report ??
            const CleanupReport(false, reason: 'Cleanup already attempted');
      }
      _attempted = true;
      if ((await control({'op': 'idle'}))['idle'] != true) {
        return _report = CleanupReport(
          false,
          remaining: _targets(rows).map((m) => m.target).toList(),
          reason: 'Session children still active',
        );
      }
      var ok = true;
      final mounts = _owned.values.toList()
        ..sort(
          (a, b) =>
              b.target.split('/').length.compareTo(a.target.split('/').length),
        );
      for (final mount in mounts) {
        if (!await unmount(mount.target)) ok = false;
      }
      final remaining = _targets(await _read()).map((m) => m.target).toList();
      final idle = await control({'op': 'idle'});
      _report = CleanupReport(
        ok && remaining.isEmpty && idle['idle'] == true,
        remaining: remaining,
        reason: ok && remaining.isEmpty ? '' : 'Session cleanup incomplete',
      );
      return _report!;
    } catch (_) {
      return _report = const CleanupReport(
        false,
        reason: 'Session cleanup verification failed',
      );
    }
  }
}

/// Only explicit isMock/injected unit contexts use this implementation.
/// It provides no Linux namespace/ownership evidence and is never GUI-selectable.
class SimulatedMountSession implements MountSession {
  @override
  void useFullDiskLayout() {}
  @override
  void bindCreatedManualLayout(CreatedManualLayout layout) {}
  @override
  void bindManualV2Layout(ManualV2BoundMounts layout) {}
  @override
  Future<bool> mountReadOnlyEspProbe(ApprovedManualPlan plan) async => false;
  @override
  Future<bool> inspectEspReuse(ApprovedManualPlan plan) async => false;
  @override
  Future<bool> finishEspProbe() async => false;
  @override
  Future<bool> mountProtectedEsp() async => false;
  @override
  LeftoverCleanup? get leftoverCleanup => null;
  @override
  bool get espSpaceShort => false;
  @override
  Future<bool> verifyProtectedEsp() async => false;
  @override
  void bindCreatedFreeSpaceLayout(CreatedFreeSpaceLayout layout) {}
  SimulatedMountSession(this.runner);
  final CommandRunner runner;
  final List<String> _targets = [];
  CleanupReport? _cached;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> assertEmpty() async {}
  @override
  Future<void> validateTarget(String disk, {bool commit = false}) async {}
  @override
  Future<bool> mount(List<String> args) async {
    final result = await runner.run('mount', args);
    final ok = result.started && result.exitCode == 0;
    if (ok && !args.first.startsWith('--make-')) _targets.add(args.last);
    return ok;
  }

  @override
  Future<bool> unmount(String target) async {
    final result = await runner.run('umount', [target]);
    if (result.started && result.exitCode == 0) {
      _targets.remove(target);
      return true;
    }
    return false;
  }

  @override
  Future<CleanupReport> cleanup() async {
    if (_cached != null) return _cached!;
    var ok = true;
    for (final target in _targets.reversed.toList()) {
      if (!await unmount(target)) ok = false;
    }
    return _cached = CleanupReport(
      ok && _targets.isEmpty,
      remaining: List.of(_targets),
    );
  }
}
