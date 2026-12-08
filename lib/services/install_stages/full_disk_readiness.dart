import 'dart:convert';
import '../../models/approved_full_disk_plan.dart';
import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_installation_plan.dart';
import '../../models/standard_storage_layout.dart';
import '../session_command_runner.dart';
import 'layout_readiness_bounds.dart';
import 'stage_context.dart';

enum FullDiskPartitionWriter { sgdisk, parted }

/// Accept only the fixed full-disk layout observed by the isolated GPT worker.
/// The worker also verifies both GPT copies and the kernel partition inventory.
bool matchesFullDiskLayout(
  ApprovedFullDiskPlan approved,
  GptDiskSnapshot value, {
  FullDiskPartitionWriter writer = FullDiskPartitionWriter.sgdisk,
}) {
  if (!samePlanValue(approved.device.json, value.device.json) ||
      value.partitions.length != 3) {
    return false;
  }
  final [esp, boot, root] = value.partitions;
  final sector = value.logicalSectorBytes;
  final align = 1048576 ~/ sector;
  final expectedEnd = writer == FullDiskPartitionWriter.parted
      ? (value.lastUsableSector + 1) ~/ align * align - 1
      : value.lastUsableSector;
  return esp.number == 1 &&
      boot.number == 2 &&
      root.number == 3 &&
      esp.typeGuid == ManualInstallationPlan.espTypeGuid &&
      boot.typeGuid == ManualInstallationPlan.bootTypeGuid &&
      root.typeGuid == ManualInstallationPlan.rootTypeGuid &&
      esp.attributesHex == '0000000000000000' &&
      boot.attributesHex == '0000000000000000' &&
      root.attributesHex == '0000000000000000' &&
      esp.startSector * sector == 1048576 &&
      (esp.endSector - esp.startSector + 1) * sector ==
          StandardStorageLayout.espBytes &&
      boot.startSector == esp.endSector + 1 &&
      (boot.endSector - boot.startSector + 1) * sector ==
          StandardStorageLayout.bootBytes &&
      root.startSector == boot.endSector + 1 &&
      root.endSector == expectedEnd &&
      (root.endSector - root.startSector + 1) * sector >=
          StandardStorageLayout.temporaryMinimumRootBytes;
}

/// Accepts the layout just created and binds it for the later rechecks.
Future<bool> waitForFullDiskLayout(
  StageContext ctx, {
  FullDiskPartitionWriter writer = FullDiskPartitionWriter.sgdisk,
  Duration Function()? monotonicElapsed,
}) async {
  GptDiskSnapshot? accepted;
  if (!await _readLayout(ctx, (approved, snapshot) {
    accepted = snapshot;
    return matchesFullDiskLayout(approved, snapshot, writer: writer);
  }, monotonicElapsed)) {
    return false;
  }
  ctx.verifiedFullDiskLayout = accepted;
  return true;
}

/// Before each format: still the approved device, carrying exactly the table
/// accepted after partitioning (GUIDs included, not only the same geometry).
Future<bool> fullDiskLayoutUnchanged(StageContext ctx) async {
  final verified = ctx.verifiedFullDiskLayout;
  return verified != null &&
      await _readLayout(
        ctx,
        (_, snapshot) => samePlanValue(verified.json, snapshot.json),
        null,
      );
}

/// Retries only what could not be read (target topology, failed probe), within
/// one window. Anything readable but different or malformed fails now.
/// No formatting, repair or fallback is authorized by an unsuccessful probe.
Future<bool> _readLayout(
  StageContext ctx,
  bool Function(ApprovedFullDiskPlan, GptDiskSnapshot) accept,
  Duration Function()? monotonicElapsed,
) async {
  final approved = ctx.approvedPlan, session = ctx.mountSession;
  if (approved == null || session == null || !ctx.approvedStateMatches) {
    return false;
  }
  final clock = Stopwatch()..start();
  final elapsed = monotonicElapsed ?? (() => clock.elapsed);
  for (
    var attempt = 0;
    attempt < 20 && elapsed() < layoutReadinessWindow;
    attempt++
  ) {
    if (!ctx.approvedStateMatches) return false;
    try {
      await session.validateTarget(approved.device.path, commit: true);
      final timeout = boundedProbeTimeout(elapsed());
      if (timeout == null) return false;
      final result = await ctx.commandRunner.run('/usr/bin/python3', [
        '-I',
        '/usr/libexec/ro_installer_gpt.py',
        '--probe',
        approved.device.path,
        jsonEncode(approved.device.json),
      ], timeout: timeout);
      if (elapsed() >= layoutReadinessWindow) return false;
      if (result.started && result.exitCode == 0) {
        if (utf8.encode(result.stdout).length > 4096) return false;
        final snapshot = GptDiskSnapshot.fromV1Json(jsonDecode(result.stdout));
        if (!accept(approved, snapshot) || !ctx.approvedStateMatches) {
          return false;
        }
        await session.validateTarget(approved.device.path, commit: true);
        return elapsed() < layoutReadinessWindow && ctx.approvedStateMatches;
      }
      if (!result.started) return false;
    } on TargetUnreadable {
      // Ask again below.
    } catch (_) {
      return false;
    }
    if (attempt < 19 && elapsed() < layoutReadinessWindow - layoutRetryDelay) {
      await Future<void>.delayed(layoutRetryDelay);
    }
  }
  return false;
}
