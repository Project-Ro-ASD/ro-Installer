import 'dart:convert';
import '../command_runner.dart';
import '../copy_progress.dart';

import 'rsync_error_digest.dart';
import 'selinux_relabel.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// AŞAMA 5: Dosya Kopyalama (File Copy / Rsync)
///
/// Live işletim sisteminin kök dosya sistemini hedef diske kopyalar:
/// - Sanal dosya sistemlerini (tmpfs, proc, sys vb.) dışlar
/// - Yabancı mount'ları dışlar; belirsiz sistem mount'larında durur
/// - Prepared-root /boot/efi dizinini xattr'sız, zorunlu kontrolle kopyalar
class FileCopyStage {
  const FileCopyStage();

  static List<String> mainCopyArguments(
    List<String> dynamicExcludes, {
    bool dryRun = false,
    bool skipSelinuxLabels = false,
  }) => [
    '-aAX',
    '--numeric-ids',
    if (dryRun) ...['--dry-run', '--stats'] else '--info=progress2,stats2',
    '--no-human-readable',
    if (skipSelinuxLabels) ...selinuxLabelFilters,
    '--exclude=/dev/*',
    '--exclude=/proc/*',
    '--exclude=/sys/*',
    '--exclude=/tmp/*',
    '--exclude=/run/*',
    '--exclude=/mnt/*',
    '--exclude=/media/*',
    '--exclude=/lost+found',
    '--exclude=/.cache/*',
    '--exclude=/etc/machine-id',
    '--exclude=/var/lib/dbus/machine-id',
    '--exclude=/etc/hostname',
    '--exclude=/etc/kernel/cmdline',
    '--exclude=/home/*/.cache/*',
    '--exclude=/home/liveuser',
    '--exclude=/root/.cache/*',
    '--exclude=/var/cache/dnf/*',
    '--exclude=/var/cache/PackageKit/*',
    '--exclude=/var/tmp/*',
    '--exclude=/var/log/audit/*',
    '--exclude=/boot/loader/entries/*',
    '--exclude=/boot/grub2/grubenv',
    // The live image's own rescue pair; stage 7 makes the target's.
    '--exclude=/boot/vmlinuz-0-rescue-*',
    '--exclude=/boot/initramfs-0-rescue-*',
    ...dynamicExcludes,
    '/', // Kaynak: Çalışan Live Kök
    '/mnt/', // Hedef
  ];

  /// Phase 2a / XFS kopya: the manual v2 copy neither copies nor removes
  /// `security.selinux`. On an XFS root (VM u3) rsync tried to remove the
  /// label of the target's top directory (the live `/` lists none) and the
  /// kernel refuses that always (`fremovexattr … Permission denied`, exit 23).
  /// The forced relabel (stage 9) writes every label the copy would have
  /// brought; the few directories it cannot reach get the source label from
  /// [labelUnreachableDirectories]. Any `x` rule replaces rsync's own name
  /// filter (a root copy skips `system.*`), so that rule is restated.
  static const selinuxLabelFilters = [
    '--filter=-x system.*',
    '--filter=-x security.selinux',
  ];

  /// The relabel's own excludes the copy can write into ([relabelExcluded]
  /// minus the ESP, which the main copy never enters): stage 6 mounts kernel
  /// views and a tmpfs over them, so setfiles never sees these directories.
  static final relabelUnreachable = [
    for (final path in relabelExcluded)
      if (path != '/boot/efi') path,
  ];

  /// Read-only inventory of what [mainCopyArguments] puts on /boot.
  static const bootInventoryArguments = [
    '-aAX',
    '--numeric-ids',
    '--dry-run',
    '--stats',
    '--no-human-readable',
    '--exclude=/efi/*',
    '--exclude=/loader/entries/*',
    '--exclude=/grub2/grubenv',
    '--exclude=/vmlinuz-0-rescue-*',
    '--exclude=/initramfs-0-rescue-*',
    '/boot/',
    '/mnt/boot/',
  ];

  Future<StageResult> execute(StageContext ctx) async {
    if (ctx.reusesEsp &&
        (!ctx.approvedStateMatches ||
            !await ctx.mountSession!.verifyProtectedEsp())) {
      return StageResult.fail('Korumalı EFI mount doğrulanamadı.');
    }
    ctx.log('════════════════════════════════════════════');
    ctx.log('[AŞAMA 5] Dosya Kopyalama Başlatılıyor');
    ctx.log('════════════════════════════════════════════');

    // ── Dinamik dışlama listesi oluştur ──
    ctx.progress(
      0.4,
      'stage_progress_copy_scan_mounts',
      'Dinamik bağlama noktaları ve xattr desteği taranıyor...',
    );

    // The prepared KIWI root includes /boot and its EFI payload. Mounts
    // outside that root are not additional installation sources.
    final dynamicExcludes = await inspectSource(ctx);
    if (dynamicExcludes == null) {
      return StageResult.fail(
        'Kaynak bağlama topolojisi doğrulanamadı; kopyalama durduruldu.',
      );
    }
    for (final path in requiredFiles) {
      if (!await _hasFile(ctx, path)) {
        return StageResult.fail('Zorunlu kaynak dosyası okunamadı: $path');
      }
    }

    // ── Ana rsync kopyalama ──
    ctx.progress(
      0.41,
      'stage_progress_copy_live_root',
      'Live İşletim Sistemi kök dosya hedef diske aktarılıyor...',
    );
    ctx.progress(
      0.42,
      'stage_progress_copy_rsync_duration',
      'Bu işlem disk hızına bağlı olarak 5-15 dakika sürebilir. (Rsync Çalışıyor...)',
    );

    // Manual v2: kept data mounts (/home, custom paths, a read-only kept
    // NTFS) are never written by the copy; their content stays as it was.
    final manualV2 = ctx.approvedManualV2Plan != null;
    final rsyncArgs = mainCopyArguments([
      ...dynamicExcludes,
      for (final path
          in ctx.manualV2Target?.copyExcludedMountPoints ??
              const <String>[]) ...[
        '--exclude=${_escapePattern(path)}/*',
        '--exclude=${_escapePattern(path)}',
      ],
    ], skipSelinuxLabels: manualV2);

    // rsync exit 24 = "some source files vanished" (the live session deletes
    // temp files while copying). Re-run the same rsync; only a final exit 0
    // counts as a complete copy.
    if (!await _copy(ctx, 'copy.main', rsyncArgs, vanishedRetries: 2)) {
      return StageResult.fail(
        'Ana dosya aktarımı başarısız; eksik veya kısmi kopya kabul edilmedi.',
      );
    }
    if (manualV2) {
      for (final dir in labelUnreachableDirectories(rsyncArgs)) {
        if (!await _runChecked(ctx, 'chcon', [
          '--reference=$dir',
          '/mnt$dir',
        ])) {
          return StageResult.fail('SELinux etiketi kopyalanamadı: $dir');
        }
      }
    }
    for (final path in requiredFiles.where(
      (p) => !p.startsWith('/boot/efi/'),
    )) {
      if (!await _hasFile(ctx, '/mnt$path')) {
        return StageResult.fail('Zorunlu hedef dosyası eksik: $path');
      }
    }

    // Only the prepared EFI directory is a secondary source. In particular,
    // arbitrary FAT/NTFS/removable mounts must never be imported here.
    final dir = ctx.reusesEsp ? '/boot/efi/EFI/fedora' : '/boot/efi';
    ctx.progress(
      -1.0,
      'stage_progress_copy_extra_dir',
      "$dir ayrıca kopyalanıyor (xattr'sız)...",
      {'dir': dir},
    );
    if (!await _runChecked(ctx, 'mkdir', ['-p', '/mnt$dir'])) {
      return StageResult.fail('EFI hedef dizini oluşturulamadı: $dir');
    }
    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI kopyasından önce koruma değişti.');
    }
    if (!await _copy(ctx, 'copy.efi', [
      '-aA',
      '--numeric-ids',
      '--no-xattrs',
      '--info=progress2,stats2',
      '--no-human-readable',
      '$dir/',
      '/mnt$dir/',
    ])) {
      return StageResult.fail('EFI dosya aktarımı başarısız: $dir');
    }
    for (final path in requiredFiles.where((p) => p.startsWith('/boot/efi/'))) {
      if (!await _hasFile(ctx, '/mnt$path')) {
        return StageResult.fail('Zorunlu EFI hedef dosyası eksik: $path');
      }
    }

    ctx.log('[AŞAMA 5] Dosya kopyalama tamamlandı.');
    return StageResult.ok(
      ctx.t('stage_result_copy_done', 'Dosya kopyalama tamamlandı.'),
    );
  }

  /// The [relabelUnreachable] directories the main copy [args] wrote
  /// (excluded only below, not entirely: not a live mount). Without
  /// [selinuxLabelFilters] rsync gave them the live label; `chcon --reference`
  /// does the same, and nothing relabels them later.
  static List<String> labelUnreachableDirectories(List<String> args) => [
    for (final dir in relabelUnreachable)
      if (!args.contains('--exclude=$dir')) dir,
  ];

  static const requiredFiles = [
    '/usr/lib/os-release',
    '/usr/lib/systemd/systemd',
    '/boot/efi/EFI/fedora/shimx64.efi',
    '/boot/efi/EFI/fedora/grubx64.efi',
  ];

  Future<bool> _hasFile(StageContext ctx, String path) async {
    try {
      for (final flag in ['-f', '-s']) {
        final result = await ctx.commandRunner.run('test', [
          flag,
          path,
        ], isMock: ctx.isMock);
        if (!result.started || result.exitCode != 0) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _copy(
    StageContext ctx,
    String operation,
    List<String> args, {
    int vanishedRetries = 0,
  }) async {
    final observer = ctx.observation;
    // One parser for every attempt: it drops smaller byte counts, so a retry
    // (which restarts at 0) can never report progress going backwards.
    final parser = RsyncProgressParser(
      operation == 'copy.main' ? 'main' : 'efi',
    );
    void sample(String line) {
      if (ctx.onCopyProgress == null) return;
      try {
        final value = parser.add(line);
        if (value != null) ctx.onCopyProgress!(value);
      } catch (_) {
        /* Measurement cannot alter rsync or cleanup. */
      }
    }

    Future<bool> action() async {
      for (var attempt = 0; ; attempt++) {
        final errors = RsyncErrorDigest(maxLines: rsyncErrorLines);
        final code = await _rsyncExitCode(ctx, args, sample, errors);
        final outcome = code == null
            ? 'rsync başlatılamadı'
            : 'rsync çıkış kodu $code';
        ctx.log('$operation (deneme ${attempt + 1}): $outcome');
        if (code != 24 || attempt >= vanishedRetries) {
          if (code != 0) {
            // rsync's own error lines (redacted) name the cause of exit 23
            // etc.; they precede the summary so the reason keeps them.
            if (code != null) {
              for (final line in errors.lines()) {
                ctx.log('HATA: $line');
              }
            }
            ctx.log('HATA: $operation başarısız; son durum: $outcome');
          }
          return code == 0;
        }
        ctx.log(
          'UYARI: Kopyalama sırasında kaynak dosyalar silindi; '
          'aktarım tekrarlanıyor (${attempt + 1}/$vanishedRetries).',
        );
      }
    }

    if (observer == null) return action();
    return observer.span(operation, action, success: (ok) => ok);
  }

  /// At most this many distinct rsync error lines reach the failure reason;
  /// with the count line, the summary and the stage message that is
  /// `InstallService.failureReasonLines`.
  static const rsyncErrorLines = 7;

  /// Exit code of one rsync run, or null when it could not be started.
  /// Raw filenames/stderr can contain secrets, so output only reaches the
  /// anchored progress parser and the redacting [errors] digest.
  Future<int?> _rsyncExitCode(
    StageContext ctx,
    List<String> args,
    void Function(String) onOutput,
    RsyncErrorDigest errors,
  ) async {
    try {
      final result = await ctx.commandRunner.run(
        'rsync',
        args,
        isMock: ctx.isMock,
        onLog: (event) {
          onOutput(event.displayMessage);
          if (event.type == CommandLogType.stdout ||
              event.type == CommandLogType.stderr) {
            try {
              errors.add(event.message);
            } catch (_) {
              /* Diagnostics cannot alter the copy. */
            }
          }
        },
      );
      return result.started ? result.exitCode : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _runChecked(
    StageContext ctx,
    String cmd,
    List<String> args,
  ) async {
    try {
      // Raw filenames/stderr can contain secrets. Report only the fixed
      // operation failure above; do not introduce another raw-output channel.
      return await ctx.runCmd(cmd, args, (_) {}, isMock: ctx.isMock);
    } catch (_) {
      return false;
    }
  }

  Future<List<String>?> inspectSource(StageContext ctx) async {
    final excluded = <String>{'/boot/efi'};
    if (!ctx.isMock) {
      try {
        final result = await ctx.commandRunner.run('findmnt', [
          '--json',
          '--list',
          '--output',
          'TARGET,FSTYPE',
        ]);
        if (!result.started || result.exitCode != 0) return null;
        final data = jsonDecode(result.stdout);
        if (data is! Map || data['filesystems'] is! List) return null;
        final mounts = data['filesystems'] as List;
        final seen = <String>{};
        var hasRoot = false;
        for (final mount in mounts) {
          if (mount is! Map) return null;
          final target = mount['target'];
          final type = mount['fstype'];
          if (target is! String ||
              type is! String ||
              !_validPath(target) ||
              !RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(type) ||
              !seen.add(target) ||
              mount.containsKey('children')) {
            return null;
          }
          if (target == '/') {
            if (!const {
              'overlay',
              'btrfs',
              'ext4',
              'xfs',
              'erofs',
              'squashfs',
            }.contains(type)) {
              return null;
            }
            hasRoot = true;
            continue;
          }
          if (requiredFiles.any((path) => _within(path, target))) return null;
          if (_within(target, '/mnt')) {
            continue; // Already excluded, recursively.
          }
          if (!_virtualFilesystems.contains(type) &&
              _systemDirectories.any((dir) => _within(target, dir))) {
            // A mounted /boot, /usr, etc. could hide required prepared files.
            // Without source provenance, neither copy it nor silently omit it.
            return null;
          }
          if (_within(target, '/boot')) return null;
          excluded.add(target);
        }
        if (!hasRoot) return null;
      } catch (_) {
        return null; // No raw findmnt output or exception text in user errors.
      }
    }
    return [
      for (final path in excluded) ...[
        '--exclude=${_escapePattern(path)}/*',
        '--exclude=${_escapePattern(path)}',
      ],
    ];
  }

  static const _systemDirectories = {
    '/boot',
    '/usr',
    '/etc',
    '/var',
    '/opt',
    '/home',
    '/root',
    '/bin',
    '/sbin',
    '/lib',
    '/lib64',
  };
  static const _virtualFilesystems = {
    'tmpfs',
    'devtmpfs',
    'proc',
    'sysfs',
    'cgroup',
    'cgroup2',
    'pstore',
    'efivarfs',
    'devpts',
    'mqueue',
    'hugetlbfs',
    'securityfs',
    'debugfs',
    'tracefs',
    'configfs',
    'fusectl',
    'selinuxfs',
    'bpf',
    'rpc_pipefs',
    'autofs',
  };

  static bool _within(String path, String parent) =>
      path == parent || path.startsWith('$parent/');

  static bool _validPath(String path) =>
      path == '/' ||
      (path.startsWith('/') &&
          !RegExp(r'[\x00-\x1f\x7f]').hasMatch(path) &&
          path
              .substring(1)
              .split('/')
              .every((p) => p.isNotEmpty && p != '.' && p != '..'));

  static String _escapePattern(String path) =>
      path.replaceAllMapped(RegExp(r'[\\*?\[\]]'), (match) => '\\${match[0]}');
}
