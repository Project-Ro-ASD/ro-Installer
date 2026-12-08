import 'dart:convert';
import '../../models/approved_full_disk_plan.dart';
import '../../models/approved_manual_plan.dart';
import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_installation_plan.dart';
import '../../models/standard_storage_layout.dart';
import '../helper_protocol.dart';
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
    final shrink = approved.shrink;
    if (approved.newSlots.isNotEmpty && !ctx.isMock) {
      final tool = await ctx.commandRunner.run('sh', [
        '-c',
        replaced == null && shrink == null
            ? 'command -v sfdisk >/dev/null 2>&1'
            : 'command -v sfdisk >/dev/null 2>&1 && '
                  'command -v wipefs >/dev/null 2>&1',
      ]);
      if (!tool.started || tool.exitCode != 0) {
        return StageResult.fail(
          replaced == null && shrink == null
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
    if (shrink != null) {
      // Nothing after a failed or vanished CLI touches N or the table: its
      // ntfsresize, e2fsck/resize2fs or btrfs resize runs in its own session
      // and may still be writing.
      final failure = await _shrinkSourcePartition(ctx, approved);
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
    // Proof (all but N's end and the new slots), N's end == newEndSector with
    // its start/type/GUID/attributes unchanged, and each new slot's extent.
    final layout = approved.verifyCreated(
      GptDiskSnapshot.fromV1Json(after['snapshot']),
      after['preservationFingerprint'] as String,
    );
    if (shrink != null) {
      // The freed tail still holds the old file system's bytes: no old
      // signature may survive next to the new file systems. N itself is
      // never wiped.
      for (final part in approved.plan.parts.where((p) => p.isNew)) {
        if (part.number == shrink.shrunkNumber) {
          return StageResult.fail('Küçültülen bölüm yeni bölüm sayıldı.');
        }
        final wipe = await ctx.commandRunner.run(
          'wipefs',
          ['-a', part.target],
          isMock: ctx.isMock,
          timeout: const Duration(seconds: 60),
        );
        if (!wipe.started || wipe.exitCode != 0) {
          return StageResult.fail('Yeni bölümün eski imzaları silinemedi.');
        }
      }
    }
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

/// Shrink only, after the mutation gate and before any table write: the file
/// system on N is resized by its root CLI (NTFS: ro_installer_ntfs.py; ext4
/// and Btrfs: ro_installer_linuxfs.py), which re-checks the inspection
/// fingerprint, runs a bounded read-only trial, then the resize to
/// completion. No timeout and no kill here. Anything but the exact success
/// answer fails the install with the partition table untouched.
///
/// Each failure says only what holds. SHRINK_REFUSED: the resize never ran
/// (no CLI started, or the CLI reported a refusal it raises before its
/// resize; for NTFS nothing was written at all, while the ext4 CLI may
/// already have run `e2fsck -f -p` and the Btrfs CLI its read-write mount, so
/// the Linux text claims only that the partition was not shrunk). SHRINK_INCOMPLETE: the file system may
/// already be smaller (resize_failed, a lost or unreadable CLI answer, any
/// answer that is not the exact success, or a resumed plan, whose volume an
/// earlier run already shrank). SHRINK_TABLE_FAILED: the volume was shrunk
/// but sfdisk -N failed, so only N's end may have moved. The texts name
/// Windows only for NTFS.
Future<StageResult?> _shrinkSourcePartition(
  StageContext ctx,
  ApprovedManualPlan approved,
) async {
  final shrunk = approved.shrink!.shrunk;
  final node = approved.shrinkDevice;
  final ntfs = shrunk.isNtfs;
  final what = ntfs ? 'Windows' : shrunk.fileSystem;
  StageResult incomplete(String detail) {
    ctx.log('$what küçültmesi tamamlanmadı: $detail');
    return StageResult.fail(
      ntfs
          ? ctx.t(
              'shrink_incomplete_table_unchanged',
              'Windows dosya sistemi bölümünün içinde zaten küçültülmüş '
                  'olabilir; bölüm tablosu değiştirilmedi.',
            )
          : ctx.t(
              'shrink_incomplete_linux_table_unchanged',
              'Bölüm tablosu değiştirilmedi; küçültülen bölümün dosya sistemi '
                  'bölümünün içinde zaten küçülmüş olabilir.',
            ),
      code: 'SHRINK_INCOMPLETE',
    );
  }

  StageResult refuse(String detail) {
    // A resumed plan's volume was already shrunk by an earlier run.
    if (shrunk.resume) return incomplete(detail);
    ctx.log('$what küçültme adımı reddedildi: $detail');
    return StageResult.fail(
      ntfs
          ? ctx.t(
              'shrink_refused_windows_unchanged',
              'Windows değiştirilmedi; bölüm tablosu değiştirilmedi.',
            )
          : ctx.t(
              'shrink_refused_linux_unchanged',
              'Bölüm küçültülmedi; bölüm tablosu değiştirilmedi.',
            ),
      code: 'SHRINK_REFUSED',
    );
  }

  if (node == null || approved.plan.parts.any((p) => p.target == node)) {
    return refuse('küçültülecek bölüm aygıtı geçersiz');
  }
  // The helper resolved N's kernel node; it must still be a block device.
  // Mock mode simulates this check like every other command; the write
  // below is mocked too, so a mock install never reaches the device.
  final isBlock = await ctx.commandRunner.run(
    'test',
    ['-b', node],
    isMock: ctx.isMock,
    timeout: const Duration(seconds: 10),
  );
  if (!isBlock.started || isBlock.exitCode != 0) {
    return refuse('$node bir blok aygıtı değil');
  }
  // null: the CLI never started (nothing written); `{}`: it ran but its
  // answer is lost or unreadable (a resize may have run).
  Future<Map<String, dynamic>?> action() async {
    final result = await ctx.commandRunner.run(
      '/usr/bin/python3',
      [
        '-I',
        if (ntfs) ...[
          '/usr/libexec/ro_installer_ntfs.py',
          '--shrink',
        ] else ...[
          '/usr/libexec/ro_installer_linuxfs.py',
          '--shrink',
          shrunk.fileSystem,
        ],
        node,
        '${shrunk.targetBytes}',
        shrunk.inspectionFingerprint,
      ],
      isMock: ctx.isMock,
      // No timeout: a real resize must never be stopped half way.
    );
    if (!result.started) return null;
    if (result.exitCode != 0 || utf8.encode(result.stdout).length > 1024) {
      return const {};
    }
    try {
      return decodeProtocolObject(result.stdout.trim(), limit: 1024);
    } catch (_) {
      return const {};
    }
  }

  final observation = ctx.observation;
  final value = observation == null
      ? await action()
      : await observation.span(
          ntfs ? 'partition.ntfsShrink' : 'partition.linuxShrink',
          action,
          success: (v) =>
              v != null && v.isNotEmpty && !v.containsKey('refusal'),
        );
  if (value == null) return refuse('küçültme aracı başlatılamadı');
  if (value.isEmpty) return incomplete('küçültme aracının yanıtı alınamadı');
  if (exactFields(value, {'refusal'})) {
    final reason = value['refusal'];
    final safe = reason is String && RegExp(r'^[a-z_]{1,32}$').hasMatch(reason)
        ? reason
        : '?';
    // Raised by each CLI before its resize (ntfsresize; resize2fs; btrfs
    // filesystem resize). Anything else may follow one.
    final beforeWrite = ntfs
        ? const {'hibernated', 'dirty', 'unreadable', 'changed', 'trial_failed'}
        : const {
            'dirty',
            'unreadable',
            'multi_device',
            'busy_fs',
            'changed',
            'trial_failed',
          };
    return beforeWrite.contains(reason)
        ? refuse('reddedildi ($safe)')
        : incomplete('reddedildi ($safe)');
  }
  final volume = value['volumeBytes'];
  if (!exactFields(value, {'resized', 'volumeBytes'}) ||
      value['resized'] is! bool ||
      // A fresh plan resizes; a resumed one finds the volume already shrunk.
      value['resized'] != !shrunk.resume ||
      volume is! int ||
      volume <= 0 ||
      // The volume must fit the partition N is about to become.
      volume > shrunk.targetBytes) {
    return incomplete('beklenmeyen küçültme sonucu');
  }
  final unit = ntfs ? 'NTFS' : shrunk.fileSystem;
  ctx.log(
    shrunk.resume
        ? '$unit birimi zaten küçültülmüş: $volume bayt.'
        : '$unit birimi küçültüldü: $volume bayt.',
  );
  final resize = await ctx.commandRunner.run(
    'sfdisk',
    [
      '-N',
      '${shrunk.number}',
      '--no-reread',
      '--no-tell-kernel',
      '--wipe',
      'never',
      '--wipe-partitions',
      'never',
      approved.plan.snapshot.device.path,
    ],
    stdinText:
        '${shrunk.startSector},${shrunk.newEndSector - shrunk.startSector + 1}\n',
    isMock: ctx.isMock,
    timeout: const Duration(seconds: 60),
  );
  if (!resize.started || resize.exitCode != 0) {
    ctx.log('Küçültülen bölümün tablo girdisi güncellenemedi.');
    return StageResult.fail(
      ntfs
          ? ctx.t(
              'shrink_incomplete_table_entry',
              'Windows dosya sistemi küçültüldü, ancak yeni boyut bölüm '
                  'tablosuna yazılamadı.',
            )
          : ctx.t(
              'shrink_incomplete_linux_table_entry',
              'Dosya sistemi küçültüldü, ancak yeni boyutu bölüm tablosuna '
                  'yazılamadı.',
            ),
      code: 'SHRINK_TABLE_FAILED',
    );
  }
  return null;
}
