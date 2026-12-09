import '../../models/manual_v2_target.dart';
import 'stage_context.dart';

final _node = RegExp(r'^/dev/[A-Za-z0-9_-]{1,128}$');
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
/// it), which GRUB finds by its UUID: both refused.
Future<Map<int, ManualV2Identity>?> readManualV2Identities(
  StageContext ctx,
) async {
  final target = ctx.manualV2Target;
  final bound = ctx.manualV2Mounts;
  if (target == null || bound == null) return null;
  if (ctx.isMock) {
    return {
      for (final r in target.rows)
        r.number: ManualV2Identity(
          '/dev/mock${r.number}',
          'MOCK-${r.number}',
          r.partitionGuid,
        ),
    };
  }
  final disk = bound.disk;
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
      if (!result.started || result.exitCode != 0) return null;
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
      final byGuid = await devices('PARTUUID=${row.partitionGuid}');
      if (byGuid == null) return null;
      if (row.mountPoint == 'swap') {
        if (byGuid.length != 1 ||
            !byGuid.single.startsWith(disk) ||
            byGuid.single == disk) {
          return null;
        }
        node = byGuid.single;
      } else {
        node = bound.node(
          bound.layout.mounts.firstWhere((m) => m.number == row.number),
        );
      }
      final probe = await ctx.commandRunner.run('blkid', [
        '-p',
        '-o',
        'export',
        node,
      ], timeout: const Duration(seconds: 30));
      if (!probe.started || probe.exitCode != 0) return null;
      final fields = <String, String>{};
      for (final line in probe.stdout.split('\n')) {
        final eq = line.indexOf('=');
        if (eq <= 0) continue;
        final key = line.substring(0, eq);
        if (fields.containsKey(key)) return null;
        fields[key] = line.substring(eq + 1).trim();
      }
      final uuid = fields['UUID'];
      if (fields['TYPE'] != row.blkidType ||
          fields['PART_ENTRY_UUID']?.toLowerCase() != row.partitionGuid ||
          uuid == null ||
          !_uuid.hasMatch(uuid)) {
        return null;
      }
      final byUuid = await devices('UUID=$uuid');
      if (byUuid == null || !byUuid.contains(node)) return null;
      if (byUuid.length == 1) {
        identities[row.number] = ManualV2Identity(
          node,
          uuid,
          row.partitionGuid,
        );
      } else if (row.fileSystem != 'btrfs' &&
          // GRUB finds /boot by its file-system UUID (the ESP stub): the
          // /boot row, or the root when /boot is a directory of it.
          row.mountPoint != target.bootFileSystem.mountPoint &&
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
  } on Object {
    return null;
  }
}
