import '../../models/approved_full_disk_plan.dart';
import '../../models/approved_manual_plan.dart';
import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_installation_plan.dart';
import '../../models/standard_storage_layout.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// Only helper-owned slots can be appended. Existing GPT entries are immutable.
Future<StageResult> partitionApprovedManual(StageContext ctx) async {
  final approved = ctx.approvedManualPlan;
  if (approved == null || !ctx.approvedStateMatches) {
    return StageResult.fail('Doğrulanmış manuel plan gerekli.');
  }
  try {
    final before = await ctx.probeManualMetadata();
    if (!samePlanValue(before['snapshot'], approved.plan.snapshot.json) ||
        before['preservationFingerprint'] != approved.preservationFingerprint) {
      return StageResult.fail('Manuel planın kaynak diski değişti.');
    }
    final replaced = approved.replace?.replaced;
    if (approved.newSlots.isNotEmpty && !ctx.isMock) {
      final tool = await ctx.commandRunner.run('sh', [
        '-c',
        replaced == null
            ? 'command -v sfdisk >/dev/null 2>&1'
            : 'command -v sfdisk >/dev/null 2>&1 && '
                  'command -v wipefs >/dev/null 2>&1',
      ]);
      if (!tool.started || tool.exitCode != 0) {
        return StageResult.fail(
          replaced == null
              ? 'sfdisk bulunamadı.'
              : 'sfdisk veya wipefs bulunamadı.',
        );
      }
    }
    await ctx.beforeFirstMutation?.call();
    if (!ctx.approvedStateMatches) {
      return StageResult.fail('Manuel onay değişti.');
    }
    if (replaced != null) {
      final failure = await _removeReplacedPartition(ctx, approved, replaced);
      if (failure != null) return failure;
    }
    if (approved.newSlots.isNotEmpty) {
      final lines = <String>[];
      for (final part in approved.plan.parts.where((p) => p.isNew)) {
        final name = switch (part.role) {
          ManualPartitionRole.esp => StandardStorageLayout.espName,
          ManualPartitionRole.boot => StandardStorageLayout.bootName,
          ManualPartitionRole.root => StandardStorageLayout.rootName,
        };
        lines.add(
          '${part.number} : start=${part.startSector}, size=${part.endSector - part.startSector + 1}, type=${part.typeGuid}, uuid=${approved.allocationGuids[part.role.name]}, name="$name"',
        );
      }
      final result = await ctx.commandRunner.run(
        'sfdisk',
        [
          '--append',
          '--no-reread',
          '--no-tell-kernel',
          '--wipe',
          'never',
          '--wipe-partitions',
          'never',
          approved.plan.snapshot.device.path,
        ],
        stdinText: '${lines.join('\n')}\n',
        isMock: ctx.isMock,
        timeout: const Duration(seconds: 60),
      );
      if (!result.started || result.exitCode != 0) {
        return StageResult.fail('Manuel bölümler oluşturulamadı.');
      }
      for (final command in ['partprobe', 'udevadm']) {
        final scan = await ctx.commandRunner.run(
          command,
          command == 'partprobe'
              ? [approved.plan.snapshot.device.path]
              : ['settle'],
          isMock: ctx.isMock,
          timeout: const Duration(seconds: 30),
        );
        if (!scan.started || scan.exitCode != 0) {
          return StageResult.fail('Yeni bölüm aygıtları hazır değil.');
        }
      }
    }
    final after = await ctx.probeManualMetadata();
    final layout = approved.verifyCreated(
      GptDiskSnapshot.fromJson(after['snapshot']),
      after['preservationFingerprint'] as String,
    );
    ctx.bindCreatedManualLayout(layout);
    return StageResult.ok(
      'Manuel bölüm kimlikleri ve GPT koruması doğrulandı.',
    );
  } catch (_) {
    return StageResult.fail('Manuel bölüm sahipliği doğrulanamadı.');
  }
}

/// Replace only, after the mutation gate: every signature on N goes first
/// (old superblocks must not reappear inside the new file systems), then N's
/// GPT entry. The kernel is told once, after the new slots are appended.
Future<StageResult?> _removeReplacedPartition(
  StageContext ctx,
  ApprovedManualPlan approved,
  GptPartitionSnapshot replaced,
) async {
  final disk = approved.plan.snapshot.device.path;
  // N becomes the root slot; its device is the root's planned device.
  if (approved.plan.root.number != replaced.number) {
    return StageResult.fail('Değiştirilecek bölüm planla uyuşmuyor.');
  }
  final wipe = await ctx.commandRunner.run(
    'wipefs',
    ['-a', approved.plan.root.target],
    isMock: ctx.isMock,
    timeout: const Duration(seconds: 60),
  );
  if (!wipe.started || wipe.exitCode != 0) {
    return StageResult.fail('Değiştirilecek bölümün imzaları silinemedi.');
  }
  final delete = await ctx.commandRunner.run(
    'sfdisk',
    [
      '--delete',
      '--no-reread',
      '--no-tell-kernel',
      '--wipe',
      'never',
      '--wipe-partitions',
      'never',
      disk,
      '${replaced.number}',
    ],
    isMock: ctx.isMock,
    timeout: const Duration(seconds: 60),
  );
  if (!delete.started || delete.exitCode != 0) {
    return StageResult.fail('Değiştirilecek bölüm silinemedi.');
  }
  return null;
}
