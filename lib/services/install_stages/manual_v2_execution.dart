import 'dart:convert';

import '../../models/approved_manual_v2_plan.dart';
import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_luks.dart';
import '../../models/manual_v2_mount_layout.dart';
import '../target_system_settings.dart';
import '../helper_protocol.dart';
import '../storage_topology_guard.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// The one switch for the whole manual v2 install path. Every stage exists:
/// the table writer and file systems (Task 4), mounting (Task 5), fstab,
/// finalization, relabel, bootloader, validation and handoff (Tasks 6-7) and
/// the final-review fixes; none of it has run on a real machine yet. While the
/// switch is off every v2 install fails closed before its first write
/// (InstallService, and again here before the mutation gate); tests exercise
/// the path through [StageContext.manualV2Supported].
///
/// It is a compile-time define (G7, user decision): off by default; a VM test
/// build turns it on with `--dart-define=RO_MANUAL_V2=true` for the app and
/// `-DRO_MANUAL_V2=true` for the privileged backend (which runs the install),
/// e.g. `RO_INSTALLER_ENABLE_MANUAL_V2=1 scripts/01-build-rpm.sh`. After the VM
/// campaign passes, the default becomes true.
const manualV2MountingImplemented = bool.fromEnvironment('RO_MANUAL_V2');

/// The manual v2 table writer (one table step, or one file-system step's
/// node, per call; linux/ro_installer_partition.py).
const manualV2PartitionWriter = '/usr/libexec/ro_installer_partition.py';
const _gptWorker = '/usr/libexec/ro_installer_gpt.py';
const _ntfsWorker = '/usr/libexec/ro_installer_ntfs.py';
const _linuxfsWorker = '/usr/libexec/ro_installer_linuxfs.py';

/// A node proof (read only). A table step has no timeout (Task 4b F4): its
/// sfdisk/wipefs write the disk and the session runs it as a protected write
/// that is never killed half way, like the resize CLIs.
const manualV2NodeTimeout = Duration(minutes: 2);
const manualV2MkfsTimeout = Duration(minutes: 30);

/// Refusals the shrink and grow CLIs raise before their write (nothing on the
/// file system changed); anything else may follow one.
const _ntfsBeforeWrite = {
  'hibernated',
  'dirty',
  'unreadable',
  'changed',
  'trial_failed',
};
const _linuxBeforeWrite = {
  'dirty',
  'unreadable',
  'multi_device',
  'busy_fs',
  'changed',
  'trial_failed',
};
final _node = RegExp(r'^/dev/[A-Za-z0-9_-]{1,128}$');

/// Tools each mkfs step needs (none: wipefs only).
const manualV2MkfsTools = {
  'btrfs': 'mkfs.btrfs',
  'ext4': 'mkfs.ext4',
  'xfs': 'mkfs.xfs',
  'vfat': 'mkfs.fat',
  'swap': 'mkswap',
};

/// The one mkfs argv for a created or formatted row on its verified [node]:
/// a closed whitelist per file system; the label (already canonical in the
/// plan) is re-validated and passed as its own argument, never through a
/// shell. Null for `none` (no file system). Throws on anything else.
///
/// Phase 2a / F: an encrypted row's file system goes on its own LUKS mapper,
/// `/dev/mapper/ro-luks-<number>`, and nowhere else; a plain row never on a
/// mapper.
List<String>? manualV2MkfsCommand(ManualPlanV2Partition row, String node) {
  if (row.operation != ManualV2Kind.create &&
      row.operation != ManualV2Kind.format) {
    throw const FormatException('Only created or formatted rows get mkfs');
  }
  if (row.encrypt
      ? node != ManualV2Luks.mapperNode(row.number)
      : !_node.hasMatch(node)) {
    throw const FormatException('Invalid node');
  }
  final fs = row.fileSystem;
  final label = row.source.label;
  if (label != null && canonicalLabel(label, fs) != label) {
    throw const FormatException('Label is not canonical');
  }
  final percent = row.source.reservedPercent;
  if ((fs == 'ext4') != (percent != null) ||
      percent != null && (percent < 0 || percent > 50)) {
    throw const FormatException('Invalid reserved percentage');
  }
  return switch (fs) {
    'btrfs' => [
      'mkfs.btrfs',
      '-f',
      if (label != null) ...['-L', label],
      node,
    ],
    'ext4' => [
      'mkfs.ext4',
      '-F',
      '-m',
      '$percent',
      if (label != null) ...['-L', label],
      node,
    ],
    'xfs' => [
      'mkfs.xfs',
      '-f',
      if (label != null) ...['-L', label],
      node,
    ],
    'vfat' => [
      'mkfs.fat',
      '-F',
      '32',
      if (label != null) ...['-n', label],
      node,
    ],
    'swap' => [
      'mkswap',
      if (label != null) ...['-L', label],
      node,
    ],
    'none' => null,
    _ => throw const FormatException('File system outside the whitelist'),
  };
}

/// One call of the table writer: (exit status, its one-line answer or null).
Future<(int, Map<String, dynamic>?)> manualV2Writer(
  StageContext ctx,
  ApprovedManualV2Plan approved,
  String mode,
  int step, {
  int limit = 1024,
}) async {
  final result = await ctx.commandRunner.run(
    '/usr/bin/python3',
    [
      '-I',
      manualV2PartitionWriter,
      mode,
      '$step',
      approved.device.path,
      jsonEncode(approved.device.json),
    ],
    stdinText: jsonEncode(approved.json),
    isMock: ctx.isMock,
    timeout: mode == '--table' ? null : manualV2NodeTimeout,
  );
  if (!result.started) return (-1, null);
  try {
    return (
      result.exitCode,
      decodeProtocolObject(result.stdout.trim(), limit: limit),
    );
  } catch (_) {
    return (result.exitCode, null);
  }
}

/// The kernel node of file-system step [step]'s slot, after the writer proved
/// the disk is exactly in the state before that step; null otherwise.
Future<String?> _verifiedNode(
  StageContext ctx,
  ApprovedManualV2Plan approved,
  int step,
) async {
  final (code, answer) = await manualV2Writer(ctx, approved, '--node', step);
  final disk = approved.device.path;
  final node = answer?['node'];
  if (code != 0 ||
      answer == null ||
      !exactFields(answer, {'step', 'node'}) ||
      answer['step'] != step ||
      node is! String ||
      !_node.hasMatch(node) ||
      !node.startsWith(disk) ||
      node == disk) {
    return null;
  }
  return node;
}

/// Read only, before the mutation gate: the disk is still the approved one
/// (every owned slot, or the whole table, `before`; the same preservation
/// fingerprint).
Future<bool> _stillApproved(
  StageContext ctx,
  ApprovedManualV2Plan approved,
) async {
  final result = await ctx.commandRunner.run(
    '/usr/bin/python3',
    [
      '-I',
      _gptWorker,
      '--probe-v2',
      approved.device.path,
      jsonEncode(approved.device.json),
      '--owned',
      jsonEncode(approved.approval['proofSpec']),
    ],
    isMock: ctx.isMock,
    timeout: const Duration(seconds: 30),
  );
  if (!result.started || result.exitCode != 0) return false;
  try {
    final proof = decodeProtocolObject(
      result.stdout.trim(),
      limit: ManualPlanV2Rules.maxProofJson,
    );
    if (approved.plan.newTable) return proof['state'] == 'before';
    final slots = proof['slots'];
    return proof['preservationFingerprint'] ==
            approved.approval['preservationFingerprint'] &&
        slots is List &&
        slots.length ==
            ((approved.approval['proofSpec'] as Map)['slots'] as List).length &&
        slots.every((s) => s is Map && s['state'] == 'before');
  } catch (_) {
    return false;
  }
}

/// Stage 2 of a manual v2 install: every step of the approved program up to
/// the first mkfs (deletes, shrinks, the table change, grows, creates), in
/// order, each proven by the writer before and after. The first failure stops
/// the program; nothing after it runs.
Future<StageResult> partitionApprovedManualV2(StageContext ctx) async {
  final approved = ctx.approvedManualV2Plan;
  if (approved == null || !ctx.approvedStateMatches) {
    return StageResult.fail('Doğrulanmış elle bölümleme v2 planı gerekli.');
  }
  if (!ctx.manualV2Supported) {
    return StageResult.fail(
      'Elle bölümleme v2 kurulumu henüz desteklenmiyor (bağlama, fstab ve '
      'doğrulama hazır değil); disk değiştirilmedi.',
      code: 'UNSUPPORTED_MODE',
    );
  }
  // Phase 2a / F: encrypted rows only behind the LUKS build gate.
  if (!ctx.manualV2LuksSupported &&
      approved.plan.partitions.any((p) => p.encrypt)) {
    return StageResult.fail(
      'Şifreli bölümler bu sürümde açık değil; disk değiştirilmedi.',
      code: 'UNSUPPORTED_MODE',
    );
  }
  // A layout stage 4 cannot mount (a mount point below a read-only mount) is
  // refused here, before the first write.
  try {
    ManualV2MountLayout.fromPlan(approved.plan);
  } on FormatException {
    return StageResult.fail(
      'Bu elle bölümleme düzeni bağlanamıyor; disk değiştirilmedi.',
      code: 'UNSUPPORTED_MODE',
    );
  }
  final tools = {
    'sfdisk',
    'wipefs',
    'partprobe',
    'udevadm',
    for (final s in approved.steps)
      if (s.kind == 'format' && manualV2MkfsTools.containsKey(s.fileSystem))
        manualV2MkfsTools[s.fileSystem]!,
    // Phase 2a / F: cryptsetup here, and systemd-cryptsetup, which the
    // installed system (a copy of this one) needs to ask for the passphrase.
    if (approved.plan.partitions.any((p) => p.encrypt)) ...[
      ManualV2Luks.cryptsetup,
      ManualV2Luks.systemdCryptsetup,
    ],
  }.toList()..sort();
  if (!ctx.isMock) {
    final available = await ctx.commandRunner.run('sh', [
      '-c',
      'for tool in "\$@"; do command -v "\$tool" >/dev/null 2>&1 || exit 1; done',
      'ro-installer-tools',
      ...tools,
    ]);
    if (!available.started || available.exitCode != 0) {
      return StageResult.fail('Bölümleme araçları eksik; disk değiştirilmedi.');
    }
  }
  // Phase 2a / F review 1: the passphrase was typed in the live layout; the
  // target's console (initramfs and the first boot) must type the same.
  if (approved.plan.partitions.any((p) => p.encrypt)) {
    final keyboard = await readLuksKeyboard(ctx);
    if (keyboard == null) {
      ctx.log(
        'HATA: Klavye düzeni bir konsol düzenine eşlenemedi; açılışta parola '
        'aynı tuşlarla yazılamayabilir. Şifreleme reddedildi.',
      );
      return StageResult.fail(
        'Klavye düzeni açılış konsoluna eşlenemedi; şifreleme yapılmadı, '
        'disk değiştirilmedi.',
        code: 'UNSUPPORTED_MODE',
      );
    }
    ctx.luksKeyboard = keyboard;
  }
  // LVM, RAID (md, IMSM, DDF), LUKS, multipath or nested devices anywhere on
  // the disk: the lsblk guard of the full-disk and free-space paths (Task 4b
  // F1; the helper's admission refuses members it can see on its own).
  var topology = unsupportedStorageTopologyFromState(ctx.state);
  if (!topology.hasBlockers && !ctx.isMock) {
    topology = await detectUnsupportedStorageTopologyOnDisk(
      ctx.commandRunner,
      approved.device.path,
    );
  }
  if (topology.inspectionFailed) {
    return StageResult.fail(
      'Disk topolojisi doğrulanamadı; disk değiştirilmedi: '
      '${topology.inspectionError}',
    );
  }
  if (topology.hasBlockers) {
    return StageResult.fail(unsupportedStorageTopologyMessage(topology));
  }
  if (!await _stillApproved(ctx, approved)) {
    return StageResult.fail('Disk onaydan sonra değişti; disk değiştirilmedi.');
  }
  await ctx.beforeFirstMutation?.call();
  if (!ctx.approvedStateMatches) {
    return StageResult.fail('Elle bölümleme onayı değişti.');
  }
  var k = 0;
  for (; k < approved.steps.length; k++) {
    final step = approved.steps[k];
    if (step.kind == 'format') break;
    final failure = step.writesTable
        ? await _tableStep(ctx, approved, k)
        : await _resizeStep(ctx, approved, k, step);
    if (failure != null) {
      ctx.log(
        'Elle bölümleme v2: adım ${k + 1}/${approved.steps.length} '
        '(${step.kind}) başarısız; sonraki adımlar çalıştırılmadı.',
      );
      return failure;
    }
    ctx.log(
      'Elle bölümleme v2: adım ${k + 1}/${approved.steps.length} '
      '(${step.kind}) doğrulandı.',
    );
  }
  ctx.manualV2NextStep = k;
  return StageResult.ok('Elle bölümleme v2 bölüm tablosu doğrulandı.');
}

Future<StageResult?> _tableStep(
  StageContext ctx,
  ApprovedManualV2Plan approved,
  int k,
) async {
  final (code, answer) = await manualV2Writer(ctx, approved, '--table', k);
  if (code == 0 &&
      answer != null &&
      exactFields(answer, {'step', 'state'}) &&
      answer['step'] == k &&
      answer['state'] == 'after') {
    return null;
  }
  if (code == 3 &&
      answer != null &&
      exactFields(answer, {'step', 'refusal'}) &&
      answer['step'] == k &&
      answer['refusal'] == 'unchanged') {
    return StageResult.fail(
      k == 0
          ? 'Bölüm tablosu değiştirilmedi.'
          : 'Bölüm tablosu ${k + 1}. adımda durdu; bu adım yazılmadı, '
                'önceki adımlar yazıldı.',
    );
  }
  return StageResult.fail(
    'Bölüm tablosunun ${k + 1}. adımı doğrulanamadı; tablo bu adımda '
    'değişmiş olabilir.',
  );
}

/// A shrink or grow of one file system, by its own never-killed CLI (the
/// session guards both as file-system writes: no timeout, no kill).
Future<StageResult?> _resizeStep(
  StageContext ctx,
  ApprovedManualV2Plan approved,
  int k,
  ManualV2Step step,
) async {
  final shrink = step.kind == 'shrink';
  final ntfs = step.fileSystem == 'ntfs';
  // Phase 2a / u5: the failure reason names its cause by a fixed token (a
  // CLI refusal is already reduced to [a-z_]{1,32}), so a VM record shows
  // which check stopped the resize.
  StageResult unchanged(String detail, String cause) {
    ctx.log(
      'Bölüm ${step.number} ${shrink ? 'küçültülmedi' : 'büyütülmedi'}: $detail',
    );
    return StageResult.fail(
      shrink
          ? 'Bölüm ${step.number} küçültülmedi ($cause); dosya sistemi '
                'değiştirilmedi.'
          : 'Bölüm ${step.number} büyütülmedi ($cause); dosya sistemi '
                'değiştirilmedi, bölüm tablosunda büyümüş durumda.',
      code: shrink ? 'SHRINK_REFUSED' : null,
    );
  }

  StageResult incomplete(String detail, String cause) {
    ctx.log(
      'Bölüm ${step.number} yeniden boyutlandırması tamamlanmadı: $detail',
    );
    return StageResult.fail(
      shrink
          ? 'Bölüm ${step.number} dosya sistemi küçültülmüş olabilir ($cause); '
                'tablo girdisi değiştirilmedi.'
          : 'Bölüm ${step.number} dosya sistemi büyütmesi yarım kalmış olabilir '
                '($cause).',
      code: shrink ? 'SHRINK_INCOMPLETE' : null,
    );
  }

  final node = await _verifiedNode(ctx, approved, k);
  if (node == null) return unchanged('bölüm aygıtı doğrulanamadı', 'node');
  final args = [
    '-I',
    ntfs ? _ntfsWorker : _linuxfsWorker,
    shrink ? '--shrink' : '--grow',
    if (!ntfs) step.fileSystem!,
    node,
    if (shrink) ...[
      '${step.targetBytes}',
      step.inspectionFingerprint!,
    ] else
      '${step.oldBytes}',
  ];
  // null: the CLI never started; {}: its answer is lost or unreadable.
  Future<Map<String, dynamic>?> action() async {
    final result = await ctx.commandRunner.run(
      '/usr/bin/python3',
      args,
      isMock: ctx.isMock,
      // No timeout: a running resize must never be stopped half way.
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
  final value = observation == null || !shrink
      ? await action()
      : await observation.span(
          ntfs ? 'partition.ntfsShrink' : 'partition.linuxShrink',
          action,
          success: (v) =>
              v != null && v.isNotEmpty && !v.containsKey('refusal'),
        );
  if (value == null) return unchanged('araç başlatılamadı', 'not_started');
  if (value.isEmpty) return incomplete('aracın yanıtı alınamadı', 'no_answer');
  if (exactFields(value, {'refusal'})) {
    final reason = value['refusal'];
    final safe = reason is String && RegExp(r'^[a-z_]{1,32}$').hasMatch(reason)
        ? reason
        : '?';
    return (ntfs ? _ntfsBeforeWrite : _linuxBeforeWrite).contains(reason)
        ? unchanged('reddedildi ($safe)', safe)
        : incomplete('reddedildi ($safe)', safe);
  }
  final volume = value['volumeBytes'];
  final sector = approved.logicalSectorBytes;
  final row = approved.row(step.number!);
  final partition = (row.endSector - row.startSector + 1) * sector;
  if (!exactFields(value, {'resized', 'volumeBytes'}) ||
      value['resized'] != true ||
      volume is! int ||
      volume <= 0 ||
      // The volume fits the partition the step leaves; the CLI's own
      // post-check proved the shrink or the growth.
      volume > partition) {
    return incomplete('beklenmeyen sonuç', 'unexpected');
  }
  ctx.log(
    'Bölüm ${step.number} dosya sistemi ${shrink ? 'küçültüldü' : 'büyütüldü'}: '
    '$volume bayt.',
  );
  return null;
}

/// Stage 3 of a manual v2 install: one wipefs and (unless `none`) one
/// whitelisted mkfs per created or formatted slot, each on the node the
/// writer resolved after proving the table (preservation fingerprint and
/// every owned slot `after`).
Future<StageResult> formatApprovedManualV2(StageContext ctx) async {
  final approved = ctx.approvedManualV2Plan;
  final first = ctx.manualV2NextStep;
  if (approved == null ||
      !ctx.approvedStateMatches ||
      first == null ||
      first > approved.steps.length ||
      approved.steps.sublist(first).any((s) => s.kind != 'format')) {
    return StageResult.fail('Elle bölümleme v2 tablosu tamamlanmadı.');
  }
  for (var k = first; k < approved.steps.length; k++) {
    final step = approved.steps[k];
    final row = approved.row(step.number!);
    final node = await _verifiedNode(ctx, approved, k);
    if (node == null) {
      return StageResult.fail(
        'Bölüm ${step.number} biçimlendirilmeden önce doğrulanamadı.',
      );
    }
    final List<String>? mkfs;
    try {
      mkfs = manualV2MkfsCommand(
        row,
        row.encrypt ? ManualV2Luks.mapperNode(row.number) : node,
      );
    } on FormatException {
      return StageResult.fail('Bölüm ${step.number} için mkfs komutu yok.');
    }
    final wipe = await ctx.commandRunner.run(
      'wipefs',
      ['-a', node],
      isMock: ctx.isMock,
      timeout: const Duration(seconds: 60),
    );
    if (!wipe.started || wipe.exitCode != 0) {
      return StageResult.fail('Bölüm ${step.number} imzaları silinemedi.');
    }
    if (row.encrypt) {
      final failure = await _encryptAndFormat(ctx, approved, k, row, node);
      if (failure != null) return failure;
    } else if (mkfs != null) {
      // Task 4b F5: proven again right before mkfs (table state, the node's
      // start, size and disk sequence on an O_EXCL descriptor). The mkfs
      // tools open their target exclusively themselves and run through the
      // session, so they cannot be handed a held descriptor
      // (/proc/self/fd/N): an exclusive one we kept would make their open
      // fail, and the session passes no descriptors to its commands.
      if (await _verifiedNode(ctx, approved, k) != node) {
        return StageResult.fail(
          'Bölüm ${step.number} biçimlendirilmeden hemen önce doğrulanamadı.',
        );
      }
      final result = await ctx.commandRunner.run(
        mkfs.first,
        mkfs.sublist(1),
        isMock: ctx.isMock,
        timeout: manualV2MkfsTimeout,
      );
      if (!result.started || result.exitCode != 0) {
        return StageResult.fail('Bölüm ${step.number} biçimlendirilemedi.');
      }
    }
    ctx.log('Bölüm ${step.number} hazırlandı (${row.fileSystem}).');
  }
  ctx.manualV2NextStep = approved.steps.length;
  return StageResult.ok('Elle bölümleme v2 biçimlendirmesi tamamlandı.');
}

/// Phase 2a / F: the LUKS steps of one encrypted row, after its wipefs:
/// luksFormat (LUKS2, cryptsetup's defaults) and open, each right after the
/// writer proved the node again (nothing holds it yet: O_EXCL), the planned
/// file system on the mapper, then the mapper is closed (stage 4 resolves
/// the partition exclusively and opens it again). The passphrase is only in
/// the session; the engine asks for each keyed step by its fixed argv.
/// A failure after luksFormat leaves the partition carrying an unopenable
/// (to anyone without the passphrase) LUKS header: a retry is re-admitted
/// from a fresh probe, which refuses it (crash table, progress.md).
Future<StageResult?> _encryptAndFormat(
  StageContext ctx,
  ApprovedManualV2Plan approved,
  int k,
  ManualPlanV2Partition row,
  String node,
) async {
  final n = row.number;
  final mapper = ManualV2Luks.mapperNode(n);
  final mkfs = manualV2MkfsCommand(row, mapper)!;
  if (await _verifiedNode(ctx, approved, k) != node) {
    return StageResult.fail('Bölüm $n şifrelenmeden hemen önce doğrulanamadı.');
  }
  final format = await ctx.commandRunner.runKeyed(
    ManualV2Luks.cryptsetup,
    ManualV2Luks.formatArgs(node),
    timeout: manualV2LuksTimeout,
  );
  if (!format.started || format.exitCode != 0) {
    ctx.log(
      'HATA: Bölüm $n LUKS2 ile şifrelenemedi (çıkış ${format.exitCode}).',
    );
    return StageResult.fail('Bölüm $n şifrelenemedi.');
  }
  if (await _verifiedNode(ctx, approved, k) != node) {
    return StageResult.fail('Bölüm $n açılmadan önce doğrulanamadı.');
  }
  final partition = await ctx.commandRunner.run('lsblk', [
    '-dnro',
    'MAJ:MIN',
    node,
  ]);
  final partitionMM = partition.stdout.trim();
  if (!partition.started ||
      partition.exitCode != 0 ||
      !RegExp(r'^[0-9]+:[0-9]+$').hasMatch(partitionMM)) {
    return StageResult.fail('Bölüm $n açılmadan önce doğrulanamadı.');
  }
  // Review 4: listed before the call (a timed-out open may still have made
  // the mapper; closing an absent one is a no-op).
  ctx.openLuksMappers.add(n);
  final open = await ctx.commandRunner.runKeyed(
    ManualV2Luks.cryptsetup,
    ManualV2Luks.openArgs(node, n),
    timeout: manualV2LuksTimeout,
  );
  if (!open.started || open.exitCode != 0) {
    ctx.log('HATA: Bölüm $n LUKS aygıtı açılamadı (çıkış ${open.exitCode}).');
    return StageResult.fail('Bölüm $n şifreli aygıtı açılamadı.');
  }
  // Review 5: mkfs only on a mapper proven to sit on exactly this partition.
  if (await manualV2MapperChain(ctx, n, partitionMM) == null) {
    return StageResult.fail('Bölüm $n şifreli aygıtı doğrulanamadı.');
  }
  final result = await ctx.commandRunner.run(
    mkfs.first,
    mkfs.sublist(1),
    isMock: ctx.isMock,
    timeout: manualV2MkfsTimeout,
  );
  if (!result.started || result.exitCode != 0) {
    return StageResult.fail('Bölüm $n biçimlendirilemedi.');
  }
  if (!await closeManualV2Luks(ctx, n)) {
    return StageResult.fail('Bölüm $n şifreli aygıtı kapatılamadı.');
  }
  return null;
}

/// LUKS steps never wait for ever (the session kills a keyed command at its
/// timeout; a cut luksFormat leaves a partition that is re-admitted from a
/// fresh probe and refused).
const manualV2LuksTimeout = Duration(minutes: 10);

/// Phase 2a / F: proves the opened mapper of slot [number] sits on exactly
/// the partition [partitionMajorMinor] of the target disk: `lsblk -nrs` must
/// be `<X> crypt`, `<partition> part`, `<disk> disk`. Returns X, or null
/// after a `HATA:` line.
Future<String?> manualV2MapperChain(
  StageContext ctx,
  int number,
  String partitionMajorMinor,
) async {
  final chain = await ctx.commandRunner.run('lsblk', [
    '-nrs',
    '-o',
    'MAJ:MIN,TYPE',
    ManualV2Luks.mapperNode(number),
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
      lines[1] != '$partitionMajorMinor part' ||
      lines[2] != '${ctx.approvedManualV2Plan!.device.majorMinor} disk') {
    ctx.log('HATA: Bölüm $number LUKS aygıtı beklenen bölümün üstünde değil.');
    return null;
  }
  return mm;
}

/// Closes this install's mapper of slot [number] (not keyed). A mapper that
/// does not exist (an `open` that failed before making it) counts as closed.
Future<bool> closeManualV2Luks(StageContext ctx, int number) async {
  final present = await ctx.commandRunner.run('test', [
    '-e',
    ManualV2Luks.mapperNode(number),
  ], isMock: ctx.isMock);
  if (present.started && present.exitCode == 1) {
    ctx.openLuksMappers.remove(number);
    return true;
  }
  final result = await ctx.commandRunner.run(
    ManualV2Luks.cryptsetup,
    ManualV2Luks.closeArgs(number),
    isMock: ctx.isMock,
    timeout: const Duration(minutes: 2),
  );
  if (!result.started || result.exitCode != 0) return false;
  ctx.openLuksMappers.remove(number);
  return true;
}

/// Phase 2a / F: closes every LUKS mapper this install still has open, after
/// the unmounts (stage 9, and the install's final cleanup on any failure).
/// True when none is left open.
Future<bool> closeOpenLuksMappers(StageContext ctx) async {
  var ok = true;
  for (final n in ctx.openLuksMappers.toList()..sort()) {
    if (!await closeManualV2Luks(ctx, n)) {
      ctx.log(
        'HATA: Şifreli aygıt ${ManualV2Luks.mapperName(n)} kapatılamadı.',
      );
      ok = false;
    }
  }
  return ok;
}

/// Phase 2a / F review 1: the live system's keyboard as a console keymap
/// ([ManualV2Luks.liveKeyboard]); null when it cannot be read or mapped.
Future<TargetKeyboardSettings?> readLuksKeyboard(StageContext ctx) async {
  if (ctx.isMock) return ManualV2Luks.consoleKeyboard('us', '');
  final result = await ctx.commandRunner.run('sh', [
    '-c',
    r'[ -e "$1" ] || exit 3; printf "<" && cat -- "$1" && printf ">"',
    'ro-installer-keyboard',
    ManualV2Luks.liveKeyboardConf,
  ]);
  if (!result.started) return null;
  if (result.exitCode == 3) return ManualV2Luks.liveKeyboard(null);
  final out = result.stdout;
  if (result.exitCode != 0 || !out.startsWith('<') || !out.endsWith('>')) {
    return null;
  }
  return ManualV2Luks.liveKeyboard(out.substring(1, out.length - 1));
}
