import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_luks.dart';
import '../../models/manual_v2_target.dart';
import 'stage_context.dart';

final _node = RegExp(
  r'^/dev/[A-Za-z0-9_-]{1,128}$|^/dev/mapper/ro-luks-[1-9][0-9]{0,3}$',
);
final _uuid = RegExp(r'^[A-Za-z0-9-]{1,64}$');

/// Reads, after mkfs and the copy, how fstab and the kernel command line can
/// name each row of the v2 target. Returns null on any doubt (never a guess).
///
/// Mounted rows use the node stage 4 proved (`--mounts`); a swap row is never
/// mounted, so its node is the one block device carrying its helper-allocated
/// PARTUUID, which must be a partition of the target disk. Per row:
/// `blkid -p` on the node must show the planned file system and the planned
/// PARTUUID. The file-system UUID names it when no other block device of the
/// computer has the same UUID (`blkid -c /dev/null -t UUID=`); otherwise (a
/// cloned kept file system) its PARTUUID does, if that one is unique, except
/// for Btrfs, which the kernel cannot tell apart by UUID at all, and the file
/// system holding /boot (the /boot row, or the root when /boot lives inside
/// it), which GRUB finds by its UUID: both refused. Phase 2a / D: a
/// partition kept at /, /boot or /var (proven empty, its UUID proven unique
/// at admission) is refused too.
Future<Map<int, ManualV2Identity>?> readManualV2Identities(
  StageContext ctx,
) async {
  final target = ctx.manualV2Target;
  final bound = ctx.manualV2Mounts;
  if (target == null || bound == null) {
    ctx.log('HATA: Kimlik okuması için onaylı v2 bağlama düzeni yok.');
    return null;
  }
  // Every refusal names its row and reason (stage 8's failure detail).
  Map<int, ManualV2Identity>? refuse(String point, String why) {
    ctx.log('HATA: $point kimliği okunamadı: $why.');
    return null;
  }

  if (ctx.isMock) {
    return {
      for (final r in target.rows)
        r.number: ManualV2Identity(
          '/dev/mock${r.number}',
          'MOCK-${r.number}',
          r.partitionGuid,
          luksUuid: r.encrypt ? 'MOCK-LUKS-${r.number}' : null,
        ),
    };
  }
  final disk = bound.disk;
  // Why the last blkid -t search gave no list (exit code or shape).
  var searchProblem = '';
  try {
    Future<List<String>?> devices(String token) async {
      final result = await ctx.commandRunner.run('blkid', [
        '-c',
        '/dev/null',
        '-o',
        'device',
        '-t',
        token,
      ], timeout: const Duration(seconds: 30));
      if (!result.started || result.exitCode != 0) {
        searchProblem = result.started
            ? 'çıkış ${result.exitCode}${result.exitCode == 2 ? ', aygıt yok' : ''}'
            : 'başlamadı';
        return null;
      }
      searchProblem = 'beklenmeyen çıktı';
      final lines = result.stdout
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      return lines.length <= 64 && lines.every(_node.hasMatch) ? lines : null;
    }

    final identities = <int, ManualV2Identity>{};
    for (final row in target.rows) {
      final String node;
      final point = row.mountPoint;
      final byGuid = await devices('PARTUUID=${row.partitionGuid}');
      if (byGuid == null) {
        return refuse(point, 'blkid PARTUUID araması: $searchProblem');
      }
      if (row.mountPoint == 'swap') {
        if (byGuid.length != 1 ||
            !byGuid.single.startsWith(disk) ||
            byGuid.single == disk) {
          return refuse(
            point,
            'PARTUUID ${byGuid.length} aygıtta (${byGuid.take(3).join(' ')}), '
            'tek bir $disk bölümü bekleniyordu',
          );
        }
        node = byGuid.single;
      } else {
        node = bound.node(
          bound.layout.mounts.firstWhere((m) => m.number == row.number),
        );
      }
      // `blkid -p -o export` of [device] as one map (a key twice: refused).
      Future<(Map<String, String>?, String)> probeOf(String device) async {
        final probe = await ctx.commandRunner.run('blkid', [
          '-p',
          '-o',
          'export',
          device,
        ], timeout: const Duration(seconds: 30));
        if (!probe.started || probe.exitCode != 0) {
          return (null, 'blkid -p $device çıkış ${probe.exitCode}');
        }
        final fields = <String, String>{};
        for (final line in probe.stdout.split('\n')) {
          final eq = line.indexOf('=');
          if (eq <= 0) continue;
          final key = line.substring(0, eq);
          if (fields.containsKey(key)) {
            return (null, 'blkid -p $device $key iki kez yazdı');
          }
          fields[key] = line.substring(eq + 1).trim();
        }
        return (fields, '');
      }

      // Phase 2a / F: an encrypted row's partition carries a LUKS2 header
      // (its GPT entry is the plan's, its LUKS UUID unique on the computer);
      // the file system is read on the mapper, which has no GPT entry.
      String? luksUuid;
      var partitionFields = <String, String>{};
      if (row.encrypt) {
        final partition = bound.partitionNode(row.number);
        if (node != ManualV2Luks.mapperNode(row.number)) {
          return refuse(point, '$node şifreli bölümün aygıtı değil');
        }
        final (header, why) = await probeOf(partition);
        if (header == null) return refuse(point, why);
        if (header['TYPE'] != 'crypto_LUKS' || header['VERSION'] != '2') {
          return refuse(
            point,
            '$partition TYPE ${header['TYPE'] ?? '(yok)'} sürüm '
            '${header['VERSION'] ?? '(yok)'}, beklenen crypto_LUKS 2',
          );
        }
        luksUuid = header['UUID'];
        if (luksUuid == null || !_uuid.hasMatch(luksUuid)) {
          return refuse(point, '$partition LUKS UUID yok veya geçersiz');
        }
        final byLuks = await devices('UUID=$luksUuid');
        if (byLuks == null ||
            byLuks.length != 1 ||
            byLuks.single != partition) {
          return refuse(point, 'LUKS UUID tek bir bölümde değil');
        }
        partitionFields = header;
      }
      final (fields, why) = await probeOf(node);
      if (fields == null) return refuse(point, why);
      if (row.encrypt) {
        fields.remove('PART_ENTRY_UUID');
        if (partitionFields['PART_ENTRY_UUID'] case final guid?) {
          fields['PART_ENTRY_UUID'] = guid;
        }
      }
      final uuid = fields['UUID'];
      if (fields['TYPE'] != row.blkidType) {
        return refuse(
          point,
          '$node TYPE ${fields['TYPE'] ?? '(yok)'}, beklenen ${row.blkidType}',
        );
      }
      if (fields['PART_ENTRY_UUID']?.toLowerCase() != row.partitionGuid) {
        return refuse(
          point,
          fields['PART_ENTRY_UUID'] == null
              ? '$node PART_ENTRY_UUID yok'
              : '$node PART_ENTRY_UUID plandakinden farklı',
        );
      }
      if (uuid == null || !_uuid.hasMatch(uuid)) {
        return refuse(point, '$node UUID yok veya geçersiz');
      }
      final byUuid = await devices('UUID=$uuid');
      if (byUuid == null) {
        return refuse(point, 'blkid UUID araması: $searchProblem');
      }
      if (!byUuid.contains(node)) {
        return refuse(
          point,
          'UUID araması $node düğümünü bulmadı '
          '(${byUuid.take(3).join(' ')})',
        );
      }
      if (byUuid.length == 1) {
        identities[row.number] = ManualV2Identity(
          node,
          uuid,
          row.partitionGuid,
          luksUuid: luksUuid,
        );
      } else if (!row.encrypt &&
          row.fileSystem != 'btrfs' &&
          // GRUB finds /boot by its file-system UUID (the ESP stub): the
          // /boot row, or the root when /boot is a directory of it.
          row.mountPoint != target.bootFileSystem.mountPoint &&
          // Phase 2a / D: a partition kept at /, /boot or /var keeps its old
          // UUID; admission proved it unique, so a copy elsewhere now is a
          // change (and 10_linux names the root by UUID anyway).
          !(row.keepsData &&
              ManualPlanV2Rules.emptyProofMountPoints.contains(
                row.mountPoint,
              )) &&
          byGuid.length == 1 &&
          byGuid.first == node) {
        ctx.log(
          'UYARI: ${row.mountPoint} dosya sistemi kimliği başka bir aygıtta da '
          'var; fstab bölüm kimliğini (PARTUUID) kullanacak.',
        );
        identities[row.number] = ManualV2Identity(
          node,
          uuid,
          row.partitionGuid,
          byPartition: true,
        );
      } else {
        ctx.log(
          'HATA: ${row.mountPoint} dosya sistemi kimliği başka bir aygıtta da '
          'var ve ayırt edilemiyor.',
        );
        return null;
      }
    }
    return identities;
  } on Object catch (error) {
    // Never the exception text (it may quote command output).
    ctx.log('HATA: Kimlikler okunurken hata: ${error.runtimeType}.');
    return null;
  }
}
