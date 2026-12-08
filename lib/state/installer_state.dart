import 'package:flutter/material.dart';
import '../services/disk_service.dart';
import '../services/helper_protocol.dart';
import '../models/approved_full_disk_plan.dart';
import '../models/detected_systems.dart';
import '../models/free_space_installation_plan.dart';
import '../models/manual_installation_plan.dart';
import '../models/manual_v2_selection.dart';
import '../models/replace_installation_plan.dart';
import '../models/shrink_installation_plan.dart';
import '../l10n/installer_translation_catalog.dart';

class InstallerState extends ChangeNotifier {
  int _currentStep = 0;
  int get currentStep => _currentStep;

  InstallerState({required this.translations, String? initialLanguage})
    : selectedLanguage = initialLanguage ?? 'en';

  final InstallerTranslationCatalog translations;

  // Disk discovery may still complete after the state has been disposed.
  bool _isDisposed = false;

  final List<VoidCallback> _disposeCallbacks = [];

  /// Runs [callback] once when this state is disposed (for objects that live
  /// exactly as long as the state, like its install run).
  void addDisposeCallback(VoidCallback callback) {
    if (_isDisposed) {
      callback();
      return;
    }
    _disposeCallbacks.add(callback);
  }

  @override
  void dispose() {
    _isDisposed = true;
    final callbacks = List.of(_disposeCallbacks);
    _disposeCallbacks.clear();
    for (final callback in callbacks) {
      callback();
    }
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (_isDisposed) {
      return;
    }
    super.notifyListeners();
  }

  // Initial Setup owns first-user configuration.
  List<String> get steps => const ["Welcome", "Disk", "Install"];

  // ---- Geliştirici & Test Modu ----
  bool isDeveloperMode =
      false; // Geliştirici arayüz elemanlarını (varsa) gizler
  bool isMockEnabled =
      false; // GERÇEK KURULUM MODU: FFI/Sistem komutları DİREKT olarak çalıştırılır!

  // ---- 1. Welcome ----
  // The live session's language (see detectSessionLanguage), else English.
  String selectedLanguage;

  // ---- 7. Disk ----
  String selectedDisk = '';
  DeviceIdentity? _confirmedDevice;
  DeviceIdentity? get confirmedDevice => _confirmedDevice;
  set confirmedDevice(DeviceIdentity? value) {
    _diskSelectionRevision++;
    _confirmedDevice = value;
    _confirmedSystemsFingerprint = null;
    _confirmedPlan = null;
    _freeSpaceProposal = null;
    _confirmedFreeSpacePlan = null;
    _manualProposal = null;
    _confirmedManualPlan = null;
    _manualV2Proposal = null;
    _confirmedManualV2 = null;
    _replaceProposal = null;
    _confirmedReplacePlan = null;
    _shrinkProposal = null;
    _confirmedShrinkPlan = null;
  }

  /// Fingerprint of the detected systems the user saw and confirmed. The disk
  /// screen sets it on confirmation; without it the install screen fails
  /// closed with MISSING_CONFIRMATION.
  String? _confirmedSystemsFingerprint;
  String? get confirmedSystemsFingerprint => _confirmedSystemsFingerprint;
  set confirmedSystemsFingerprint(String? value) {
    if (value != null && !DetectedSystems.validFingerprint(value)) {
      throw ArgumentError.value(value, 'value', 'Invalid systems fingerprint');
    }
    _confirmedSystemsFingerprint = value;
  }

  ApprovedFullDiskPlan? _confirmedPlan;
  ApprovedFullDiskPlan? get confirmedPlan => _confirmedPlan;
  FreeSpaceInstallationPlan? _freeSpaceProposal;
  FreeSpaceInstallationPlan? _confirmedFreeSpacePlan;
  FreeSpaceInstallationPlan? get selectedFreeSpacePlan => _freeSpaceProposal;
  FreeSpaceInstallationPlan? get confirmedFreeSpacePlan =>
      _confirmedFreeSpacePlan;
  bool selectFreeSpacePlan(FreeSpaceInstallationPlan plan) {
    if (installationActive ||
        partitionMethod != 'free_space' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    clearConfirmation();
    _freeSpaceProposal = plan;
    selectedFreeSpace = plan.selectedExtent.json;
    notifyListeners();
    return true;
  }

  bool confirmFreeSpacePlan(FreeSpaceInstallationPlan plan, int revision) {
    if (installationActive ||
        revision != _diskSelectionRevision ||
        _freeSpaceProposal != plan ||
        partitionMethod != 'free_space' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    _confirmedDevice = plan.snapshot.device;
    _confirmedFreeSpacePlan = plan;
    return true;
  }

  ManualInstallationPlan? _manualProposal, _confirmedManualPlan;
  ManualInstallationPlan? get selectedManualPlan => _manualProposal;
  ManualInstallationPlan? get confirmedManualPlan => _confirmedManualPlan;
  bool selectManualPlan(ManualInstallationPlan plan) {
    if (installationActive ||
        partitionMethod != 'manual' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    clearConfirmation();
    _manualProposal = plan;
    notifyListeners();
    return true;
  }

  bool confirmManualPlan(ManualInstallationPlan plan, int revision) {
    if (installationActive ||
        revision != _diskSelectionRevision ||
        !identical(plan, _manualProposal) ||
        partitionMethod != 'manual' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    _confirmedDevice = plan.snapshot.device;
    _confirmedManualPlan = plan;
    return true;
  }

  /// Manual partitioning v2 (the manual method's plan since the new screen).
  ManualV2Selection? _manualV2Proposal, _confirmedManualV2;
  ManualV2Selection? get selectedManualV2 => _manualV2Proposal;
  ManualV2Selection? get confirmedManualV2 => _confirmedManualV2;
  bool selectManualV2(ManualV2Selection selection) {
    if (installationActive ||
        partitionMethod != 'manual' ||
        selectedDisk != selection.plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    clearConfirmation();
    _manualV2Proposal = selection;
    notifyListeners();
    return true;
  }

  bool confirmManualV2(ManualV2Selection selection, int revision) {
    if (installationActive ||
        revision != _diskSelectionRevision ||
        !identical(selection, _manualV2Proposal) ||
        selection.validation == null ||
        partitionMethod != 'manual' ||
        selectedDisk != selection.plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    _confirmedDevice = selection.plan.snapshot.device;
    _confirmedManualV2 = selection;
    return true;
  }

  ReplaceInstallationPlan? _replaceProposal, _confirmedReplacePlan;
  ReplaceInstallationPlan? get selectedReplacePlan => _replaceProposal;
  ReplaceInstallationPlan? get confirmedReplacePlan => _confirmedReplacePlan;
  bool selectReplacePlan(ReplaceInstallationPlan plan) {
    if (installationActive ||
        partitionMethod != 'replace' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    clearConfirmation();
    _replaceProposal = plan;
    notifyListeners();
    return true;
  }

  bool confirmReplacePlan(ReplaceInstallationPlan plan, int revision) {
    if (installationActive ||
        revision != _diskSelectionRevision ||
        !identical(plan, _replaceProposal) ||
        partitionMethod != 'replace' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    _confirmedDevice = plan.snapshot.device;
    _confirmedReplacePlan = plan;
    return true;
  }

  ShrinkInstallationPlan? _shrinkProposal, _confirmedShrinkPlan;
  ShrinkInstallationPlan? get selectedShrinkPlan => _shrinkProposal;
  ShrinkInstallationPlan? get confirmedShrinkPlan => _confirmedShrinkPlan;
  bool selectShrinkPlan(ShrinkInstallationPlan plan) {
    if (installationActive ||
        partitionMethod != 'shrink' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    clearConfirmation();
    _shrinkProposal = plan;
    notifyListeners();
    return true;
  }

  bool confirmShrinkPlan(ShrinkInstallationPlan plan, int revision) {
    if (installationActive ||
        revision != _diskSelectionRevision ||
        !identical(plan, _shrinkProposal) ||
        partitionMethod != 'shrink' ||
        selectedDisk != plan.snapshot.device.path ||
        fileSystem != 'btrfs') {
      return false;
    }
    _confirmedDevice = plan.snapshot.device;
    _confirmedShrinkPlan = plan;
    return true;
  }

  int _diskSelectionRevision = 0;
  int get diskSelectionRevision => _diskSelectionRevision;
  void clearConfirmation() {
    _diskSelectionRevision++;
    _confirmedDevice = null;
    _confirmedSystemsFingerprint = null;
    _confirmedPlan = null;
    _freeSpaceProposal = null;
    _confirmedFreeSpacePlan = null;
    _manualProposal = null;
    _confirmedManualPlan = null;
    _manualV2Proposal = null;
    _confirmedManualV2 = null;
    _replaceProposal = null;
    _confirmedReplacePlan = null;
    _shrinkProposal = null;
    _confirmedShrinkPlan = null;
  }

  bool confirmPlan(ApprovedFullDiskPlan plan, int revision) {
    if (installationActive ||
        revision != _diskSelectionRevision ||
        !plan.matchesState({
          'selectedDisk': selectedDisk,
          'partitionMethod': partitionMethod,
          'fileSystem': fileSystem,
        })) {
      return false;
    }
    _confirmedDevice = plan.device;
    _confirmedPlan = plan;
    return true;
  }

  bool installationActive = false;
  void beginInstallation() {
    installationActive = true;
    notifyListeners();
  }

  /// Leaves a failed install attempt and returns to the disk step so the user
  /// can rescan and confirm again. Only meant for an admission-time refusal
  /// (DEVICE_CHANGED), where the helper has not modified anything yet.
  void returnToDiskSelection() {
    installationActive = false;
    clearConfirmation();
    _currentStep = 1;
    notifyListeners();
  }

  void clearDiskSelection() {
    if (installationActive) return;
    clearConfirmation();
    selectedDisk = '';
    selectedDiskDetails = null;
    notifyListeners();
  }

  Map<String, dynamic>? selectedDiskDetails;
  double totalDiskSizeGB = 120.0;
  String fileSystem = 'btrfs'; // Deneysel için btrfs
  String partitionMethod = 'full';
  double linuxDiskSizeGB = 60.0;
  Map<String, dynamic> selectedFreeSpace = {};

  // Manuel Bölümlendirme Planı / Haritası
  List<Map<String, dynamic>> manualPartitions = [];

  // ---- Disk algılama ----
  bool hasExistingOS = false;
  String detectedOS = '';
  bool hasExistingEfi = false;
  String existingEfiPartition = '';
  int diskFreeSpaceBytes = 0;
  int largestFreeContiguousBytes = 0;
  String diskBootMode = 'unknown';
  String diskPartitionTable = 'unknown';
  String shrinkCandidatePartition = '';
  String shrinkCandidateFs = '';
  int shrinkCandidateSizeBytes = 0;
  List<String> unsupportedStorageBlockers = [];
  List<String> unsupportedStorageDetails = [];
  bool isDetectingOS = false; // UI'da loading göstermek için

  // Navigasyon metodları
  void nextStep() {
    if (_currentStep < steps.length - 1) {
      _currentStep++;
      notifyListeners();
    }
  }

  void previousStep() {
    if (installationActive) return;
    if (_currentStep > 0) {
      _currentStep--;
      if (_currentStep <= 1) clearConfirmation();
      notifyListeners();
    }
  }

  void goToStep(int stepIndex) {
    if (installationActive) return;
    if (stepIndex >= 0 &&
        stepIndex < steps.length &&
        stepIndex <= _currentStep) {
      // Sadece ilerlediği adımlara veya geriye dönebilir
      _currentStep = stepIndex;
      if (_currentStep <= 1) clearConfirmation();
      notifyListeners();
    }
  }

  // State Güncelleme metodları
  void updateLanguage(String languageCode) {
    if (translations.localeFor(languageCode) == null) return;
    selectedLanguage = languageCode;
    notifyListeners();
  }

  List<InstallerLocale> get availableLocales => translations.selectableLocales;
  int get activeLocaleCount => translations.selectableLocales.length;
  int get draftLocaleCount => translations.inactiveLocales.length;

  InstallerLocale get selectedLocale {
    return translations.localeFor(selectedLanguage) ??
        translations.localeFor(translations.fallbackLocale) ??
        translations.selectableLocales.first;
  }

  void updateDiskParams(String disk, String fs, String partition) {
    if (installationActive) return;
    clearConfirmation();
    selectedDisk = disk;
    fileSystem = 'btrfs';
    partitionMethod = partition;
    notifyListeners();
  }

  void updateFileSystem(String fs) {
    if (installationActive) return;
    clearConfirmation();
    fileSystem = 'btrfs';
    notifyListeners();
  }

  void updatePartitionMethod(String method) {
    if (installationActive) return;
    clearConfirmation();
    selectedFreeSpace = {};
    if (!const [
      'full',
      'free_space',
      'manual',
      'replace',
      'shrink',
    ].contains(method)) {
      notifyListeners();
      return;
    }
    partitionMethod = method;
    notifyListeners();
  }

  void updateLinuxDiskSize(double sizeGb) {
    if (installationActive) return;
    clearConfirmation();
    final maxGb = totalDiskSizeGB;
    linuxDiskSizeGB = sizeGb.clamp(40.0, maxGb < 40.0 ? 40.0 : maxGb);
    notifyListeners();
  }

  void updateFreeSpaceSelection(Map<String, dynamic>? freeSpace) {
    if (installationActive) return;
    clearConfirmation();
    selectedFreeSpace = freeSpace == null
        ? {}
        : Map<String, dynamic>.from(freeSpace);
    notifyListeners();
  }

  void selectDisk(Map<String, dynamic> diskObj) {
    if (installationActive) return;
    clearConfirmation();
    final newDisk = diskObj['name'] as String;
    // Eğer önceden seçilen disk ile yenisi farklıysa eski disk bölümlerini iptal et (Sıfırla)
    if (selectedDisk != newDisk) {
      manualPartitions.clear();
      selectedFreeSpace = {};
    }
    selectedDiskDetails = diskObj;
    selectedDisk = newDisk;
    hasExistingOS = false;
    detectedOS = '';
    hasExistingEfi = false;
    existingEfiPartition = '';
    diskFreeSpaceBytes = 0;
    largestFreeContiguousBytes = 0;
    diskBootMode = 'unknown';
    diskPartitionTable = 'unknown';
    shrinkCandidatePartition = '';
    shrinkCandidateFs = '';
    shrinkCandidateSizeBytes = 0;
    unsupportedStorageBlockers = [];
    unsupportedStorageDetails = [];

    // Boyutu Byte'dan GB'a çeviriyoruz
    final sizeBytes = diskObj['size'];
    if (sizeBytes != null && sizeBytes is int) {
      totalDiskSizeGB = sizeBytes / (1024 * 1024 * 1024);
      if (totalDiskSizeGB < 40) {
        totalDiskSizeGB = 40.0; // Slider patlamamasi icin min deger
      }
      linuxDiskSizeGB = (totalDiskSizeGB - 40).clamp(40.0, totalDiskSizeGB);
    }
    notifyListeners();

    // Arka planda disk detaylarını çek
    _detectDiskOS(newDisk);
  }

  Future<void> _detectDiskOS(String diskName) async {
    isDetectingOS = true;
    notifyListeners();

    try {
      final details = await DiskService.instance.detectDiskDetails(diskName);
      hasExistingOS = details['hasExistingOS'] as bool;
      detectedOS = details['detectedOS'] as String;
      hasExistingEfi = details['hasEfiPartition'] as bool;
      existingEfiPartition = details['efiPartitionName'] as String;
      diskFreeSpaceBytes = details['freeSpaceBytes'] as int;
      largestFreeContiguousBytes =
          (details['largestFreeContiguousBytes'] as int?) ?? 0;
      diskBootMode = (details['bootMode'] as String?) ?? 'unknown';
      diskPartitionTable = (details['partitionTable'] as String?) ?? 'unknown';
      shrinkCandidatePartition =
          (details['shrinkCandidatePartition'] as String?) ?? '';
      shrinkCandidateFs = (details['shrinkCandidateFs'] as String?) ?? '';
      shrinkCandidateSizeBytes =
          (details['shrinkCandidateSizeBytes'] as int?) ?? 0;
      unsupportedStorageBlockers =
          (details['unsupportedStorageBlockers'] as List<dynamic>? ?? [])
              .map((entry) => entry.toString())
              .toList();
      unsupportedStorageDetails =
          (details['unsupportedStorageDetails'] as List<dynamic>? ?? [])
              .map((entry) => entry.toString())
              .toList();
      final maxGb = totalDiskSizeGB;
      if (maxGb >= 40.0) {
        linuxDiskSizeGB = linuxDiskSizeGB.clamp(40.0, maxGb);
      }
    } catch (e) {
      hasExistingOS = false;
      detectedOS = '';
      hasExistingEfi = false;
      existingEfiPartition = '';
      diskFreeSpaceBytes = 0;
      largestFreeContiguousBytes = 0;
      diskBootMode = 'unknown';
      diskPartitionTable = 'unknown';
      shrinkCandidatePartition = '';
      shrinkCandidateFs = '';
      shrinkCandidateSizeBytes = 0;
      unsupportedStorageBlockers = [];
      unsupportedStorageDetails = [];
    }

    isDetectingOS = false;
    notifyListeners();
  }
}

extension LocalizationExtension on InstallerState {
  String t(String key, [Map<String, String> placeholders = const {}]) {
    var value = translations.translate(selectedLanguage, key);
    for (final entry in placeholders.entries) {
      value = value.replaceAll('{${entry.key}}', entry.value);
    }
    return value;
  }
}
