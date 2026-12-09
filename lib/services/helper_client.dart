import '../models/manual_candidate.dart';
import '../models/manual_installation_plan.dart';
import '../models/manual_plan_v2.dart';
import '../models/manual_v2_luks.dart';
import '../models/manual_v2_validation.dart';
import '../models/replace_candidate.dart';
import '../models/replace_installation_plan.dart';
import '../models/shrink_candidate.dart';
import '../models/shrink_installation_plan.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'helper_protocol.dart';
import 'copy_progress.dart';
import '../models/approved_full_disk_plan.dart';
import '../models/gpt_disk_snapshot.dart';
import '../models/detected_systems.dart';
import '../models/free_space_installation_plan.dart';
import 'session_report.dart';

abstract class HelperProcess {
  Stream<List<int>> get output;
  Stream<List<int>> get diagnostics;
  Future<int> get exitCode;
  void send(String value);

  /// Phase 2a / F: raw bytes (the passphrase frame), handed to the process
  /// before this completes, so the caller may zero [value] afterwards.
  Future<void> sendBytes(List<int> value);
  Future<void> closeInput();
  void terminate();
}

typedef HelperProcessStarter =
    Future<HelperProcess> Function(String executable, List<String> args);

class _NativeHelperProcess implements HelperProcess {
  _NativeHelperProcess(this.process);
  final Process process;
  @override
  Stream<List<int>> get output => process.stdout;
  @override
  Stream<List<int>> get diagnostics => process.stderr;
  @override
  Future<int> get exitCode => process.exitCode;
  @override
  void send(String value) => process.stdin.write(value);
  @override
  Future<void> sendBytes(List<int> value) async {
    process.stdin.add(value);
    await process.stdin.flush();
  }

  @override
  Future<void> closeInput() => process.stdin.close();
  @override
  void terminate() {
    process.kill();
  }
}

class HelperException implements Exception {
  const HelperException(this.code, [this.message]);
  final String code;

  /// Helper-supplied message (already length-validated), if any. Only used to
  /// tell apart refusals that share one code; never shown verbatim.
  final String? message;
  @override
  String toString() => 'Installer helper: $code';
}

class HelperClient {
  HelperClient({
    HelperProcessStarter? start,
    this.readTimeout = const Duration(minutes: 2),
    this.protocolVersion = 1,
  }) : _start = start ?? _startNative;
  static final instance = HelperClient();
  final HelperProcessStarter _start;
  final int protocolVersion;
  final Duration readTimeout;

  /// validate-replace-plan mounts and reads the replaced partition and the
  /// ESP under its own bounds; it gets its own wait, not [readTimeout].
  static const replaceValidationTimeout = Duration(seconds: 150);

  /// validate-shrink-plan reads the systems, the table, one partition's facts
  /// (an ext4/Btrfs check may take the helper's full 130 s bound), the row
  /// (the shrink candidates worker, killed after 75 s) and the ESP, each under
  /// its own bound.
  static const shrinkValidationTimeout = Duration(seconds: 345);

  /// describe-shrink-candidates does the same for every partition that may
  /// hold a shrinkable file system, one after another: a fixed part (with
  /// the 75 s candidates worker) plus the helper's per-partition bound (130 s
  /// for ext4/Btrfs, the larger one).
  static const shrinkDescribeBaseTimeout = Duration(seconds: 215);
  static const shrinkPerPartitionTimeout = Duration(seconds: 130);
  static Duration shrinkDescribeTimeout(GptDiskSnapshot snapshot) =>
      shrinkDescribeBaseTimeout +
      shrinkPerPartitionTimeout *
          snapshot.partitions
              .where(
                (p) =>
                    (p.typeGuid == ManualInstallationPlan.basicDataTypeGuid ||
                        p.typeGuid == ManualInstallationPlan.rootTypeGuid) &&
                    int.parse(p.attributesHex[15], radix: 16) & 1 == 0,
              )
              .length;
  static const executable = '/usr/bin/pkexec';
  static const arguments = [
    '--disable-internal-agent',
    '/usr/libexec/ro-installer-helper',
    '--protocol=1',
  ];
  static Future<HelperProcess> _startNative(
    String executable,
    List<String> args,
  ) async => _NativeHelperProcess(
    await Process.start(executable, args, runInShell: false),
  );

  Future<DeviceIdentity> probe(String disk) async {
    if (!DeviceIdentity.pathPattern.hasMatch(disk)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call({
      'protocolVersion': protocolVersion,
      'operation': 'probe-disk',
      'disk': disk,
    });
    try {
      if (!exactFields(result, {
            'protocolVersion',
            'type',
            'operation',
            'ok',
            'device',
          }) ||
          result['device'] is! Map<String, dynamic>) {
        throw const FormatException();
      }
      final identity = DeviceIdentity.fromJson(result['device']);
      if (identity.path != disk) throw const FormatException();
      return identity;
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<void> install(
    DeviceIdentity identity,
    void Function(double, String) onProgress,
  ) => installWithReport(identity, onProgress);

  /// Read-only scan of EFI System Partitions for installed operating systems.
  Future<DetectedSystems> probeSystems() async {
    if (protocolVersion != 2) throw const HelperException('INVALID_REQUEST');
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'probe-systems',
    });
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'systems',
        'unreadable',
        'systemsFingerprint',
      })) {
        throw const FormatException();
      }
      return DetectedSystems.fromJson({
        'systems': result['systems'],
        'unreadable': result['unreadable'],
        'systemsFingerprint': result['systemsFingerprint'],
      });
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  /// The manual v2 probe: a GPT snapshot with names, or for a disk without a
  /// usable GPT the 'other' form (a new table only). Up to 64 entries.
  Future<DiskTableSnapshot> probeManualV2(String disk) async {
    if (protocolVersion != 2 || !DeviceIdentity.pathPattern.hasMatch(disk)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'probe-manual-v2',
      'disk': disk,
    }, lineLimit: helperV2ManualLineLimit);
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'snapshot',
      })) {
        throw const FormatException();
      }
      final snapshot = DiskTableSnapshot.fromJson(result['snapshot']);
      if (snapshot.device.path != disk ||
          snapshot is GptDiskSnapshot && snapshot.schemaVersion != 2) {
        throw const FormatException();
      }
      return snapshot;
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<GptDiskSnapshot> probeFreeSpace(String disk) async {
    if (protocolVersion != 2 || !DeviceIdentity.pathPattern.hasMatch(disk)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'probe-free-space',
      'disk': disk,
    });
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'snapshot',
      })) {
        throw const FormatException();
      }
      final snapshot = GptDiskSnapshot.fromV1Json(result['snapshot']);
      if (snapshot.device.path != disk || snapshot.partitions.length > 32) {
        throw const FormatException();
      }
      return snapshot;
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<FreeSpaceInstallationPlan> validateFreeSpacePlan(
    FreeSpaceInstallationPlan proposed,
  ) async {
    if (protocolVersion != 2) throw const HelperException('INVALID_REQUEST');
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'validate-free-space-plan',
      'disk': proposed.snapshot.device.path,
      'expectedDevice': proposed.snapshot.device.expected,
      'tableFingerprint': proposed.snapshot.tableFingerprint,
      'selectedExtent': proposed.selectedExtent.json,
    });
    if (!exactFields(result, {
          'protocolVersion',
          'type',
          'operation',
          'ok',
          'plan',
        }) ||
        !samePlanValue(result['plan'], proposed.intentJson)) {
      throw const HelperException('PROTOCOL_ERROR');
    }
    return proposed;
  }

  /// The helper's whole v2 admission (fresh probe, rebuilt plan, every rule)
  /// of [plan] under the lease. [eraseSystems] is the full-disk confirmation,
  /// after the user saw what the plan erases (a new table, or OS partitions an
  /// existing table deletes or formats); without it such a plan is refused
  /// (`erase_systems`), with it a plan that erases nothing (`nothing_to_erase`).
  /// Refusals come back as [HelperException]s whose [ManualV2Refusal.parse]
  /// tells which rule and partition.
  Future<ManualV2Validation> validateManualPlanV2(
    ManualPlanV2 plan, {
    required String systemsFingerprint,
    bool eraseSystems = false,
  }) async {
    final request = {
      'protocolVersion': 2,
      'operation': 'validate-manual-plan',
      'disk': plan.snapshot.device.path,
      'expectedDevice': plan.snapshot.device.expected,
      'tableFingerprint': plan.snapshot.tableFingerprint,
      'systemsFingerprint': systemsFingerprint,
      'manual': plan.request.json,
      'eraseSystems': eraseSystems,
    };
    if (protocolVersion != 2 ||
        !DetectedSystems.validFingerprint(systemsFingerprint) ||
        utf8.encode(jsonEncode(request)).length >
            ManualPlanV2Rules.maxRequestJson) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call(
      request,
      readLimit: manualV2ValidationTimeout(plan),
      lineLimit: helperV2ManualLineLimit,
    );
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'plan',
        'erasedSystems',
        'reusesEspFedora',
      })) {
        throw const FormatException();
      }
      return ManualV2Validation.fromHelper(
        result['plan'],
        result['erasedSystems'],
        plan,
        eraseSystems: eraseSystems,
        reusesEspFedora: result['reusesEspFedora'],
      );
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  /// validate-manual-plan (v2) reads the systems (30 s), probes the table
  /// four times (30 s each), runs the read-only inspection worker (killed
  /// after 120 s) and, per resized partition other than XFS, the file-system
  /// facts engine (130 s).
  static const manualV2ValidationBaseTimeout = Duration(seconds: 300);
  static Duration manualV2ValidationTimeout(ManualPlanV2 plan) =>
      manualV2ValidationBaseTimeout +
      shrinkPerPartitionTimeout *
          plan.partitions
              .where(
                (p) =>
                    p.operation == ManualV2Kind.resize && p.fileSystem != 'xfs',
              )
              .length;

  /// Read-only, for display: what is on the partitions a role could use.
  Future<Map<int, ManualCandidate>> describeManualCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    if (protocolVersion != 2) throw const HelperException('INVALID_REQUEST');
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'describe-manual-candidates',
      'disk': snapshot.device.path,
      'expectedDevice': snapshot.device.expected,
      'tableFingerprint': snapshot.tableFingerprint,
    });
    if (!exactFields(result, {
      'protocolVersion',
      'type',
      'operation',
      'ok',
      'candidates',
    })) {
      throw const HelperException('PROTOCOL_ERROR');
    }
    return ManualCandidate.listFromJson(result['candidates'], snapshot);
  }

  /// Read-only, for display: which partitions could be replaced and why not.
  Future<ReplaceCandidates> describeReplaceCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    if (protocolVersion != 2) throw const HelperException('INVALID_REQUEST');
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'describe-replace-candidates',
      'disk': snapshot.device.path,
      'expectedDevice': snapshot.device.expected,
      'tableFingerprint': snapshot.tableFingerprint,
    });
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'candidates',
        'esp',
        'espReason',
      })) {
        throw const FormatException();
      }
      return ReplaceCandidates.fromJson(
        result['candidates'],
        result['esp'],
        result['espReason'],
        snapshot,
      );
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  /// The helper builds the plan for partition [number] from fresh evidence;
  /// the answer is believed only if it is the canonical plan for that very
  /// partition (GUID and file system as the user saw them).
  Future<ReplaceInstallationPlan> validateReplacePlan(
    GptDiskSnapshot snapshot,
    ReplaceCandidate candidate, {
    required String systemsFingerprint,
  }) async {
    final partition = snapshot.partitions
        .where((p) => p.number == candidate.number)
        .firstOrNull;
    if (protocolVersion != 2 ||
        partition == null ||
        !candidate.selectable ||
        !DetectedSystems.validFingerprint(systemsFingerprint)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'validate-replace-plan',
      'disk': snapshot.device.path,
      'expectedDevice': snapshot.device.expected,
      'tableFingerprint': snapshot.tableFingerprint,
      'systemsFingerprint': systemsFingerprint,
      'replace': {
        'number': candidate.number,
        'partitionGuid': partition.partitionGuid,
        'fsUuid': candidate.fsUuid,
      },
    }, readLimit: replaceValidationTimeout);
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'plan',
      })) {
        throw const FormatException();
      }
      final plan = ReplaceInstallationPlan.fromHelper(result['plan'], snapshot);
      if (plan.replacedNumber != candidate.number ||
          plan.replaced.partitionGuid != partition.partitionGuid ||
          plan.content.fsUuid != candidate.fsUuid ||
          plan.content.fileSystem != candidate.fileSystem) {
        throw const FormatException('Plan is for another partition');
      }
      return plan;
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  /// Read-only, for display: which NTFS, ext4 and Btrfs partitions could be
  /// shrunk and why not.
  Future<ShrinkCandidates> describeShrinkCandidates(
    GptDiskSnapshot snapshot,
  ) async {
    if (protocolVersion != 2) throw const HelperException('INVALID_REQUEST');
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'describe-shrink-candidates',
      'disk': snapshot.device.path,
      'expectedDevice': snapshot.device.expected,
      'tableFingerprint': snapshot.tableFingerprint,
    }, readLimit: shrinkDescribeTimeout(snapshot));
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'candidates',
        'esp',
        'espReason',
      })) {
        throw const FormatException();
      }
      return ShrinkCandidates.fromJson(
        result['candidates'],
        result['esp'],
        result['espReason'],
        snapshot,
      );
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  /// The helper builds the plan for [candidate] with [roBytes] for Ro-ASD from
  /// fresh evidence; the answer is believed only if it is the canonical plan
  /// for that very partition, volume state and size.
  Future<ShrinkInstallationPlan> validateShrinkPlan(
    GptDiskSnapshot snapshot,
    ShrinkCandidate candidate,
    int roBytes, {
    required String systemsFingerprint,
  }) async {
    final partition = snapshot.partitions
        .where((p) => p.number == candidate.number)
        .firstOrNull;
    final fingerprint = candidate.inspectionFingerprint;
    final fileSystem = candidate.fileSystem;
    if (protocolVersion != 2 ||
        partition == null ||
        fingerprint == null ||
        fileSystem == null ||
        !candidate.selectable ||
        roBytes != clampRoBytes(candidate, roBytes) ||
        !DetectedSystems.validFingerprint(systemsFingerprint)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call({
      'protocolVersion': 2,
      'operation': 'validate-shrink-plan',
      'disk': snapshot.device.path,
      'expectedDevice': snapshot.device.expected,
      'tableFingerprint': snapshot.tableFingerprint,
      'systemsFingerprint': systemsFingerprint,
      'shrink': {
        'number': candidate.number,
        'roBytes': roBytes,
        'partitionGuid': partition.partitionGuid,
        'inspectionFingerprint': fingerprint,
        'fileSystem': fileSystem,
      },
    }, readLimit: shrinkValidationTimeout);
    try {
      if (!exactFields(result, {
        'protocolVersion',
        'type',
        'operation',
        'ok',
        'plan',
      })) {
        throw const FormatException();
      }
      final plan = ShrinkInstallationPlan.fromHelper(result['plan'], snapshot);
      final shrunk = plan.shrunk;
      if (shrunk.number != candidate.number ||
          shrunk.partitionGuid != partition.partitionGuid ||
          shrunk.inspectionFingerprint != fingerprint ||
          shrunk.fileSystem != fileSystem ||
          shrunk.roBytes != roBytes ||
          shrunk.resume != candidate.resumable ||
          // A resumed volume's tail is the one the row announced.
          (shrunk.resume &&
              candidate.sizeBytes - shrunk.targetBytes !=
                  candidate.roMinBytes)) {
        throw const FormatException('Plan is for another partition');
      }
      return plan;
    } on FormatException {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  /// A v2 manual install (Task 8 calls it after [validateManualPlanV2]): the
  /// canonical request and the table it was made on; the helper re-admits it,
  /// allocates the identities, builds the executor program and runs the
  /// backend. [confirmedErasedSystems] is exactly the
  /// [ManualV2Validation.erasedSystems] list the user confirmed (empty when
  /// nothing is erased); the helper refuses the install, and again at its
  /// ready gate, unless what the plan erases is still exactly that list.
  /// [confirmedReusesEspFedora] is the [ManualV2Validation.reusesEspFedora]
  /// verdict the Summary showed (D2); the helper requires it unchanged.
  Future<void> installManualV2(
    ManualPlanV2 plan,
    void Function(double, String) onProgress, {
    required String systemsFingerprint,
    required List<ManualV2ErasedSystem> confirmedErasedSystems,
    required bool confirmedReusesEspFedora,
    LuksPassphrase? passphrase,
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(SessionReport?, String)? onReport,
    void Function(FailureDetail)? onFailureDetail,
  }) async {
    // Phase 2a / F: a passphrase exactly when a row is encrypted; it goes
    // only into the frame after the request (never the request itself).
    final encrypts = plan.partitions.any((p) => p.encrypt);
    if (encrypts != (passphrase != null) || passphrase?.disposed == true) {
      throw const HelperException('INVALID_REQUEST');
    }
    final request = {
      'protocolVersion': 2,
      'operation': 'install-manual',
      'disk': plan.snapshot.device.path,
      'expectedDevice': plan.snapshot.device.expected,
      'confirmDestructive': true,
      'confirmedSystemsFingerprint': systemsFingerprint,
      'tableFingerprint': plan.snapshot.tableFingerprint,
      'manual': plan.request.json,
      'confirmedErasedSystems': [
        for (final row in confirmedErasedSystems) row.json,
      ],
      'confirmedReusesEspFedora': confirmedReusesEspFedora,
      'uiLanguage': ?uiLanguage,
      if (onCopyProgress != null) 'includeCopyProgress': true,
      if (onFailureDetail != null) 'includeFailureTail': true,
    };
    if (protocolVersion != 2 ||
        !DetectedSystems.validFingerprint(systemsFingerprint) ||
        !ManualV2ErasedSystem.canonicalList(confirmedErasedSystems) ||
        confirmedReusesEspFedora &&
            (plan.newTable || confirmedErasedSystems.isEmpty) ||
        uiLanguage != null && !installerUiLanguages.contains(uiLanguage) ||
        utf8.encode(jsonEncode(request)).length >
            ManualPlanV2Rules.maxRequestJson) {
      throw const HelperException('INVALID_REQUEST');
    }
    // Review 3: the frame is the only copy from here on (zeroed by _call);
    // the selection's buffer is zeroed before the helper even starts.
    final frame = passphrase?.frame();
    passphrase?.dispose();
    final result = await _call(
      request,
      onProgress: onProgress,
      onCopyProgress: onCopyProgress,
      onReport: onReport,
      onFailureDetail: onFailureDetail,
      secret: frame,
    );
    if (!exactFields(result, {
          'protocolVersion',
          'type',
          'operation',
          'ok',
          'installed',
        }) ||
        result['installed'] != true) {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<void> installReplace(
    ReplaceInstallationPlan plan,
    void Function(double, String) onProgress, {
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(SessionReport?, String)? onReport,
    void Function(FailureDetail)? onFailureDetail,
    required String systemsFingerprint,
  }) async {
    if (protocolVersion != 2 ||
        !DetectedSystems.validFingerprint(systemsFingerprint) ||
        uiLanguage != null && !installerUiLanguages.contains(uiLanguage)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call(
      {
        'protocolVersion': 2,
        'operation': 'install-replace',
        'disk': plan.snapshot.device.path,
        'expectedDevice': plan.snapshot.device.expected,
        'confirmDestructive': true,
        'confirmedPlan': plan.json,
        'confirmedSystemsFingerprint': systemsFingerprint,
        'uiLanguage': ?uiLanguage,
        if (onCopyProgress != null) 'includeCopyProgress': true,
        if (onFailureDetail != null) 'includeFailureTail': true,
      },
      onProgress: onProgress,
      onCopyProgress: onCopyProgress,
      onReport: onReport,
      onFailureDetail: onFailureDetail,
    );
    if (!exactFields(result, {
          'protocolVersion',
          'type',
          'operation',
          'ok',
          'installed',
        }) ||
        result['installed'] != true) {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<void> installShrink(
    ShrinkInstallationPlan plan,
    void Function(double, String) onProgress, {
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(SessionReport?, String)? onReport,
    void Function(FailureDetail)? onFailureDetail,
    required String systemsFingerprint,
  }) async {
    if (protocolVersion != 2 ||
        !DetectedSystems.validFingerprint(systemsFingerprint) ||
        uiLanguage != null && !installerUiLanguages.contains(uiLanguage)) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call(
      {
        'protocolVersion': 2,
        'operation': 'install-shrink',
        'disk': plan.snapshot.device.path,
        'expectedDevice': plan.snapshot.device.expected,
        'confirmDestructive': true,
        'confirmedPlan': plan.json,
        'confirmedSystemsFingerprint': systemsFingerprint,
        'uiLanguage': ?uiLanguage,
        if (onCopyProgress != null) 'includeCopyProgress': true,
        if (onFailureDetail != null) 'includeFailureTail': true,
      },
      onProgress: onProgress,
      onCopyProgress: onCopyProgress,
      onReport: onReport,
      onFailureDetail: onFailureDetail,
    );
    if (!exactFields(result, {
          'protocolVersion',
          'type',
          'operation',
          'ok',
          'installed',
        }) ||
        result['installed'] != true) {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<void> installWithReport(
    DeviceIdentity identity,
    void Function(double, String) onProgress, {
    void Function(SessionReport? report, String status)? onReport,
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(FailureDetail)? onFailureDetail,
    ApprovedFullDiskPlan? confirmedPlan,
    String? systemsFingerprint,
  }) async {
    // Protocol 2 binds the install to the confirmed detected systems; v1 has no such field.
    if ((protocolVersion == 2) != (systemsFingerprint != null) ||
        (systemsFingerprint != null &&
            !DetectedSystems.validFingerprint(systemsFingerprint)) ||
        (confirmedPlan != null &&
            (protocolVersion != 2 ||
                !samePlanValue(confirmedPlan.device.json, identity.json))) ||
        (onCopyProgress != null && protocolVersion != 2) ||
        (onFailureDetail != null && protocolVersion != 2) ||
        uiLanguage != null &&
            (protocolVersion != 2 ||
                !installerUiLanguages.contains(uiLanguage))) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call(
      {
        ...identity.installRequest,
        'protocolVersion': protocolVersion,
        'confirmedSystemsFingerprint': ?systemsFingerprint,
        'uiLanguage': ?uiLanguage,
        if (onCopyProgress != null) 'includeCopyProgress': true,
        if (onFailureDetail != null) 'includeFailureTail': true,
        if (confirmedPlan != null) 'confirmedPlan': confirmedPlan.json,
      },
      onProgress: onProgress,
      onReport: onReport,
      onCopyProgress: onCopyProgress,
      onFailureDetail: onFailureDetail,
    );
    if (!exactFields(result, {
          'protocolVersion',
          'type',
          'operation',
          'ok',
          'installed',
        }) ||
        result['installed'] != true) {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<void> installFreeSpace(
    FreeSpaceInstallationPlan plan,
    void Function(double, String) onProgress, {
    String? uiLanguage,
    void Function(CopyProgress)? onCopyProgress,
    void Function(SessionReport?, String)? onReport,
    void Function(FailureDetail)? onFailureDetail,
    required String systemsFingerprint,
  }) async {
    if (protocolVersion != 2 ||
        !DetectedSystems.validFingerprint(systemsFingerprint) ||
        plan.snapshot.partitions.length > 30 ||
        (uiLanguage != null && !installerUiLanguages.contains(uiLanguage))) {
      throw const HelperException('INVALID_REQUEST');
    }
    final result = await _call(
      {
        'protocolVersion': 2,
        'operation': 'install-free-space',
        'disk': plan.snapshot.device.path,
        'expectedDevice': plan.snapshot.device.expected,
        'confirmDestructive': true,
        'confirmedPlan': plan.intentJson,
        'confirmedSystemsFingerprint': systemsFingerprint,
        'uiLanguage': ?uiLanguage,
        if (onCopyProgress != null) 'includeCopyProgress': true,
        if (onFailureDetail != null) 'includeFailureTail': true,
      },
      onProgress: onProgress,
      onCopyProgress: onCopyProgress,
      onReport: onReport,
      onFailureDetail: onFailureDetail,
    );
    if (!exactFields(result, {
          'protocolVersion',
          'type',
          'operation',
          'ok',
          'installed',
        }) ||
        result['installed'] != true) {
      throw const HelperException('PROTOCOL_ERROR');
    }
  }

  Future<Map<String, dynamic>> _call(
    Map<String, dynamic> request, {
    void Function(double, String)? onProgress,
    void Function(SessionReport? report, String status)? onReport,
    void Function(CopyProgress)? onCopyProgress,
    void Function(FailureDetail)? onFailureDetail,
    Duration? readLimit,
    int lineLimit = helperLineLimit,
    Uint8List? secret,
  }) async {
    try {
      return await _exchange(
        request,
        onProgress: onProgress,
        onReport: onReport,
        onCopyProgress: onCopyProgress,
        onFailureDetail: onFailureDetail,
        readLimit: readLimit,
        lineLimit: lineLimit,
        secret: secret,
      );
    } finally {
      // Phase 2a / F: the frame's bytes are zeroed whatever happened.
      secret?.fillRange(0, secret.length, 0);
    }
  }

  Future<Map<String, dynamic>> _exchange(
    Map<String, dynamic> request, {
    void Function(double, String)? onProgress,
    void Function(SessionReport? report, String status)? onReport,
    void Function(CopyProgress)? onCopyProgress,
    void Function(FailureDetail)? onFailureDetail,
    Duration? readLimit,
    int lineLimit = helperLineLimit,
    Uint8List? secret,
  }) async {
    if (protocolVersion != 1 && protocolVersion != 2) {
      throw const HelperException('INVALID_REQUEST');
    }
    final installing = const [
      'install-full-disk',
      'install-free-space',
      'install-manual',
      'install-replace',
      'install-shrink',
    ].contains(request['operation']);
    var reportSeen = false;
    FailureDetail? detail;
    var currentStage = 0;
    CopyProgress? lastCopy;
    SessionReport? report;
    var reportStatus = 'unavailable';
    var reportNotified = false;
    void notifyReport(SessionReport? value, String status) {
      if (reportNotified || protocolVersion != 2 || !installing) return;
      reportNotified = true;
      try {
        onReport?.call(value, status);
      } catch (_) {}
    }

    HelperProcess process;
    try {
      process = await _start(
        executable,
        List.unmodifiable(
          protocolVersion == 1
              ? arguments
              : [...arguments.take(2), '--protocol=2'],
        ),
      );
    } catch (_) {
      throw const HelperException('PKEXEC_UNAVAILABLE');
    }
    Map<String, dynamic>? result;
    String? failure;
    var outputBytes = 0;
    var stderrBytes = 0;
    var messages = 0;
    final pending = <int>[];
    final output = StreamIterator(process.output);
    var outputEnded = false;
    var diagnosticsEnded = false;
    final elapsed = Stopwatch()..start();
    final diagnostics = process.diagnostics.listen(
      (chunk) {
        stderrBytes += chunk.length;
        if (stderrBytes > 65536) failure ??= 'OUTPUT_LIMIT';
        // Never retain or forward pkexec/backend stderr, including secrets.
      },
      onError: (_) {
        failure ??= 'TRANSPORT_ERROR';
      },
      onDone: () => diagnosticsEnded = true,
    );
    try {
      process.send('${jsonEncode(request)}\n');
      // Phase 2a / F: the passphrase frame (0x1e, passphrase, newline)
      // follows the request on the same stdin; the helper splits it off.
      if (secret != null) await process.sendBytes(secret);
      await process.closeInput();
      while (await (installing
          ? output.moveNext()
          : output.moveNext().timeout(
              (readLimit ?? readTimeout) - elapsed.elapsed,
            ))) {
        final chunk = output.current;
        outputBytes += chunk.length;
        if (outputBytes > helperOutputLimit) failure ??= 'OUTPUT_LIMIT';
        if (failure != null) continue;
        for (final byte in chunk) {
          if (byte != 10) {
            if (pending.length >= lineLimit) {
              failure = 'OUTPUT_LIMIT';
              break;
            }
            pending.add(byte);
            continue;
          }
          try {
            final message = decodeProtocolObject(
              utf8.decode(pending),
              limit: lineLimit,
            );
            pending.clear();
            messages++;
            if (messages > 16384 ||
                result != null ||
                message['protocolVersion'] is! int ||
                message['protocolVersion'] != protocolVersion) {
              throw const FormatException();
            }
            if (message['type'] == 'session-report' &&
                installing &&
                protocolVersion == 2) {
              if (reportSeen ||
                  !exactFields(message, {
                    'protocolVersion',
                    'type',
                    'status',
                    'report',
                  }) ||
                  !const [
                    'available',
                    'invalid',
                    'unavailable',
                  ].contains(message['status'])) {
                throw const FormatException();
              }
              reportSeen = true;
              report = SessionReport.parse(message['report']);
              reportStatus = message['status'] == 'available' && report != null
                  ? 'available'
                  : message['status'] == 'unavailable'
                  ? 'unavailable'
                  : 'invalid';
            } else if (message['type'] == 'failure-detail' &&
                installing &&
                protocolVersion == 2 &&
                onFailureDetail != null) {
              if (reportSeen || detail != null) throw const FormatException();
              detail = FailureDetail.parse(message);
            } else if (message['type'] == 'copy-progress' && installing) {
              if (reportSeen ||
                  detail != null ||
                  protocolVersion != 2 ||
                  onCopyProgress == null) {
                throw const FormatException('Unexpected copy progress');
              }
              final copy = CopyProgress.fromJson(message);
              if (currentStage != 5 ||
                  (lastCopy?.phase == 'efi' && copy.phase == 'main') ||
                  (lastCopy?.phase == copy.phase &&
                      copy.bytesProcessed < lastCopy!.bytesProcessed)) {
                throw const FormatException('Out-of-order copy progress');
              }
              lastCopy = copy;
              try {
                onCopyProgress(copy);
              } catch (_) {}
            } else if (message['type'] == 'progress' && installing) {
              if (reportSeen || detail != null) throw const FormatException();
              validateProgress(message, expectedVersion: protocolVersion);
              currentStage = message['stage'];
              onProgress?.call(
                (message['progress'] as num).toDouble(),
                message['messageKey'] as String,
              );
            } else if (message['type'] == 'result' &&
                message['operation'] == request['operation'] &&
                message['ok'] is bool) {
              if (message['ok'] == false) {
                final error = message['error'];
                if (!exactFields(message, {
                      'protocolVersion',
                      'type',
                      'operation',
                      'ok',
                      'error',
                    }) ||
                    error is! Map<String, dynamic> ||
                    !exactFields(error, {'code', 'message'}) ||
                    error['code'] is! String ||
                    !helperErrorCodes.contains(error['code']) ||
                    error['message'] is! String ||
                    error['message'].length > 512) {
                  throw const FormatException();
                }
              }
              result = message;
            } else {
              throw const FormatException();
            }
          } catch (_) {
            failure = 'PROTOCOL_ERROR';
            break;
          }
        }
      }
      outputEnded = true;
      final status = await process.exitCode.timeout(const Duration(seconds: 5));
      if (failure != null) throw HelperException(failure!);
      if (pending.isNotEmpty) throw const HelperException('PROTOCOL_ERROR');
      if (result == null) {
        if (status == 126) throw const HelperException('AUTH_CANCELLED');
        if (status == 127) throw const HelperException('AUTH_DENIED');
        throw HelperException(status == 0 ? 'PROTOCOL_ERROR' : 'HELPER_FAILED');
      }
      // A failure-detail belongs to a failed install only.
      if (detail != null && result['ok'] != false) {
        throw const HelperException('PROTOCOL_ERROR');
      }
      if (detail != null) {
        try {
          onFailureDetail!(detail);
        } catch (_) {}
      }
      notifyReport(
        result['ok'] == false || status == 0 ? report : null,
        result['ok'] == false || status == 0 ? reportStatus : 'unavailable',
      );
      if (result['ok'] == false) {
        throw HelperException(
          result['error']['code'],
          result['error']['message'],
        );
      }
      if (status != 0) throw const HelperException('HELPER_FAILED');
      return result;
    } on TimeoutException {
      if (!installing) process.terminate();
      throw const HelperException('TIMEOUT');
    } on HelperException {
      rethrow;
    } catch (_) {
      throw const HelperException('TRANSPORT_ERROR');
    } finally {
      notifyReport(null, 'unavailable');
      // EOF already releases the stream subscription. Only cancel streams
      // that are still live (including timeout/error exits).
      if (!outputEnded) await output.cancel();
      if (!diagnosticsEnded) await diagnostics.cancel();
    }
    // Install streams have no GUI-driven termination/cancellation: the helper
    // owns the two-hour backend watchdog and retains the lock through exit.
  }
}
