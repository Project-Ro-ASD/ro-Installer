import '../target_system_settings.dart';
import '../../models/approved_manual_plan.dart';
import '../../models/approved_manual_v2_plan.dart';
import '../../models/manual_v2_mount_layout.dart';
import '../install_observation.dart';
import '../copy_progress.dart';
import '../helper_protocol.dart';
import '../../models/approved_full_disk_plan.dart';
import '../../models/approved_free_space_plan.dart';
import '../../models/detected_systems.dart';
import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_target.dart';
import 'dart:convert';
import '../command_runner.dart';
import '../mount_session.dart';
import '../install_localizer.dart';
import 'leftover_cleanup.dart';
import 'selinux_relabel.dart';

/// A started GPT worker can fail transiently while kernel partition nodes settle.
final class FreeSpaceProbeNotReady implements Exception {
  const FreeSpaceProbeNotReady();
}

/// Tüm kurulum aşamalarının eriştiği ortak bağlam (context) nesnesi.
///
/// Her aşama bu nesne üzerinden:
/// - [state] ile kurulum yapılandırmasına erişir
/// - [runCmd] ile komut çalıştırır
/// - [log] ile teknik log yazar
/// - [onProgress] ile arayüze ilerleme bildirimi gönderir
/// - [isMock] ile simülasyon modunu kontrol eder
class StageContext {
  StageContext({
    required this.state,
    required this.log,
    required this.onProgress,
    required this.commandRunner,
    required this.runCmd,
    this.localizer = const InstallLocalizer(),
    this.isMock = false,
    this.beforeFirstMutation,
    this.mountSession,
    this.observation,
    this.onCopyProgress,
    this.approvedPlan,
    this.approvedFreeSpacePlan,
    this.approvedManualPlan,
    this.approvedManualV2Plan,
    this.manualV2Supported = false,
    this.manualV2LuksSupported = false,
    this.retainedSystems = const [],
    this.bootMenuHidden = false,
  });

  /// Kurulum yapılandırma verisi (disk, storage layout, Installer UI language hint)
  final Map<String, dynamic> state;

  /// Teknik log yazma fonksiyonu
  final void Function(String message) log;

  /// Arayüze ilerleme bildirimi gönderme fonksiyonu
  final void Function(double progress, String status) onProgress;

  /// Merkezi komut çalıştırıcı
  final CommandRunner commandRunner;

  /// InstallService'deki runCmd metodu — komut çalıştırır ve sonuca göre bool döndürür
  final Future<bool> Function(
    String cmd,
    List<String> args,
    void Function(String) onLog, {
    bool isMock,
    List<int> allowedExitCodes,
  })
  runCmd;

  /// Kurulum motoru metinlerini seçilen dile çevirir.
  final InstallLocalizer localizer;

  /// Simülasyon modu aktif mi
  final bool isMock;
  final Future<void> Function()? beforeFirstMutation;
  final MountSession? mountSession;
  final InstallObservation? observation;
  final void Function(CopyProgress)? onCopyProgress;
  final ApprovedFullDiskPlan? approvedPlan;
  final ApprovedFreeSpacePlan? approvedFreeSpacePlan;
  final ApprovedManualPlan? approvedManualPlan;

  /// A manual v2 install's approval (its executor program included).
  final ApprovedManualV2Plan? approvedManualV2Plan;

  /// Whether a v2 layout can be mounted and finished (Tasks 5-7); until then
  /// the v2 path refuses before its first write. Tests set it to reach the
  /// executor.
  final bool manualV2Supported;

  /// Phase 2a / F: whether a plan with encrypted (LUKS) rows may be written
  /// (`manualV2LuksImplemented`); off, such a plan is refused before the
  /// first write. Tests set it to reach the LUKS steps.
  final bool manualV2LuksSupported;

  /// Phase 2a / F: the LUKS mappers this install opened and has not closed
  /// (GPT numbers); the mount session's cleanup closes them after the
  /// unmounts.
  final Set<int> openLuksMappers = {};

  /// Phase 2a / F review 1: the console keyboard the target gets when a row
  /// is encrypted (stage 2 maps the live layout, stage 7 writes it).
  TargetKeyboardSettings? luksKeyboard;

  /// The next step of the v2 program to run: set by stage 2 to its first mkfs
  /// step, by stage 3 to the end. Null until stage 2 finished.
  int? manualV2NextStep;

  /// A manual v2 install's mount allowlist, bound to the proven nodes: set
  /// by stage 4 (Task 6's fstab and the finalization read it; its
  /// `layout.ownsTmp` means no scratch tmpfs on /mnt/tmp).
  ManualV2BoundMounts? manualV2Mounts;

  /// What the installed system says about a v2 layout (fstab, cmdline,
  /// metadata); null until stage 4 bound the mounts.
  ManualV2Target? get manualV2Target {
    final approved = approvedManualV2Plan, bound = manualV2Mounts;
    if (approved == null || bound == null) return null;
    final guids = approved.approval['allocationGuids'];
    try {
      return _manualV2Target ??= ManualV2Target(
        approved.plan,
        bound.layout,
        (guids as Map<String, dynamic>)['partitions'] as Map<String, dynamic>,
      );
    } on Object {
      return null;
    }
  }

  ManualV2Target? _manualV2Target;

  /// Identities of every row of [manualV2Target], read by stage 6 after the
  /// copy (and re-read by stage 8, which requires them unchanged).
  Map<int, ManualV2Identity>? manualV2Identities;

  /// A v2 layout that stage 4 mounted and stages 6-8 may finish.
  bool get usesManualV2Layout =>
      approvedStateMatches &&
      approvedManualV2Plan != null &&
      manualV2Supported &&
      manualV2Target != null &&
      manualV2TargetProblem(approvedManualV2Plan!.plan) == null;

  /// The proven kernel node of a mounted v2 slot.
  String _manualV2Node(int number) {
    final bound = manualV2Mounts!;
    return bound.node(
      bound.layout.mounts.firstWhere((m) => m.number == number),
    );
  }

  /// Operating systems that survive this installation (helper-validated).
  /// The backend always supplies this; the default only serves tests and the
  /// helper-less automatic profile path, which retain nothing.
  final List<DetectedSystem> retainedSystems;

  /// Whether the boot menu may stay hidden (no retained or unknown systems).
  final bool bootMenuHidden;

  /// The menu policy stages 7 and 8 write and check: [bootMenuHidden], except
  /// for a manual v2 Btrfs root without a separate /boot (phase 2a / C,
  /// review decision a), which always gets a visible menu: GRUB keeps
  /// boot_success in the Btrfs env_block, but Fedora's grub2-set-bootflag only
  /// writes the grubenv file, so auto-hide would not work reliably there.
  bool get bootMenuHiddenApplied =>
      bootMenuHidden && manualV2Target?.grubBlsDir == null;

  /// Set by stage 9; null while nothing was decided.
  SelinuxRelabel? selinuxRelabel;

  /// Replace installs only: whether the proven leftovers of the old system
  /// (ESP folders, then their firmware entries) were removed. Null when there
  /// was nothing to remove.
  LeftoverCleanup? leftoverCleanup;

  /// The full-disk table read back after partitioning; null until then.
  GptDiskSnapshot? verifiedFullDiskLayout;
  CreatedManualLayout? _createdManualLayout;
  CreatedManualLayout? get createdManualLayout => _createdManualLayout;

  /// The ESP is kept and mounted the protected way (v1 reuse, or a v2 keep
  /// row at /boot/efi).
  bool get reusesEsp =>
      approvedManualPlan?.plan.esp.formatOnInstall == false ||
      (approvedManualV2Plan?.plan.partitions.any(
            (p) =>
                p.mountPoint == '/boot/efi' && p.operation == ManualV2Kind.keep,
          ) ??
          false);
  void bindCreatedManualLayout(CreatedManualLayout layout) {
    if (approvedManualPlan == null ||
        !samePlanValue(approvedManualPlan!.json, layout.approved.json)) {
      throw const FormatException('Unowned manual layout');
    }
    mountSession?.bindCreatedManualLayout(layout);
    _createdManualLayout = layout;
  }

  Future<bool> formattedManualEspFitsSource() async {
    final plan = approvedManualPlan!.plan;
    final bytes =
        (plan.esp.endSector - plan.esp.startSector + 1) *
        plan.snapshot.logicalSectorBytes;
    try {
      final result = await commandRunner.run('/usr/bin/python3', [
        '-I',
        '/usr/libexec/ro_installer_manual.py',
        '--new-efi-budget',
        '$bytes',
      ], timeout: const Duration(seconds: 10));
      if (!result.started ||
          result.exitCode != 0 ||
          utf8.encode(result.stdout).length > 4096) {
        return false;
      }
      final value = decodeProtocolObject(result.stdout);
      return exactFields(value, {
            'requiredBytes',
            'availableBytes',
            'sourceBytes',
            'fileCount',
            'clusterBytes',
            'sufficient',
          }) &&
          value['availableBytes'] is int &&
          value['availableBytes'] == bytes &&
          value['sufficient'] == true &&
          value['clusterBytes'] is int &&
          value['clusterBytes'] == 1048576 &&
          value['requiredBytes'] is int &&
          value['sourceBytes'] is int &&
          value['sourceBytes'] > 0 &&
          value['sourceBytes'] <= 1073741824 &&
          value['requiredBytes'] >= value['sourceBytes'] + 16777216 &&
          value['requiredBytes'] <= bytes &&
          value['fileCount'] is int &&
          value['fileCount'] >= 2 &&
          value['fileCount'] <= 4096;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> probeManualMetadata() async {
    final approved = approvedManualPlan!;
    // A shrink proof masks N's end sector only (the helper's shrink_slots).
    final shrunk = approved.shrink?.shrunkNumber;
    final result = await commandRunner.run('/usr/bin/python3', [
      '-I',
      '/usr/libexec/ro_installer_manual.py',
      '--layout',
      approved.plan.snapshot.device.path,
      jsonEncode(approved.plan.snapshot.device.json),
      jsonEncode([?shrunk, ...approved.newSlots]),
      if (shrunk != null) '$shrunk',
    ], timeout: const Duration(seconds: 12));
    if (!result.started ||
        result.exitCode != 0 ||
        utf8.encode(result.stdout).length > 8192) {
      throw const FormatException('Manual metadata probe failed');
    }
    final value = decodeProtocolObject(result.stdout);
    if (!exactFields(value, {'snapshot', 'preservationFingerprint'}) ||
        value['preservationFingerprint'] is! String) {
      throw const FormatException('Invalid manual metadata proof');
    }
    return value;
  }

  Future<bool> verifyManualLayoutNow() async {
    if (_createdManualLayout == null || !approvedStateMatches) return false;
    try {
      final value = await probeManualMetadata();
      return samePlanValue(
            value['snapshot'],
            _createdManualLayout!.snapshot.json,
          ) &&
          value['preservationFingerprint'] ==
              approvedManualPlan!.preservationFingerprint;
    } catch (_) {
      return false;
    }
  }

  CreatedFreeSpaceLayout? _createdFreeSpaceLayout;
  CreatedFreeSpaceLayout? get createdFreeSpaceLayout => _createdFreeSpaceLayout;
  void bindCreatedFreeSpaceLayout(CreatedFreeSpaceLayout layout) {
    if (approvedFreeSpacePlan == null ||
        !samePlanValue(approvedFreeSpacePlan!.json, layout.approved.json)) {
      throw const FormatException('Unowned storage layout');
    }
    mountSession?.bindCreatedFreeSpaceLayout(layout);
    _createdFreeSpaceLayout = layout;
  }

  bool get approvedStateMatches =>
      matchesApprovedPlan(state, expected: approvedPlan) &&
      (approvedFreeSpacePlan == null ||
          approvedFreeSpacePlan!.matchesState(state)) &&
      (approvedManualPlan == null || approvedManualPlan!.matchesState(state)) &&
      (approvedManualV2Plan == null ||
          approvedManualV2Plan!.matchesState(state));
  bool get usesStandardStorage =>
      approvedStateMatches &&
      (state['fileSystem'] ?? 'btrfs') == 'btrfs' &&
      ((state['partitionMethod'] ?? 'full') == 'full' ||
          (usesManualLayout &&
              approvedManualPlan != null &&
              _createdManualLayout != null) ||
          (state['partitionMethod'] == 'free_space' &&
              approvedFreeSpacePlan != null &&
              _createdFreeSpaceLayout != null &&
              approvedStateMatches));

  /// Manual, replace and shrink installs share the approved manual layout.
  bool get usesManualLayout =>
      state['partitionMethod'] == 'manual' ||
      state['partitionMethod'] == 'replace' ||
      state['partitionMethod'] == 'shrink';
  String _fullPartition(int number) {
    final disk = state['selectedDisk'] as String;
    return '$disk${disk.contains('nvme') || disk.contains('mmcblk') || disk.contains('loop') ? 'p' : ''}$number';
  }

  String get rootPartition => approvedManualV2Plan != null
      ? _manualV2Node(manualV2Target!.root.number)
      : usesManualLayout
      ? _createdManualLayout!.rootPath
      : state['partitionMethod'] == 'free_space'
      ? _createdFreeSpaceLayout!.rootPath
      : _fullPartition(3);
  String get bootPartition => approvedManualV2Plan != null
      ? _manualV2Node(manualV2Target!.boot.number)
      : usesManualLayout
      ? _createdManualLayout!.bootPath
      : state['partitionMethod'] == 'free_space'
      ? _createdFreeSpaceLayout!.bootPath
      : _fullPartition(2);
  String get espPartition => approvedManualV2Plan != null
      ? _manualV2Node(manualV2Target!.esp.number)
      : usesManualLayout
      ? _createdManualLayout!.espPath
      : state['partitionMethod'] == 'free_space'
      ? _createdFreeSpaceLayout!.espPath
      : _fullPartition(1);
  Future<Map<String, dynamic>> probeFreeSpaceMetadata({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final approved = approvedFreeSpacePlan!;
    final result = await commandRunner.run('/usr/bin/python3', [
      '-I',
      '/usr/libexec/ro_installer_gpt.py',
      '--probe',
      approved.plan.snapshot.device.path,
      jsonEncode(approved.plan.snapshot.device.json),
      '--preserve-slots',
      jsonEncode([
        approved.plan.espNumber,
        approved.plan.bootNumber,
        approved.plan.rootNumber,
      ]),
    ], timeout: timeout);
    if (!result.started || utf8.encode(result.stdout).length > 8192) {
      throw const FormatException('GPT verification failed');
    }
    if (result.exitCode != 0) throw const FreeSpaceProbeNotReady();
    final value = decodeProtocolObject(result.stdout);
    if (!exactFields(value, {'snapshot', 'preservationFingerprint'}) ||
        value['preservationFingerprint'] is! String) {
      throw const FormatException('Invalid GPT proof');
    }
    return value;
  }

  Future<bool> verifyFreeSpaceLayoutNow() async {
    if (approvedFreeSpacePlan == null ||
        _createdFreeSpaceLayout == null ||
        !approvedStateMatches) {
      return false;
    }
    try {
      final value = await probeFreeSpaceMetadata();
      return samePlanValue(
            value['snapshot'],
            _createdFreeSpaceLayout!.snapshot.json,
          ) &&
          value['preservationFingerprint'] ==
              approvedFreeSpacePlan!.preservationFingerprint;
    } catch (_) {
      return false;
    }
  }

  String t(
    String key,
    String fallback, [
    Map<String, String> placeholders = const {},
  ]) {
    return localizer.t(key, fallback, placeholders);
  }

  void progress(
    double progress,
    String key,
    String fallback, [
    Map<String, String> placeholders = const {},
  ]) {
    onProgress(progress, t(key, fallback, placeholders));
  }
}
