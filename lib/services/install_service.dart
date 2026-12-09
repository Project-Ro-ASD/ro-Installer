import '../models/approved_manual_plan.dart';
import '../models/approved_manual_v2_plan.dart';
import '../models/manual_v2_target.dart';
import '../models/manual_v2_luks.dart';
import 'install_stages/manual_v2_execution.dart';
import 'install_observation.dart';
import 'copy_progress.dart';
import '../models/approved_full_disk_plan.dart';
import '../models/detected_systems.dart';
import '../models/approved_free_space_plan.dart';
import 'session_command_runner.dart';
import 'dart:async';
import 'mount_session.dart';
import 'install_preflight.dart';
import 'install_outcome.dart';
import 'command_runner.dart';
import 'install_stages/install_stages.dart';
import 'install_artifact_collector.dart';
import 'install_localizer.dart';

/// Receives one `{op: reason, stage, lines}` request (see
/// [InstallService._reportFailureReason]).
typedef FailureReasonSink = Future<void> Function(Map<String, dynamic> request);

/// Kurulum Orkestratörü (Install Service)
///
/// Bu sınıf artık doğrudan kurulum mantığı içermez.
/// Bunun yerine, kurulum akışını 9 bağımsız aşamaya (stage) böler
/// ve her birini sırasıyla çalıştırır.
///
/// Aşamalar:
///   1. Disk Hazırlığı        [DiskPreparationStage]
///   2. Bölümleme             [PartitioningStage]
///   3. Biçimlendirme         [FormattingStage]
///   4. Bağlama               [MountingStage]
///   5. Dosya Kopyalama       [FileCopyStage]
///   6. Hedef Sonlandırma   [TargetFinalizationStage]
///   7. Bootloader Kurulumu   [BootloaderStage]
///   8. Kurulum Sonrası Doğrulama [PostInstallValidationStage]
///   9. Temizlik              [CleanupStage]
class InstallService {
  final CommandRunner _commandRunner;
  final Future<MountSession> Function(CommandRunner)? _sessionFactory;
  final void Function(StageContext)? _contextObserver;
  InstallOutcome? lastOutcome;
  final InstallObservation Function()? _observationFactory;
  final FailureReasonSink? _failureReasonSink;

  /// At most this many of a failed stage's error lines leave the engine.
  static const failureReasonLines = 10;

  /// Sends a failed stage's own `HATA:` lines and its result message to the
  /// session (op `reason`). With the helper's opt-in it relays them, redacted,
  /// in the failure detail: a verification that fails without a failing
  /// command (stage 8) names its check. Never changes the result.
  Future<void> _reportFailureReason(
    int stage,
    List<String> errors,
    String? message,
  ) async {
    final runner = _commandRunner;
    final sink =
        _failureReasonSink ??
        (runner is SessionCommandRunner
            ? (Map<String, dynamic> request) => runner.control(request)
            : null);
    if (sink == null) return;
    final lines = [
      ...errors,
      if (message != null &&
          message.isNotEmpty &&
          !errors.contains('HATA: $message'))
        message,
    ];
    if (lines.isEmpty) return;
    try {
      await sink({
        'op': 'reason',
        'stage': stage,
        'lines': [
          for (final line in lines.skip(
            lines.length > failureReasonLines
                ? lines.length - failureReasonLines
                : 0,
          ))
            line.length > 400 ? line.substring(0, 400) : line,
        ],
      }).timeout(const Duration(seconds: 5));
    } catch (_) {
      // Diagnostics never alter the result or the cleanup.
    }
  }

  late final InstallArtifactCollector _artifactCollector;
  final bool _manualV2Supported;
  final bool _manualV2LuksSupported;

  InstallService({
    CommandRunner? commandRunner,
    InstallObservation Function()? observationFactory,
    // Where a failed stage's own error lines go (default: the session).
    FailureReasonSink? failureReasonSink,
    Future<MountSession> Function(CommandRunner)? sessionFactory,
    // Test seam: observes the context handed to the stages.
    void Function(StageContext)? contextObserver,
    // Test seam: a manual v2 layout is refused before any write until its
    // mounting, fstab and validation exist (Tasks 5-7).
    bool manualV2Supported = manualV2MountingImplemented,
    // Test seam (Phase 2a / F): encrypted rows are refused before any write
    // unless the LUKS build gate is on.
    bool manualV2LuksSupported = manualV2LuksImplemented,
  }) : _contextObserver = contextObserver,
       _manualV2Supported = manualV2Supported,
       _manualV2LuksSupported = manualV2LuksSupported,
       _observationFactory = observationFactory,
       _failureReasonSink = failureReasonSink,
       _sessionFactory = sessionFactory,
       _commandRunner = commandRunner ?? CommandRunner.instance {
    _artifactCollector = InstallArtifactCollector(
      commandRunner: _commandRunner,
    );
  }

  /// Varsayılan singleton erişimi (geriye uyumluluk için)
  static final InstallService instance = InstallService();

  // ── Aşama Nesneleri ──
  final _diskPreparation = const DiskPreparationStage();
  final _partitioning = const PartitioningStage();
  final _formatting = const FormattingStage();
  final _mounting = const MountingStage();
  final _fileCopy = const FileCopyStage();
  final _targetFinalization = const TargetFinalizationStage();
  final _bootloader = const BootloaderStage();
  final _postInstallValidation = const PostInstallValidationStage();
  final _cleanup = const CleanupStage();

  /// Komut çalıştırma ve çıktıları canlı okuma.
  /// STDERR çıktısı biriktirilir ve hata durumunda tam olarak raporlanır.
  Future<bool> runCmd(
    String cmd,
    List<String> args,
    void Function(String) onLog, {
    bool isMock = false,
    List<int> allowedExitCodes = const [0],
  }) async {
    final stopwatch = Stopwatch()..start();
    final result = await _commandRunner.run(
      cmd,
      args,
      isMock: isMock,
      onLog: (event) => onLog(event.displayMessage),
    );
    stopwatch.stop();
    onLog(
      '[SÜRE] ${result.displayCommandLine} -> exit=${result.exitCode} '
      'duration=${_formatDuration(stopwatch.elapsed)}',
    );

    if (!result.started) {
      onLog("═══════════════════════════════════════════");
      onLog("[İSTİSNA] Komut çalıştırılamadı: $cmd");
      onLog("[İSTİSNA] Sebep: ${SecretRedactor.redactText(result.stderr)}");
      onLog(
        "[İSTİSNA] Komut sisteminizde kurulu olmayabilir (PATH kontrol edin).",
      );
      onLog("═══════════════════════════════════════════");
      return false;
    }

    if (!allowedExitCodes.contains(result.exitCode)) {
      final rawErrorDetail = result.stderr.isNotEmpty
          ? result.stderr
          : (result.stdout.isNotEmpty ? result.stdout : 'Ek bilgi yok');
      final errorDetail = SecretRedactor.redactText(rawErrorDetail);
      onLog("═══════════════════════════════════════════");
      onLog("[HATA] Komut başarısız oldu!");
      onLog("[HATA] Komut: ${result.displayCommandLine}");
      onLog("[HATA] Çıkış Kodu: ${result.exitCode}");
      onLog("[HATA] Detay: $errorDetail");
      onLog("═══════════════════════════════════════════");
      return false;
    }

    return true;
  }

  String _formatDuration(Duration duration) {
    final totalSeconds = duration.inSeconds;
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    final millis = duration.inMilliseconds % 1000;
    if (minutes > 0) {
      return '${minutes}m ${seconds.toString().padLeft(2, '0')}s';
    }
    if (seconds > 0) {
      return '$seconds.${millis ~/ 100}s';
    }
    return '${duration.inMilliseconds}ms';
  }

  Duration? _stageElapsed(Map<String, dynamic> state, int index) {
    final startedAt = state['_stage_${index}_startedAt'];
    if (startedAt is! Stopwatch) {
      return null;
    }
    startedAt.stop();
    return startedAt.elapsed;
  }

  // Ana kurulum motoru (Orkestratör)
  Future<bool> runInstall(
    Map<String, dynamic> state,
    void Function(double progress, String status) onProgress,
    void Function(String message) onTechnicalLog, {
    bool isMock = false,
    InstallTranslator? translate,
    Future<void> Function()? beforeFirstMutation,
    void Function(int stage)? onStage,
    void Function(CopyProgress)? onCopyProgress,
  }) async {
    lastOutcome = null;
    InstallObservation observation;
    try {
      observation =
          _observationFactory?.call() ??
          InstallObservation(
            sink: _commandRunner is SessionCommandRunner
                ? (request) async {
                    await _commandRunner.control(request);
                  }
                : null,
          );
    } catch (_) {
      observation = InstallObservation();
    }
    // The running stage's own error lines (`HATA: …`), for the failure reason.
    final stageErrors = <String>[];
    void log(String msg) {
      if (msg.startsWith('HATA:')) stageErrors.add(msg);
      try {
        onTechnicalLog(msg);
      } catch (_) {
        /* diagnostics cannot bypass cleanup */
      }
    }

    // Discard obsolete identity/secret input before it can enter stage logs.
    for (final key in [
      'username',
      'fullName',
      'password',
      'passwordHash',
      'isAdministrator',
      'selectedRegion',
      'selectedTimezone',
      'selectedKeyboard',
      'selectedLocale',
    ]) {
      state.remove(key);
    }

    // Fail closed before disk preparation; never reinterpret another mode as full.
    if ((state['partitionMethod'] ?? 'full') != 'full' &&
        !(state['partitionMethod'] == 'free_space' &&
            state.containsKey('_approvedFreeSpacePlan')) &&
        !((state['partitionMethod'] == 'manual' ||
                state['partitionMethod'] == 'replace' ||
                state['partitionMethod'] == 'shrink') &&
            state.containsKey('_approvedManualPlan')) &&
        !(state['partitionMethod'] == 'manual' &&
            state.containsKey('_approvedManualV2Plan'))) {
      log('Desteklenmeyen kurulum modu; disk işlemleri başlatılmadı.');
      lastOutcome = InstallOutcome(
        primaryFailure: 'UNSUPPORTED_MODE',
        cleanup: const CleanupReport(true),
      );
      await observation.finish(
        success: false,
        primary: 'UNSUPPORTED_MODE',
        cleanup: true,
        remaining: 0,
      );
      return false;
    }
    ApprovedFullDiskPlan? approvedPlan;
    ApprovedFreeSpacePlan? approvedFreeSpacePlan;
    ApprovedManualPlan? approvedManualPlan;
    ApprovedManualV2Plan? approvedManualV2Plan;
    var retainedSystems = const <DetectedSystem>[];
    var bootMenuHidden = false;
    try {
      // Either both keys (helper path) or neither (helper-less auto profile,
      // which defaults to a visible menu with nothing retained).
      final hasRetained = state.containsKey('_retainedSystems');
      final hasMenu = state.containsKey('_bootMenuHidden');
      if (hasRetained != hasMenu) {
        throw const FormatException('Incomplete boot menu state');
      }
      if (hasRetained) {
        final retained = state['_retainedSystems'];
        final hidden = state['_bootMenuHidden'];
        if (retained is! List<DetectedSystem> ||
            hidden is! bool ||
            retained.length > DetectedSystems.maxEntries ||
            (hidden && retained.isNotEmpty)) {
          throw const FormatException('Invalid boot menu state');
        }
        retainedSystems = List.unmodifiable(retained);
        bootMenuHidden = hidden;
      }
      // A replace or shrink plan is a manual layout plus the replaced or
      // shrunk entry; its approval only matches its own method.
      if (state['partitionMethod'] == 'manual' &&
          state.containsKey('_approvedManualV2Plan')) {
        approvedManualV2Plan = ApprovedManualV2Plan.fromJson(
          state['_approvedManualV2Plan'],
        );
        if (!approvedManualV2Plan.matchesState(state) ||
            state.containsKey('_approvedManualPlan') ||
            state.containsKey('_approvedFullDiskPlan') ||
            state.containsKey('_approvedFreeSpacePlan')) {
          throw const FormatException('Stale manual v2 plan');
        }
      } else if (state.containsKey('_approvedManualV2Plan')) {
        throw const FormatException('Wrong mode');
      } else if (state['partitionMethod'] == 'manual') {
        // The v1 manual plan is gone; manual needs a v2 approval.
        throw const FormatException('Manual plan v1 is no longer supported');
      } else if (state['partitionMethod'] == 'replace' ||
          state['partitionMethod'] == 'shrink') {
        approvedManualPlan = ApprovedManualPlan.fromJson(
          state['_approvedManualPlan'],
        );
        if (!approvedManualPlan.matchesState(state) ||
            state.containsKey('_approvedFullDiskPlan') ||
            state.containsKey('_approvedFreeSpacePlan')) {
          throw const FormatException('Stale manual plan');
        }
      } else if (state.containsKey('_approvedManualPlan')) {
        throw const FormatException('Wrong mode');
      }
      if (state['partitionMethod'] == 'free_space') {
        approvedFreeSpacePlan = ApprovedFreeSpacePlan.fromJson(
          state['_approvedFreeSpacePlan'],
        );
        if (!approvedFreeSpacePlan.matchesState(state) ||
            state.containsKey('_approvedFullDiskPlan')) {
          throw const FormatException('Stale free-space plan');
        }
      } else if (state.containsKey('_approvedFreeSpacePlan')) {
        throw const FormatException('Wrong mode');
      }
      if (state.containsKey('_approvedFullDiskPlan')) {
        approvedPlan = ApprovedFullDiskPlan.fromJson(
          state['_approvedFullDiskPlan'],
        );
        if (!approvedPlan.matchesState(state)) {
          throw const FormatException('Stale plan');
        }
      }
    } catch (_) {
      lastOutcome = InstallOutcome(
        primaryFailure: 'PREFLIGHT_FAILED',
        cleanup: const CleanupReport(true),
      );
      await observation.finish(
        success: false,
        primary: 'PREFLIGHT_FAILED',
        cleanup: true,
        remaining: 0,
      );
      return false;
    }
    // A v2 manual layout cannot be mounted or finished yet (Tasks 5-7): it is
    // refused here, before disk preparation and long before any write.
    // A layout the install cannot finish (manualV2TargetProblem: a kept /,
    // /boot or /var) is refused the same way, before any write.
    if (approvedManualV2Plan != null &&
        (!_manualV2Supported ||
            manualV2TargetProblem(approvedManualV2Plan.plan) != null ||
            // Phase 2a / F: LUKS stays behind its own build gate.
            !_manualV2LuksSupported &&
                approvedManualV2Plan.plan.partitions.any((p) => p.encrypt))) {
      log(
        'Elle bölümleme v2 kurulumu henüz desteklenmiyor (bağlama, fstab ve '
        'doğrulama hazır değil); disk işlemleri başlatılmadı.',
      );
      lastOutcome = InstallOutcome(
        primaryFailure: 'UNSUPPORTED_MODE',
        cleanup: const CleanupReport(true),
      );
      await observation.finish(
        success: false,
        primary: 'UNSUPPORTED_MODE',
        cleanup: true,
        remaining: 0,
      );
      return false;
    }
    try {
      if (!isMock) {
        final arch = await _commandRunner.run('uname', ['-m']);
        final uefi = await _commandRunner.run('test', [
          '-d',
          '/sys/firmware/efi',
        ]);
        if (!arch.started ||
            arch.exitCode != 0 ||
            arch.stdout.trim() != 'x86_64' ||
            !uefi.started ||
            uefi.exitCode != 0) {
          log(
            'Storage MVP x86_64 UEFI gerektirir; disk işlemleri başlatılmadı.',
          );
          lastOutcome = InstallOutcome(
            primaryFailure: 'UNSUPPORTED_PLATFORM',
            cleanup: const CleanupReport(true),
          );
          await observation.finish(
            success: false,
            primary: 'UNSUPPORTED_PLATFORM',
            cleanup: true,
            remaining: 0,
          );
          return false;
        }
      }
    } catch (_) {
      lastOutcome = InstallOutcome(
        primaryFailure: 'PLATFORM_CHECK_FAILED',
        cleanup: const CleanupReport(true),
      );
      log('Temel ortam kontrolleri tamamlanamadı; disk değiştirilmedi.');
      await observation.finish(
        success: false,
        primary: 'PLATFORM_CHECK_FAILED',
        cleanup: true,
        remaining: 0,
      );
      return false;
    }
    final localizer = InstallLocalizer(translate: translate);

    String t(
      String key,
      String fallback, [
      Map<String, String> placeholders = const {},
    ]) {
      return localizer.t(key, fallback, placeholders);
    }

    void stageBanner(int index, String key, String fallback) {
      stageErrors.clear();
      onStage?.call(index);
      state['_stage_${index}_startedAt'] = Stopwatch()..start();
      final stageName = t(key, fallback);
      log('');
      log(
        t('install_log_stage_banner', '▶▶▶ AŞAMA {index}/9: {stage} ◀◀◀', {
          'index': index.toString(),
          'stage': stageName,
        }),
      );
    }

    void stageFailed(int index, StageResult result) {
      final elapsed = _stageElapsed(state, index);
      log(
        t(
          'install_log_stage_failed',
          '[FATAL] Aşama {index} başarısız: {message}',
          {'index': index.toString(), 'message': result.message},
        ),
      );
      if (elapsed != null) {
        log('[SÜRE] AŞAMA $index başarısız oldu: ${_formatDuration(elapsed)}');
      }
    }

    void stageDone(int index, StageResult result) {
      final elapsed = _stageElapsed(state, index);
      log(
        t('install_log_stage_done', '✓ Aşama {index} tamamlandı: {message}', {
          'index': index.toString(),
          'message': result.message,
        }),
      );
      if (elapsed != null) {
        log('[SÜRE] AŞAMA $index tamamlandı: ${_formatDuration(elapsed)}');
      }
    }

    MountSession? mountSession;
    var stagesSucceeded = false;
    var cleanupStageEntered = false;
    String? primaryFailure;
    StageContext? stageContext;
    var stage8Passed = false;
    Future<void> diagnostics() async {
      try {
        await observation.span(
          'diagnostics',
          () => _artifactCollector.collectDiagnostics(
            log,
            isMock: isMock,
            localizer: localizer,
            safeOnly: !isMock,
          ),
        );
      } catch (_) {
        log('Tanılama tamamlanamadı; oturum temizliği yine uygulanacak.');
      }
    }

    try {
      mountSession = _sessionFactory != null
          ? await _sessionFactory(_commandRunner)
          : isMock
          ? SimulatedMountSession(_commandRunner)
          : await MountSession.open(_commandRunner);
      await mountSession.initialize();
      final disk = state['selectedDisk'] as String;
      await mountSession.validateTarget(disk);
      if ((state['partitionMethod'] ?? 'full') == 'full') {
        mountSession.useFullDiskLayout();
      }
      // ── Ortak bağlam (context) nesnesi oluştur ──
      final ctx = StageContext(
        retainedSystems: retainedSystems,
        bootMenuHidden: bootMenuHidden,
        state: state,
        log: log,
        onProgress: onProgress,
        commandRunner: _commandRunner,
        runCmd:
            (
              cmd,
              args,
              onLog, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) {
              final String? operation = args.contains(bootloaderDracutScript)
                  ? 'bootloader.dracut'
                  : args.contains(bootloaderKernelInstallScript)
                  ? 'bootloader.kernel-install'
                  : args.contains('grub2-mkconfig')
                  ? 'bootloader.grub-config'
                  : null;
              Future<bool> action() => runCmd(
                cmd,
                args,
                onLog,
                isMock: isMock,
                allowedExitCodes: allowedExitCodes,
              );
              return operation == null
                  ? action()
                  : observation.span(operation, action, success: (ok) => ok);
            },
        localizer: localizer,
        isMock: isMock,
        mountSession: mountSession,
        observation: observation,
        onCopyProgress: onCopyProgress,
        approvedPlan: approvedPlan,
        approvedFreeSpacePlan: approvedFreeSpacePlan,
        approvedManualPlan: approvedManualPlan,
        approvedManualV2Plan: approvedManualV2Plan,
        manualV2Supported: _manualV2Supported,
        manualV2LuksSupported: _manualV2LuksSupported,
        beforeFirstMutation: () async {
          if (!matchesApprovedPlan(state, expected: approvedPlan) ||
              (approvedFreeSpacePlan != null &&
                  !approvedFreeSpacePlan.matchesState(state)) ||
              (approvedManualPlan != null &&
                  !approvedManualPlan.matchesState(state)) ||
              (approvedManualV2Plan != null &&
                  !approvedManualV2Plan.matchesState(state))) {
            throw const FormatException('Stale plan');
          }
          await mountSession!.validateTarget(disk, commit: true);
          await beforeFirstMutation?.call();
        },
      );
      stageContext = ctx;
      _contextObserver?.call(ctx);

      final preflightReason = await observation.span(
        'preflight',
        () => const InstallPreflight().inspect(ctx),
        success: (reason) => reason == null,
      );
      if (preflightReason != null) {
        primaryFailure = 'PREFLIGHT_FAILED';
        log(
          'Kurulum öncesi güvenlik kontrolleri başarısız; disk değiştirilmedi.',
        );
        // Before stage 1: the reason rides on stage 1's record (the session
        // only knows stages 1..9); it never changes the result.
        await _reportFailureReason(1, ['preflight: $preflightReason'], null);
        return false;
      }

      if (approvedManualPlan != null &&
          !approvedManualPlan.plan.esp.formatOnInstall &&
          !await mountSession.inspectEspReuse(approvedManualPlan)) {
        primaryFailure = 'PREFLIGHT_FAILED';
        log(
          'Mevcut EFI kapasitesi veya sahipliği doğrulanamadı; disk değiştirilmedi.',
        );
        return false;
      }

      if (approvedManualPlan != null &&
          approvedManualPlan.plan.esp.formatOnInstall &&
          !await ctx.formattedManualEspFitsSource()) {
        primaryFailure = 'PREFLIGHT_FAILED';
        log('Seçilen EFI alanı kaynak boot dosyaları için yeterli değil.');
        return false;
      }

      // The same nine stages and admission handshake, in the same order.
      Future<bool> executeStage(
        int index,
        String key,
        String fallback,
        Future<StageResult> Function() execute,
      ) async {
        stageBanner(index, key, fallback);
        await observation.beginStage(index);
        StageResult result;
        try {
          result = await execute();
        } catch (_) {
          primaryFailure = 'INSTALL_EXCEPTION';
          // Only the stage's own lines; never the exception's text.
          await _reportFailureReason(index, [...stageErrors], null);
          await observation.endStage(index, false, error: primaryFailure);
          rethrow;
        }
        if (!result.success) {
          await _reportFailureReason(index, [...stageErrors], result.message);
        }
        final failure = result.code ?? 'STAGE_${index}_FAILED';
        await observation.endStage(
          index,
          result.success,
          error: result.success ? null : failure,
        );
        if (!result.success) {
          primaryFailure = failure;
          stageFailed(index, result);
          await diagnostics();
          return false;
        }
        stageDone(index, result);
        if (index == 8) stage8Passed = true;
        return true;
      }

      if (!await executeStage(
        1,
        'install_stage_disk_preparation',
        'Disk Hazırlığı',
        () => _diskPreparation.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        2,
        'install_stage_partitioning',
        'Bölümleme',
        () => _partitioning.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        3,
        'install_stage_formatting',
        'Biçimlendirme',
        () => _formatting.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        4,
        'install_stage_mounting',
        'Bağlama',
        () => _mounting.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        5,
        'install_stage_file_copy',
        'Dosya Kopyalama',
        () => _fileCopy.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        6,
        'install_stage_target_finalization',
        'Hedef Sonlandırma',
        () => _targetFinalization.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        7,
        'install_stage_bootloader',
        'Bootloader Kurulumu',
        () => _bootloader.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(
        8,
        'install_stage_post_validation',
        'Kurulum Sonrası Doğrulama',
        () => _postInstallValidation.execute(ctx),
      )) {
        return false;
      }
      if (!await executeStage(9, 'install_stage_cleanup', 'Temizlik', () {
        cleanupStageEntered = true;
        return observation.span(
          'cleanup',
          () => _cleanup.execute(ctx),
          success: (result) => result.success,
        );
      })) {
        return false;
      }

      stagesSucceeded = true;
    } catch (_) {
      primaryFailure ??= 'INSTALL_EXCEPTION';
      log('Kurulum oturumunda beklenmeyen hata; güvenli temizlik denenecek.');
      await diagnostics();
    } finally {
      CleanupReport cleanup;
      try {
        cleanup = await observation.span(
          cleanupStageEntered ? 'cleanup.verify' : 'cleanup',
          () async =>
              await mountSession?.cleanup() ?? const CleanupReport(true),
          success: (report) => report.success,
        );
      } catch (_) {
        cleanup = const CleanupReport(false, reason: 'Cleanup exception');
      }
      // Phase 2a / F: a LUKS mapper still open (a failed install) is closed
      // once its file system is unmounted; never while something is mounted.
      final luks = stageContext;
      if (cleanup.success && luks != null && luks.openLuksMappers.isNotEmpty) {
        try {
          if (!await closeOpenLuksMappers(luks)) {
            cleanup = const CleanupReport(
              false,
              reason: 'LUKS mapper still open',
            );
          }
        } catch (_) {
          cleanup = const CleanupReport(
            false,
            reason: 'LUKS mapper still open',
          );
        }
      }
      lastOutcome = InstallOutcome(
        primaryFailure:
            primaryFailure ?? (stagesSucceeded ? null : 'SESSION_REJECTED'),
        cleanup: cleanup,
        selinuxRelabel: stageContext?.selinuxRelabel,
        leftoverCleanup: stageContext?.leftoverCleanup,
      );
      await observation.finish(
        success: stagesSucceeded && lastOutcome!.success,
        primary: lastOutcome!.primaryFailure,
        cleanup: cleanup.success,
        boot: stage8Passed
            ? BootReport(
                // The menu stage 7 wrote (a Btrfs root without a separate
                // /boot is always visible, phase 2a / C).
                hidden: stageContext?.bootMenuHiddenApplied ?? bootMenuHidden,
                otherSystems: retainedSystems.length,
                selinuxRelabel: stageContext?.selinuxRelabel,
                leftoverCleanup: stageContext?.leftoverCleanup,
              )
            : null,
        remaining: cleanup.success
            ? 0
            : cleanup.remaining.isEmpty
            ? null
            : cleanup.remaining.length,
      );
      if (!cleanup.success) {
        log('Kurulum oturumu temizliği doğrulanamadı; sonuç başarısız.');
      }
    }
    final ok = stagesSucceeded && lastOutcome!.success;
    if (ok) {
      onProgress(
        1.0,
        t(
          'install_progress_complete',
          'Kurulum doğrulanmış biçimde tamamlandı.',
        ),
      );
    }
    return ok;
  }
}
