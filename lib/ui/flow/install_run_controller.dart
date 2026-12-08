import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../models/approved_full_disk_plan.dart';
import '../../services/command_runner.dart';
import '../../services/copy_progress.dart';
import '../../services/helper_client.dart';
import '../../services/helper_protocol.dart';
import '../../services/install_log_export_service.dart';
import '../../services/session_report.dart';
import '../../state/installer_state.dart';
import '../install/install_lines.dart';

enum InstallationTerminalState { running, succeeded, failed }

/// Runs one real (destructive) installation and holds its live state.
///
/// [start] is the former `_InstallingScreenState._startRealInstallation`,
/// moved verbatim: `mounted` became `!_disposed`, `setState` became
/// [notifyListeners], `widget.x` became a constructor field. Every
/// `MISSING_CONFIRMATION` guard, the protocol-version branches and the
/// per-method helper dispatch are unchanged. Views only read this state.
class InstallRunController extends ChangeNotifier {
  InstallRunController({
    required this.state,
    this.helperClient,
    this.exportSession,
  });

  static const int _maxStatusHistoryEntries = 1500;
  static const int _maxTechnicalLogEntries = 3000;

  final InstallerState state;
  final HelperClient? helperClient;
  final SessionExporter? exportSession;

  bool _disposed = false;
  bool _started = false;

  double _progress = 0.0;
  int _stage = 0;
  String _statusKey = '';
  String _statusText = '';
  InstallationTerminalState _terminal = InstallationTerminalState.running;
  bool get _isFinished => _terminal != InstallationTerminalState.running;
  bool _isExporting = false;
  DateTime? _startedAt;
  DateTime? _finishedAt;
  SessionReport? _sessionReport;
  FailureDetail? _failure;
  CopyProgress? _copyProgress;
  Timer? _copyExpiry;
  String _reportStatus = 'unavailable';
  bool _systemsChanged = false;
  bool _shrinkRunning = false;
  int _logRevision = 0;

  final List<String> _statusHistory = [];
  final List<String> _technicalLogs = [];
  final List<InstallEvent> _events = [];

  /// What the helper reported, for the screen's short activity list: stage
  /// changes and (the latest of a run of) copy measurements.
  List<InstallEvent> get events => UnmodifiableListView(_events);

  double get progress => _progress;

  /// Index of the last helper stage in [helperStageKeys] (0 before any).
  int get stage => _stage;

  /// Message key of [statusText]; empty before [start].
  String get statusKey => _statusKey;

  /// [statusKey] translated when it was set, as the session export records it.
  String get statusText => _statusText;
  InstallationTerminalState get terminal => _terminal;

  /// A shrink install is in its partitioning stage: a resize may be writing
  /// the shrunk partition's file system. The window may not close meanwhile.
  bool get shrinkRunning => _shrinkRunning;
  CopyProgress? get copy => _copyProgress;
  bool get systemsChanged => _systemsChanged;
  bool get exporting => _isExporting;
  SessionReport? get report => _sessionReport;
  String get reportStatus => _reportStatus;

  /// Redacted failure tail from the helper; null unless the install failed
  /// and the helper had something to say.
  FailureDetail? get failure => _failure;
  List<String> get statusHistory => UnmodifiableListView(_statusHistory);
  List<String> get technicalLogs => UnmodifiableListView(_technicalLogs);

  /// Grows by one with every [pushLog]; views follow the log tail with it.
  int get logRevision => _logRevision;

  /// Whether [dispose] ran; a disposed run never starts or reports again.
  bool get isDisposed => _disposed;

  /// Idempotent: the view and the state's teardown may both dispose a run.
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _copyExpiry?.cancel();
    super.dispose();
  }

  void pushLog(String logMsg) {
    if (_disposed) {
      return;
    }

    _technicalLogs.add(SecretRedactor.redactText(logMsg));
    final overflow = _technicalLogs.length - _maxTechnicalLogEntries;
    if (overflow > 0) {
      _technicalLogs.removeRange(0, overflow);
    }
    _logRevision++;
    notifyListeners();
  }

  void _pushStatus(String status) {
    if (_disposed) {
      return;
    }

    _statusHistory.add(status);
    final overflow = _statusHistory.length - _maxStatusHistoryEntries;
    if (overflow > 0) {
      _statusHistory.removeRange(0, overflow);
    }
    notifyListeners();
  }

  /// Shows [key] as the status and records it in the status history (used by
  /// the view's reboot action).
  void showStatus(String key) {
    if (_disposed) return;
    _statusKey = key;
    _statusText = state.t(key);
    _pushStatus(_statusText);
  }

  /// Runs the installation once; a second call is a no-op.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _startedAt = DateTime.now();

    if (_statusText.isEmpty) {
      _statusKey = 'install_progress_initial';
      _statusText = state.t('install_progress_initial');
      notifyListeners();
    }

    await Future.delayed(const Duration(seconds: 1));

    if (_disposed) return;
    state.beginInstallation();
    _pushStatus(_statusText);
    var success = false;
    try {
      final identity = state.confirmedDevice;
      if (identity == null ||
          identity.path != state.selectedDisk ||
          !const [
            'full',
            'free_space',
            'manual',
            'replace',
            'shrink',
          ].contains(state.partitionMethod) ||
          state.fileSystem != 'btrfs') {
        throw const HelperException('MISSING_CONFIRMATION');
      }
      final isShrink = state.partitionMethod == 'shrink';
      void progressChanged(double progress, String messageKey) {
        if (_disposed) return;
        final status = state.t(messageKey);
        _shrinkRunning = isShrink && messageKey == 'install_stage_partitioning';
        if (messageKey != 'install_stage_file_copy') {
          _copyProgress = null;
          _copyExpiry?.cancel();
        }
        _progress = progress;
        final stage = helperStageKeys.indexOf(messageKey);
        if (stage >= 0 && stage != _stage) {
          if (_stage > 0) _events.add(StageDone(_stage));
          _events.add(StageStarted(stage));
        }
        if (stage >= 0) _stage = stage;
        _statusKey = messageKey;
        _statusText = status;
        notifyListeners();
        _pushStatus(status);
      }

      final client = helperClient ?? HelperClient(protocolVersion: 2);
      final isFree = state.partitionMethod == 'free_space';
      final isManual = state.partitionMethod == 'manual';
      final isReplace = state.partitionMethod == 'replace';
      final manualPlan = state.confirmedManualPlan;
      final manualV2 = state.confirmedManualV2;
      final replacePlan = state.confirmedReplacePlan;
      final shrinkPlan = state.confirmedShrinkPlan;
      final plan = state.confirmedPlan;
      final freePlan = state.confirmedFreeSpacePlan;
      // Protocol 2 installs are bound to the detected systems the user
      // confirmed; without that confirmation nothing may start.
      final systemsFingerprint = state.confirmedSystemsFingerprint;
      if (client.protocolVersion == 2 && systemsFingerprint == null) {
        throw const HelperException('MISSING_CONFIRMATION');
      }
      if (isShrink) {
        if (client.protocolVersion != 2 ||
            shrinkPlan == null ||
            !identical(shrinkPlan, state.selectedShrinkPlan) ||
            !samePlanValue(shrinkPlan.snapshot.device.json, identity.json) ||
            state.fileSystem != 'btrfs') {
          throw const HelperException('MISSING_CONFIRMATION');
        }
      } else if (isReplace) {
        if (client.protocolVersion != 2 ||
            replacePlan == null ||
            !identical(replacePlan, state.selectedReplacePlan) ||
            !samePlanValue(replacePlan.snapshot.device.json, identity.json) ||
            state.fileSystem != 'btrfs') {
          throw const HelperException('MISSING_CONFIRMATION');
        }
      } else if (isManual && manualV2 != null) {
        if (client.protocolVersion != 2 ||
            !identical(manualV2, state.selectedManualV2) ||
            manualV2.validation == null ||
            !samePlanValue(manualV2.plan.snapshot.device.json, identity.json) ||
            state.fileSystem != 'btrfs') {
          throw const HelperException('MISSING_CONFIRMATION');
        }
      } else if (isManual) {
        if (client.protocolVersion != 2 ||
            manualPlan == null ||
            !identical(manualPlan, state.selectedManualPlan) ||
            !samePlanValue(manualPlan.snapshot.device.json, identity.json) ||
            state.fileSystem != 'btrfs') {
          throw const HelperException('MISSING_CONFIRMATION');
        }
      } else if (isFree) {
        if (client.protocolVersion != 2 ||
            freePlan == null ||
            !samePlanValue(freePlan.snapshot.device.json, identity.json) ||
            state.fileSystem != 'btrfs') {
          throw const HelperException('MISSING_CONFIRMATION');
        }
      } else if (client.protocolVersion == 2 &&
          (plan == null ||
              !plan.matchesState({
                'selectedDisk': state.selectedDisk,
                'partitionMethod': state.partitionMethod,
                'fileSystem': state.fileSystem,
              }) ||
              !samePlanValue(plan.device.json, identity.json))) {
        throw const HelperException('MISSING_CONFIRMATION');
      }
      void copyChanged(CopyProgress value) {
        if (_disposed || _isFinished) return;
        _copyExpiry?.cancel();
        _copyProgress = value;
        if (_events.isNotEmpty && _events.last is Copy) _events.removeLast();
        _events.add(Copy(value));
        notifyListeners();
        _copyExpiry = Timer(const Duration(seconds: 3), () {
          if (!_disposed) {
            _copyProgress = null;
            notifyListeners();
          }
        });
      }

      void reportChanged(SessionReport? report, String status) {
        _sessionReport = report;
        _reportStatus = status;
      }

      void failureChanged(FailureDetail detail) {
        if (_disposed) return;
        _failure = detail;
        notifyListeners();
      }

      if (isShrink) {
        await client.installShrink(
          shrinkPlan!,
          progressChanged,
          systemsFingerprint: systemsFingerprint!,
          uiLanguage: state.selectedLanguage,
          onCopyProgress: copyChanged,
          onReport: reportChanged,
          onFailureDetail: failureChanged,
        );
      } else if (isReplace) {
        await client.installReplace(
          replacePlan!,
          progressChanged,
          systemsFingerprint: systemsFingerprint!,
          uiLanguage: state.selectedLanguage,
          onCopyProgress: copyChanged,
          onReport: reportChanged,
          onFailureDetail: failureChanged,
        );
      } else if (isManual && manualV2 != null) {
        await client.installManualV2(
          manualV2.plan,
          progressChanged,
          systemsFingerprint: systemsFingerprint!,
          eraseSystems: manualV2.eraseSystems,
          erasedSystems: manualV2.erasedSystems,
          uiLanguage: state.selectedLanguage,
          onCopyProgress: copyChanged,
          onReport: reportChanged,
          onFailureDetail: failureChanged,
        );
      } else if (isManual) {
        await client.installManualPlan(
          manualPlan!,
          progressChanged,
          systemsFingerprint: systemsFingerprint!,
          uiLanguage: state.selectedLanguage,
          onCopyProgress: copyChanged,
          onReport: reportChanged,
          onFailureDetail: failureChanged,
        );
      } else if (isFree) {
        await client.installFreeSpace(
          freePlan!,
          progressChanged,
          systemsFingerprint: systemsFingerprint!,
          uiLanguage: state.selectedLanguage,
          onCopyProgress: copyChanged,
          onReport: reportChanged,
          onFailureDetail: failureChanged,
        );
      } else if (client.protocolVersion == 1) {
        await client.install(identity, progressChanged);
      } else {
        await client.installWithReport(
          identity,
          progressChanged,
          uiLanguage: state.selectedLanguage,
          confirmedPlan: plan,
          systemsFingerprint: systemsFingerprint,
          onCopyProgress: copyChanged,
          onReport: reportChanged,
          onFailureDetail: failureChanged,
        );
      }
      success = true;
    } on HelperException catch (error) {
      // The code first, on a line of its own: the translated text after it
      // can contain words the log redactor masks (with the rest of the line).
      pushLog('[HELPER] code=${error.code}');
      if (error.code == 'DEVICE_CHANGED') {
        // Admission refused the install because the disks differ from the
        // scan the user confirmed; offer a rescan instead of a dead end.
        _systemsChanged = true;
        pushLog('${state.t('systems_changed')} (${error.code})');
      } else {
        pushLog('${state.t('helper_error')} (${error.code})');
      }
    } catch (_) {
      pushLog(state.t('helper_error'));
    }
    if (_disposed) return;
    _shrinkRunning = false;
    _isExporting = true;
    _copyExpiry?.cancel();
    _copyProgress = null;
    _finishedAt = DateTime.now();
    _terminal = success
        ? InstallationTerminalState.succeeded
        : InstallationTerminalState.failed;
    if (success) _progress = 1.0;
    _statusKey = success
        ? 'install_ready_reboot_status'
        : 'install_failed_log_hint';
    _statusText = state.t(_statusKey);
    notifyListeners();

    pushLog(state.t('install_backend_report_$_reportStatus'));
    if (_sessionReport != null) {
      pushLog(
        state.t(
          _sessionReport!.logStatus == 'complete'
              ? 'install_backend_record_complete'
              : 'install_backend_record_incomplete',
        ),
      );
    }
    try {
      final exportResult = await _exportSession(_finishedAt!, success);
      if (exportResult.success) {
        pushLog('[LOG] Oturum kaydı yazıldı: ${exportResult.logPath}');
        pushLog('[LOG] Oturum özeti yazıldı: ${exportResult.summaryPath}');
        pushLog('[LOG] Oturum manifesti yazıldı: ${exportResult.manifestPath}');
      } else {
        pushLog('[LOG] Oturum dışa aktarımı başarısız: ${exportResult.error}');
      }
    } catch (_) {
      pushLog('[LOG] Oturum dışa aktarımı tamamlanamadı.');
    } finally {
      if (!_disposed) {
        _isExporting = false;
        notifyListeners();
      }
    }
  }

  Future<InstallLogExportResult> _exportSession(
    DateTime finishedAt,
    bool success,
  ) {
    return (exportSession ?? InstallLogExportService.instance.exportSession)(
      startedAt: _startedAt ?? finishedAt,
      finishedAt: finishedAt,
      success: success,
      finalStatus: _statusText,
      statusHistory: _statusHistory,
      technicalLogs: _technicalLogs,
      installContext: {
        if (_sessionReport != null) 'sessionReport': _sessionReport!.json,
        'reportStatus': _reportStatus,
        'selectedDisk': state.selectedDisk,
        'partitionMethod': state.partitionMethod,
        'fileSystem': state.fileSystem,
        'selectedFreeSpace': state.selectedFreeSpace,
        'selectedLanguage': state.selectedLanguage,
        'linuxDiskSizeGB': state.linuxDiskSizeGB,
        'hasExistingEfi': state.hasExistingEfi,
        'shrinkCandidatePartition': state.shrinkCandidatePartition,
        'shrinkCandidateFs': state.shrinkCandidateFs,
        'unsupportedStorageBlockers': state.unsupportedStorageBlockers,
        'unsupportedStorageDetails': state.unsupportedStorageDetails,
      },
    );
  }

  /// The "export logs" button of the error screen: writes the session record
  /// again, on request, with everything logged since. Null while a run is
  /// going or an export is already under way; a thrown export is a failed
  /// result, never an exception.
  Future<InstallLogExportResult?> exportLogs() async {
    if (_disposed || !_isFinished || _isExporting) return null;
    _isExporting = true;
    notifyListeners();
    try {
      final result = await _exportSession(
        _finishedAt ?? DateTime.now(),
        _terminal == InstallationTerminalState.succeeded,
      );
      pushLog(
        result.success
            ? '[LOG] Oturum kaydı yazıldı: ${result.logPath}'
            : '[LOG] Oturum dışa aktarımı başarısız: ${result.error}',
      );
      return result;
    } catch (_) {
      pushLog('[LOG] Oturum dışa aktarımı tamamlanamadı.');
      return const InstallLogExportResult(
        success: false,
        error: 'export failed',
      );
    } finally {
      if (!_disposed) {
        _isExporting = false;
        notifyListeners();
      }
    }
  }
}
