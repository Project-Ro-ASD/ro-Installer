import '../../models/standard_storage_layout.dart';
import '../mount_session.dart';
import 'stage_context.dart';

/// How the target gets its SELinux labels. [firstBoot] costs the user one
/// extra automatic restart during the first start.
enum SelinuxRelabel { done, firstBoot }

const _marker = '/mnt/.autorelabel';
const noAutorelabelCheck = '[ ! -e $_marker ] && [ ! -L $_marker ]';

/// Kernel and tmpfs views bound into the target, and the ESP: FAT has no
/// labels, and a retained ESP must never be walked.
const _excluded = ['/proc', '/sys', '/dev', '/run', '/tmp', '/boot/efi'];
final _policyName = RegExp(r'^[a-z][a-z0-9_-]{0,31}$');

/// Relabels the whole target in its own namespace, like Anaconda does, and
/// proves it with a dry run. Must run after every other write into the target.
///
/// Any doubt (no policy, no tool, failure, a non-empty dry run) leaves the tree
/// as it is and asks the first boot to relabel instead.
///
/// The dry run alone is not enough: on an SELinux system setfiles skips a mount
/// without `seclabel` silently, in both passes. So every target mount must have
/// it first. A missing selinuxfs is no safety net either: setfiles then works
/// without a complaint. A live system without SELinux has no `seclabel` at all
/// and therefore takes the fallback.
///
/// Returns null only if the marker could not be written either.
Future<SelinuxRelabel?> relabelTarget(StageContext ctx) async {
  String? problem;
  try {
    problem = await _relabel(ctx);
  } catch (_) {
    problem = 'komut çalıştırılamadı';
  }
  if (problem == null) {
    ctx.log('✓ SELinux etiketleri hedefte yazıldı ve doğrulandı.');
    return ctx.selinuxRelabel = SelinuxRelabel.done;
  }
  ctx.log(
    'UYARI: SELinux etiketleri hedefte yazılamadı ($problem); ilk açılışta '
    'yazılacak ve sistem bir kez kendiliğinden yeniden başlayacak.',
  );
  final marked = await ctx.runCmd(
    'touch',
    [_marker],
    ctx.log,
    isMock: ctx.isMock,
  );
  return ctx.selinuxRelabel = marked ? SelinuxRelabel.firstBoot : null;
}

/// Every labelled mount of the target, or null if one of them has no labels or
/// a required one is missing. [table] is /proc/mounts as setfiles reads it
/// inside the target.
List<String>? _labelledTargetMounts(
  String table,
  Set<String> required,
  List<String> excluded,
) {
  final seen = <String>{};
  for (final line in table.trimRight().split('\n')) {
    final fields = line.split(' ');
    if (fields.length != 6) return null;
    final target = MountRecord.unescape(fields[1]);
    if (excluded.any((path) => VerifiedMountSession.below(target, path))) {
      continue;
    }
    if (!fields[3].split(',').contains('seclabel')) return null;
    seen.add(target);
  }
  // Nothing that could be read as an option or mangled on the way.
  final plain = RegExp(r'^/[A-Za-z0-9/._-]*$');
  final complete = seen.containsAll(required);
  return complete && seen.every(plain.hasMatch)
      ? (seen.toList()..sort())
      : null;
}

/// Null on success, otherwise a fixed reason. Never file names or tool output.
Future<String?> _relabel(StageContext ctx) async {
  final config = await ctx.commandRunner.run('cat', [
    '/mnt/etc/selinux/config',
  ], isMock: ctx.isMock);
  if (!config.started || config.exitCode != 0) return 'ayar okunamadı';
  final types = config.stdout
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.startsWith('SELINUXTYPE='))
      .map((line) => line.substring('SELINUXTYPE='.length))
      .toList();
  if (types.length != 1 || !_policyName.hasMatch(types.single)) {
    return 'SELINUXTYPE geçersiz';
  }
  final contexts = '/etc/selinux/${types.single}/contexts/files/file_contexts';
  if (!await ctx.runCmd(
    'test',
    ['-s', '/mnt$contexts'],
    ctx.log,
    isMock: ctx.isMock,
  )) {
    return 'etiket dosyası yok';
  }
  final mounts = await ctx.commandRunner.run(
    'chroot',
    ['/mnt', 'cat', '/proc/mounts'],
    isMock: ctx.isMock,
    timeout: const Duration(seconds: 30),
  );
  // Manual v2: every mounted target file system of the plan must be
  // labelled, except FAT and NTFS ones (no SELinux labels), which are
  // excluded like the ESP.
  final layout = ctx.approvedManualV2Plan == null
      ? null
      : ctx.manualV2Mounts?.layout;
  if (ctx.approvedManualV2Plan != null && layout == null) {
    return 'bağlama düzeni yok';
  }
  final excluded = [
    ..._excluded,
    if (layout != null)
      for (final m in layout.mounts)
        if (m.type == 'vfat' || m.type == 'ntfs3')
          if (!_excluded.contains(m.mountPoint)) m.mountPoint,
  ];
  final required = layout == null
      ? {...StandardStorageLayout.subvolumes.values, '/boot'}
      : {
          for (final m in layout.mounts)
            if (!excluded.any(
              (path) => VerifiedMountSession.below(m.mountPoint, path),
            ))
              m.mountPoint,
        };
  final roots = mounts.started && mounts.exitCode == 0
      ? _labelledTargetMounts(mounts.stdout, required, excluded)
      : null;
  if (roots == null) {
    return 'bağlı dosya sistemlerinin etiket desteği doğrulanamadı';
  }
  List<String> arguments({required bool dryRun}) => [
    '/mnt',
    'setfiles',
    if (dryRun) ...['-n', '-v'],
    '-F',
    '-T',
    '0',
    for (final path in excluded) ...['-e', path],
    contexts,
    // setfiles does not descend into other mounts, so each one is named.
    ...roots,
  ];
  const timeout = Duration(minutes: 10);
  final written = await ctx.commandRunner.run(
    'chroot',
    arguments(dryRun: false),
    isMock: ctx.isMock,
    timeout: timeout,
  );
  if (!written.started || written.exitCode != 0) {
    return 'setfiles çıkış kodu ${written.started ? written.exitCode : 'yok'}';
  }
  final check = await ctx.commandRunner.run(
    'chroot',
    arguments(dryRun: true),
    isMock: ctx.isMock,
    timeout: timeout,
  );
  if (!check.started || check.exitCode != 0) {
    return 'doğrulama çıkış kodu ${check.started ? check.exitCode : 'yok'}';
  }
  if (check.stdout.trim().isNotEmpty || check.stderr.trim().isNotEmpty) {
    final count = check.stdout.trim().isEmpty
        ? 0
        : check.stdout.trim().split('\n').length;
    return 'doğrulamada $count dosyanın etiketi farklı veya uyarı var';
  }
  // The live root may carry a marker of its own; it would cause the restart.
  for (final (command, args) in [
    ('rm', ['-f', _marker]),
    ('sh', ['-c', noAutorelabelCheck]),
  ]) {
    if (!await ctx.runCmd(command, args, ctx.log, isMock: ctx.isMock)) {
      return 'eski işaret silinemedi';
    }
  }
  return null;
}
