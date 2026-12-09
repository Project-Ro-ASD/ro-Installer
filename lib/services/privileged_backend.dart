import '../models/approved_manual_plan.dart';
import '../models/approved_manual_v2_plan.dart';
import '../models/manual_plan_v2.dart';
import 'sha256.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'helper_protocol.dart';
import 'install_service.dart';
import '../models/approved_full_disk_plan.dart';
import '../models/approved_free_space_plan.dart';
import '../models/detected_systems.dart';

/// A strict, non-GUI adapter around the existing nine-stage Dart engine.
/// Only helper-generated values enter the engine state; no profile/path/env API.
Future<int> runPrivilegedBackend(
  Stream<List<int>> input,
  void Function(Map<String, dynamic>) emit, {
  InstallService? service,
  Future<bool> Function()? rootCheck,
  bool isMock = false,
}) async {
  var stage = 0;
  var progress = 0.0;
  Timer? heartbeat;
  StreamIterator<String>? lines;
  var authorized = false;
  void publish() => emit({
    'protocolVersion': 1,
    'type': 'progress',
    'stage': stage,
    'progress': progress,
    'messageKey': helperStageKeys[stage],
  });
  try {
    if (!await (rootCheck ?? _isRoot)()) {
      throw const FormatException('Root required');
    }
    // A manual v2 payload (approval with its program, v2 snapshot) may be up
    // to the helper's V2_MAX_BACKEND_BYTES; every other one keeps 32768.
    var bytes = 0;
    final bounded = input.map((chunk) {
      bytes += chunk.length;
      if (bytes > backendV2InputLimit) {
        throw const FormatException('Input limit');
      }
      return chunk;
    });
    lines = StreamIterator(
      bounded.transform(utf8.decoder).transform(const LineSplitter()),
    );
    if (!await lines.moveNext().timeout(const Duration(seconds: 5))) {
      throw const FormatException('Missing request');
    }
    final line = lines.current;
    final request = decodeProtocolObject(
      line,
      limit: ManualPlanV2Rules.maxBackendBytes,
    );
    final isFree = request['operation'] == 'install-free-space';
    final isManual = request['operation'] == 'install-manual';
    final source = request['sourceSnapshot'];
    final isManualV2 =
        isManual &&
        source is Map<String, dynamic> &&
        source['schemaVersion'] == 2;
    // The v1 manual plan is gone: a manual approval without the v2 schema
    // is refused before anything else is read.
    if (isManual && !isManualV2) {
      throw const FormatException('Manual plan v1 is no longer supported');
    }
    if (!isManualV2 && utf8.encode(line).length > backendInputLimit) {
      throw const FormatException('Input limit');
    }
    // The helper hashes the exact line it wrote (ASCII JSON): the v2
    // ready/continue pair carries this digest instead of the approval.
    final payloadDigest = isManualV2 ? sha256Hex(utf8.encode(line)) : null;
    final isReplace = request['operation'] == 'install-replace';
    final isShrink = request['operation'] == 'install-shrink';
    if (!exactFields(request, {
          'protocolVersion',
          'operation',
          'disk',
          'expectedDevice',
          'retainedSystems',
          'bootMenu',
          if (request.containsKey('uiLanguage')) 'uiLanguage',
          if (request.containsKey('includeCopyProgress')) 'includeCopyProgress',
          if (request.containsKey('confirmedPlan')) 'confirmedPlan',
          if (isFree || isManual || isReplace || isShrink) 'sourceSnapshot',
        }) ||
        request['protocolVersion'] is! int ||
        request['protocolVersion'] != 1 ||
        !const [
          'install-full-disk',
          'install-free-space',
          'install-manual',
          'install-replace',
          'install-shrink',
        ].contains(request['operation']) ||
        (request.containsKey('includeCopyProgress') &&
            request['includeCopyProgress'] != true) ||
        (request.containsKey('uiLanguage') &&
            !installerUiLanguages.contains(request['uiLanguage'])) ||
        request['expectedDevice'] is! Map<String, dynamic> ||
        !exactFields(request['expectedDevice'], {
          'majorMinor',
          'size',
          'diskSequence',
        })) {
      throw const FormatException('Request');
    }
    // The helper always supplies both; a missing or inconsistent pair fails closed.
    final rawRetained = request['retainedSystems'];
    final bootMenu = request['bootMenu'];
    if (rawRetained is! List ||
        rawRetained.length > DetectedSystems.maxEntries ||
        (bootMenu != 'hidden' && bootMenu != 'visible')) {
      throw const FormatException('Boot menu data');
    }
    final retainedSystems = List<DetectedSystem>.unmodifiable([
      for (final item in rawRetained) DetectedSystem.fromJson(item),
    ]);
    if (bootMenu == 'hidden' && retainedSystems.isNotEmpty) {
      throw const FormatException('Hidden boot menu with retained systems');
    }
    final identity = DeviceIdentity.fromJson({
      'path': request['disk'],
      ...request['expectedDevice'] as Map<String, dynamic>,
    });
    final freePlan = isFree
        ? ApprovedFreeSpacePlan.fromJson({
            'snapshot': request['sourceSnapshot'],
            'approval': request['confirmedPlan'],
          })
        : null;
    if (freePlan != null &&
        !samePlanValue(freePlan.plan.snapshot.device.json, identity.json)) {
      throw const FormatException('Free-space identity mismatch');
    }
    final manualV2Plan = isManualV2
        ? ApprovedManualV2Plan.fromJson({
            'snapshot': request['sourceSnapshot'],
            'approval': request['confirmedPlan'],
          })
        : null;
    if (manualV2Plan != null &&
        !samePlanValue(manualV2Plan.device.json, identity.json)) {
      throw const FormatException('Manual v2 identity mismatch');
    }
    final manualPlan = isReplace || isShrink
        ? ApprovedManualPlan.fromJson({
            'snapshot': request['sourceSnapshot'],
            'approval': request['confirmedPlan'],
          })
        : null;
    if (manualPlan != null &&
        !samePlanValue(manualPlan.plan.snapshot.device.json, identity.json)) {
      throw const FormatException('Manual identity mismatch');
    }
    // One operation never accepts the other's approval.
    if (manualPlan != null &&
        ((manualPlan.replace != null) != isReplace ||
            (manualPlan.shrink != null) != isShrink)) {
      throw const FormatException('Approval does not match the operation');
    }
    final plan =
        !isFree &&
            !isManual &&
            !isReplace &&
            !isShrink &&
            request.containsKey('confirmedPlan')
        ? ApprovedFullDiskPlan.fromJson(request['confirmedPlan'])
        : null;
    if (plan != null && !samePlanValue(plan.device.json, identity.json)) {
      throw const FormatException('Plan identity mismatch');
    }
    // Fixed full/Btrfs configuration. No GUI state, sources, targets, test flags,
    // chroots, boot arguments or environment overrides cross this boundary.
    final state = <String, dynamic>{
      'selectedDisk': identity.path,
      'partitionMethod': isShrink
          ? 'shrink'
          : isReplace
          ? 'replace'
          : isManual
          ? 'manual'
          : isFree
          ? 'free_space'
          : 'full',
      'fileSystem': 'btrfs',
      'selectedLanguage': request['uiLanguage'] ?? 'en',
      '_retainedSystems': retainedSystems,
      '_bootMenuHidden': bootMenu == 'hidden',
      if (plan != null) '_approvedFullDiskPlan': plan.json,
      if (freePlan != null) '_approvedFreeSpacePlan': freePlan.json,
      if (manualPlan != null) '_approvedManualPlan': manualPlan.json,
      if (manualV2Plan != null) '_approvedManualV2Plan': manualV2Plan.json,
    };
    publish();
    heartbeat = Timer.periodic(const Duration(seconds: 5), (_) => publish());
    final success = await (service ?? InstallService()).runInstall(
      state,
      (value, _) {
        if (value >= 0) progress = value.clamp(0.0, 1.0);
        publish();
      },
      (
        _,
      ) {}, // Never forward arbitrary command output across the trust boundary.
      isMock: isMock,
      onCopyProgress: request['includeCopyProgress'] == true
          ? (value) {
              try {
                emit(value.toJson());
              } catch (_) {}
            }
          : null,
      onStage: (value) {
        stage = value;
        publish();
      },
      beforeFirstMutation: () async {
        if (authorized) throw const FormatException('Repeated mutation gate');
        if (!matchesApprovedPlan(state, expected: plan) ||
            (freePlan != null && !freePlan.matchesState(state)) ||
            (manualPlan != null && !manualPlan.matchesState(state)) ||
            (manualV2Plan != null && !manualV2Plan.matchesState(state))) {
          throw const FormatException('Stale plan');
        }
        final authorizationLines = lines!;
        emit({
          'protocolVersion': 1,
          'type': 'ready',
          if (payloadDigest != null)
            'payloadDigest': payloadDigest
          else if (plan != null || freePlan != null || manualPlan != null)
            'confirmedPlan':
                manualPlan?.approval ?? freePlan?.approval ?? plan!.json,
        });
        if (!await authorizationLines.moveNext().timeout(
          backendGateTimeout(
            request['operation'] as String,
            manualV2Resizes: manualV2Plan?.inspectedResizes,
          ),
        )) {
          throw const FormatException('Missing authorization');
        }
        final gate = decodeProtocolObject(authorizationLines.current);
        if (!exactFields(gate, {
              'protocolVersion',
              'type',
              'device',
              if (payloadDigest != null)
                'payloadDigest'
              else if (plan != null || freePlan != null || manualPlan != null)
                'confirmedPlan',
            }) ||
            (payloadDigest != null && gate['payloadDigest'] != payloadDigest) ||
            (plan != null &&
                !samePlanValue(gate['confirmedPlan'], plan.json)) ||
            (freePlan != null &&
                !samePlanValue(gate['confirmedPlan'], freePlan.approval)) ||
            (manualPlan != null &&
                !samePlanValue(gate['confirmedPlan'], manualPlan.approval)) ||
            gate['protocolVersion'] is! int ||
            gate['protocolVersion'] != 1 ||
            gate['type'] != 'continue' ||
            gate['device'] is! Map<String, dynamic> ||
            jsonEncode(DeviceIdentity.fromJson(gate['device']).json) !=
                jsonEncode(identity.json)) {
          throw const FormatException('Identity authorization mismatch');
        }
        if (await authorizationLines.moveNext().timeout(
          const Duration(seconds: 1),
        )) {
          throw const FormatException('Unexpected backend input after gate');
        }
        authorized = true;
      },
    );
    heartbeat.cancel();
    emit({
      'protocolVersion': 1,
      'type': 'result',
      'ok': success && authorized,
      'code': success && authorized ? 'OK' : 'INSTALL_FAILED',
    });
    return success && authorized ? 0 : 8;
  } catch (_) {
    emit({
      'protocolVersion': 1,
      'type': 'result',
      'ok': false,
      'code': 'BACKEND_ERROR',
    });
    return 9;
  } finally {
    heartbeat?.cancel();
    await lines?.cancel();
  }
}

/// The backend's input: one payload line plus the continue gate. A manual v2
/// payload may reach the helper's V2_MAX_BACKEND_BYTES; any other line keeps
/// [backendInputLimit].
const backendInputLimit = 32768;
const backendV2InputLimit = ManualPlanV2Rules.maxBackendBytes + 4096;

/// How long the backend waits for the helper's answer to its ready message:
/// the helper re-reads the table, the detected systems, the candidates and the
/// ESP before it answers. Replace repeats all of that (up to ~170 s); shrink
/// also re-reads the partition's facts, up to 130 s for ext4/Btrfs (~290 s).
/// A manual v2 install ([manualV2Resizes] set) reruns its whole admission: the
/// systems scan, the inspection worker (up to 120 s) and one facts engine per
/// resize other than XFS (up to 130 s each) — the same budget as its
/// validation (HelperClient.manualV2ValidationTimeout).
Duration backendGateTimeout(String operation, {int? manualV2Resizes}) =>
    manualV2Resizes != null
    ? Duration(seconds: 300 + 130 * manualV2Resizes)
    : Duration(
        seconds: switch (operation) {
          'install-replace' => 200,
          'install-shrink' => 320,
          'install-manual' => 45,
          _ => 15,
        },
      );

Future<bool> _isRoot() async {
  final result = await Process.run(
    '/usr/bin/id',
    ['-u'],
    environment: const {
      'PATH': '/usr/sbin:/usr/bin',
      'LC_ALL': 'C',
      'HOME': '/root',
    },
    includeParentEnvironment: false,
  );
  return result.exitCode == 0 && result.stdout.toString().trim() == '0';
}
