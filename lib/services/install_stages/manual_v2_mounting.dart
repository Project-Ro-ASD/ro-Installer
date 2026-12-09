import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_luks.dart';
import '../../models/manual_v2_mount_layout.dart';
import '../mount_session.dart';
import 'manual_v2_execution.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// Stage 4 of a manual v2 install: every mount of the allowlist generated
/// from the approved plan ([ManualV2MountLayout]), on the nodes the table
/// writer proved after the whole program (`--mounts`: final disk state,
/// start/size/diskseq, O_EXCL, the planned file system signature).
///
/// Btrfs root: its top level (subvolid=5) is mounted once to create the
/// layout's subvolumes (and set the `compression` property of those with
/// their own, Phase 2a / E), then unmounted (an ext4 or XFS root has none). Then
/// each mount in order (`/` first, shallower before deeper): the mount point is found or created by the
/// writer's `--mount-point` walker (never through a symlink; an existing one
/// must be empty), the session mounts only the exact allowlisted argv and
/// checks the kernel's record, and a fresh Linux file system's root gets its
/// mode. A kept ESP goes through the protected mount (read-only base,
/// writable EFI/fedora). Swap is never activated. The first failure stops.
/// Görev D review 1: the top level of a mounted directory holds nothing or
/// exactly an empty `lost+found` directory (not a link); `$1` is the mount
/// target. Hidden names count (`ls -A`); a name with a newline never matches.
/// Exit 0 when empty, else 1.
const manualV2KeptEmptyCheckScript = r'''
out=$(ls -A -- "$1") || exit 1
case "$out" in
  '') exit 0 ;;
  lost+found) ;;
  *) exit 1 ;;
esac
[ -d "$1/lost+found" ] && [ ! -L "$1/lost+found" ] || exit 1
inner=$(ls -A -- "$1/lost+found") || exit 1
[ -z "$inner" ]
''';

Future<StageResult> mountApprovedManualV2(StageContext ctx) async {
  final approved = ctx.approvedManualV2Plan;
  if (approved == null || !ctx.approvedStateMatches) {
    return StageResult.fail('Doğrulanmış elle bölümleme v2 planı gerekli.');
  }
  if (!ctx.manualV2Supported) {
    return StageResult.fail(
      'Elle bölümleme v2 bağlaması henüz desteklenmiyor.',
      code: 'UNSUPPORTED_MODE',
    );
  }
  final session = ctx.mountSession;
  final k = approved.steps.length;
  if (session == null || ctx.manualV2NextStep != k) {
    return StageResult.fail('Elle bölümleme v2 biçimlendirmesi tamamlanmadı.');
  }
  final ManualV2MountLayout layout;
  try {
    layout = ManualV2MountLayout.fromPlan(approved.plan);
  } on FormatException {
    return StageResult.fail(
      'Bu elle bölümleme düzeni henüz bağlanamıyor.',
      code: 'UNSUPPORTED_MODE',
    );
  }
  final (code, answer) = await manualV2Writer(
    ctx,
    approved,
    '--mounts',
    k,
    limit: 16384,
  );
  ManualV2BoundMounts bound;
  try {
    if (code != 0) throw const FormatException('Mount nodes refused');
    bound = ManualV2BoundMounts.bind(
      layout,
      approved.device.path,
      k,
      answer,
      reusesEspFedora: approved.reusesEspFedora,
    );
  } on Object {
    return StageResult.fail('Bağlanacak bölümler doğrulanamadı.');
  }
  // Phase 2a / F: each encrypted partition (the writer proved it carries a
  // LUKS header and nothing held it) is opened again; then the passphrase is
  // forgotten by the session. Its mapper is mounted instead of it.
  final encrypted = [
    for (final p in approved.plan.partitions)
      if (p.encrypt && layout.numbers.contains(p.number)) p,
  ];
  if (encrypted.isNotEmpty) {
    final mappers = <int, String>{};
    for (final row in encrypted) {
      final mm = await openManualV2Mapper(ctx, bound, row);
      if (mm == null) {
        await ctx.commandRunner.forgetKey();
        return StageResult.fail(
          'Şifreli bölüm ${row.number} açılamadı veya doğrulanamadı.',
        );
      }
      mappers[row.number] = mm;
    }
    if (!await ctx.commandRunner.forgetKey()) {
      ctx.log('HATA: Oturum şifreleme parolasını silemedi.');
      return StageResult.fail('Şifreleme parolası bellekten silinemedi.');
    }
    try {
      bound = bound.withMappers(mappers);
    } on FormatException {
      return StageResult.fail('Şifreli bölümler doğrulanamadı.');
    }
  }
  try {
    session.bindManualV2Layout(bound);
  } on Object {
    return StageResult.fail('Bağlanacak bölümler doğrulanamadı.');
  }
  ctx.manualV2Mounts = bound;

  Future<bool> run(String command, List<String> args) =>
      ctx.runCmd(command, args, ctx.log, isMock: ctx.isMock);
  Future<bool> mountPoint(String target, String mode) => run(
    '/usr/bin/python3',
    ['-I', manualV2PartitionWriter, '--mount-point', target, mode],
  );

  // Görev D review 1: a partition kept at /, /boot or /var was proven empty
  // at the ready gate; right after its read-write mount (before any mount
  // point, chmod or copy goes into it) it must still be (a desktop automount
  // or a user could have written to it since).
  Future<bool> stillEmpty(String target) => run('sh', [
    '-c',
    manualV2KeptEmptyCheckScript,
    'ro-installer-kept-empty',
    target,
  ]);

  if (!await run('mkdir', ['-p', '/mnt'])) {
    return StageResult.fail('Kök bölümün üst düzeyi bağlanamadı.');
  }
  // A Btrfs root gets its subvolumes first; an ext4 or XFS root is mounted
  // whole, as the first allowlist entry below.
  if (layout.subvolumes.isNotEmpty) {
    if (!await session.mount(bound.topLevelArgv)) {
      return StageResult.fail('Kök bölümün üst düzeyi bağlanamadı.');
    }
    if (layout.rootKept && !await stillEmpty('/mnt')) {
      ctx.log('HATA: Korunan kök bölüm artık boş değil.');
      return StageResult.fail('Korunan kök bölüm artık boş değil.');
    }
    for (final name in layout.subvolumes.keys) {
      if (!await run('btrfs', ['subvolume', 'create', '/mnt/$name'])) {
        return StageResult.fail('Btrfs alt birimi oluşturulamadı: $name');
      }
      // Phase 2a / E: Btrfs applies `compress=` per file system (the first
      // mount's wins), so a subvolume's own compression is its root
      // directory's `compression` property, inherited by every new file
      // (`none`: compression off, btrfs-progs >= 5.18 / kernel >= 5.14).
      final compress = layout.compression[name];
      if (compress != null &&
          !await run('btrfs', [
            'property',
            'set',
            '-t',
            'inode',
            '/mnt/$name',
            'compression',
            compress,
          ])) {
        return StageResult.fail(
          'Btrfs alt birimi sıkıştırması ayarlanamadı: $name',
        );
      }
    }
    if (!await session.unmount('/mnt')) {
      return StageResult.fail('Kök bölümün üst düzeyi ayrılamadı.');
    }
  }
  for (final m in layout.mounts) {
    if (m.protectedEsp) {
      if (!await mountPoint(VerifiedMountSession.espStageTarget, '0700') ||
          !await mountPoint(m.target, m.directoryMode)) {
        return StageResult.fail('EFI bağlama noktası hazırlanamadı.');
      }
      if (!await session.mountProtectedEsp()) {
        return StageResult.fail(
          session.espSpaceShort
              ? 'EFI bölümünde yer kalmadı.'
              : 'Korunan EFI güvenli bağlanamadı.',
        );
      }
      continue;
    }
    if (m.target != '/mnt' && !await mountPoint(m.target, m.directoryMode)) {
      return StageResult.fail(
        'Bağlama noktası güvenle hazırlanamadı: ${m.mountPoint}',
      );
    }
    if (!await session.mount(bound.argv(m))) {
      return StageResult.fail('Bağlanamadı: ${m.mountPoint}');
    }
    if (m.kept &&
        ManualPlanV2Rules.emptyProofMountPoints.contains(m.mountPoint) &&
        !await stillEmpty(m.target)) {
      ctx.log('HATA: Korunan ${m.mountPoint} bölümü artık boş değil.');
      return StageResult.fail(
        'Korunan ${m.mountPoint} bölümü artık boş değil.',
      );
    }
    final mode = m.rootMode;
    // The session runs with umask 077 and the copy does not always set the
    // mode of a mount's root (no live counterpart, or a live tmpfs).
    if (mode != null && !await run('chmod', [mode, m.target])) {
      return StageResult.fail('Bağlama kökünün izinleri ayarlanamadı.');
    }
  }
  ctx.log('Elle bölümleme v2: ${layout.mounts.length} bağlama doğrulandı.');
  return StageResult.ok('Elle bölümleme v2 bağlamaları tamamlandı.');
}

/// Phase 2a / F: opens the LUKS mapper of encrypted [row] on the partition
/// node the writer proved (keyed: the session supplies the passphrase), and
/// proves what it opened: `lsblk -nrs` (the mapper and what it sits on) must
/// be exactly `<X> crypt`, the writer's partition MAJ:MIN `part`, the target
/// disk's MAJ:MIN `disk`; `blkid -p` on the mapper must show exactly the
/// planned file system. Returns the mapper's MAJ:MIN, or null (a mapper that
/// was opened stays in [StageContext.openLuksMappers] for the cleanup).
Future<String?> openManualV2Mapper(
  StageContext ctx,
  ManualV2BoundMounts bound,
  ManualPlanV2Partition row,
) async {
  final n = row.number;
  final mapper = ManualV2Luks.mapperNode(n);
  final open = await ctx.commandRunner.runKeyed(
    ManualV2Luks.cryptsetup,
    ManualV2Luks.openArgs(bound.partitionNode(n), n),
    timeout: manualV2LuksTimeout,
  );
  if (!open.started || open.exitCode != 0) {
    ctx.log('HATA: Bölüm $n LUKS aygıtı açılamadı (çıkış ${open.exitCode}).');
    return null;
  }
  ctx.openLuksMappers.add(n);
  final chain = await ctx.commandRunner.run('lsblk', [
    '-nrs',
    '-o',
    'MAJ:MIN,TYPE',
    mapper,
  ]);
  final lines = chain.stdout
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  final mm = lines.isEmpty ? '' : lines.first.split(' ').first;
  if (!chain.started ||
      chain.exitCode != 0 ||
      lines.length != 3 ||
      !RegExp(r'^[0-9]+:[0-9]+$').hasMatch(mm) ||
      lines[0] != '$mm crypt' ||
      lines[1] != '${bound.partitionMajorMinor(n)} part' ||
      lines[2] != '${ctx.approvedManualV2Plan!.device.majorMinor} disk') {
    ctx.log('HATA: Bölüm $n LUKS aygıtı beklenen bölümün üstünde değil.');
    return null;
  }
  final type = await ctx.commandRunner.run('blkid', [
    '-p',
    '-o',
    'value',
    '-s',
    'TYPE',
    mapper,
  ], timeout: const Duration(seconds: 30));
  if (!type.started ||
      type.exitCode != 0 ||
      type.stdout.trim() != row.fileSystem) {
    ctx.log('HATA: Bölüm $n şifreli aygıtında planlanan dosya sistemi yok.');
    return null;
  }
  return mm;
}
