import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/ui/flow/manual_v2_errors.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_target.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';

import 'manual_v2_support.dart';

Req? req(ManualV2Draft d, String key) {
  final built = d.build();
  for (final r in d.requirements(buildError: built.error)) {
    if (r.key == key) return r;
  }
  return null;
}

void main() {
  test('rows list free space as its own row, deleted ones inside it', () {
    final d = windowsDraft();
    expect(d.rows.map((r) => r.isFree), [false, false, false, true]);
    final c = d.byNumber(3)!;
    expect(d.delete(c), isTrue);
    final rows = d.rows;
    expect(rows.where((r) => r.isFree).length, 1);
    expect(rows.last.gap!.deleted, [c]);
    expect(
      rows.last.gap!.sizeBytes(512),
      greaterThan(250 * gibBytes),
      reason: 'adjacent free space is merged',
    );
    d.undoDelete(c);
    expect(d.rows.map((r) => r.isFree), [false, false, false, true]);
  });

  test('"Öneri ile doldur" reuses the Windows ESP and fills one gap', () {
    final d = windowsDraft();
    expect(d.fillRecommended(), FillResult.filled);
    final built = d.build();
    expect(built.error, isNull);
    final ops = built.plan!.request.operations;
    expect(ops.map((o) => o.kind.name), ['keep', 'create', 'create']);
    expect(ops.first.mountPoint, '/boot/efi');
    expect(ops[1].mountPoint, '/boot');
    expect(ops[1].sizeMiB, manualV2BootMiB);
    expect(manualV2BootMiB, 2048);
    expect(ops[2].mountPoint, '/');
    expect(ops[2].fileSystem, 'btrfs');
    expect(d.requirements().where((r) => r.level == ReqLevel.err), isEmpty);
  });

  test('a new EFI partition of 600 MB is proposed when asked', () {
    final d = windowsDraft();
    expect(d.fillRecommended(newEsp: true), FillResult.filled);
    final ops = d.build().plan!.request.operations;
    final efi = ops.firstWhere((o) => o.mountPoint == '/boot/efi');
    expect(efi.isCreate, isTrue);
    expect(efi.sizeMiB, 600);
    expect(efi.flags, ['esp']);
  });

  test('with no room the suggestion says so and changes nothing', () {
    final full = ManualV2Draft(snapshot: fullDisk());
    expect(full.fillRecommended(), FillResult.noSpace);
    expect(full.parts.where((p) => p.isNew), isEmpty);
  });

  test('requirements: blocking and soft items', () {
    final d = windowsDraft();
    expect(req(d, 'm2_req_root_err')?.level, ReqLevel.err);
    expect(req(d, 'm2_req_esp_err')?.level, ReqLevel.err);
    expect(req(d, 'm2_req_btrfs_idle')?.level, ReqLevel.idle);
    d.fillRecommended();
    final root = d.parts.firstWhere((p) => p.mount == '/');
    expect(req(d, 'm2_req_btrfs_ok'), isNotNull);
    // Not Btrfs: warning, never blocking.
    root.fs = 'ext4';
    expect(req(d, 'm2_req_btrfs_warn')?.level, ReqLevel.warn);
    expect(
      d.requirements().where((r) => r.level == ReqLevel.err),
      isEmpty,
      reason: 'warnings never block',
    );
    // Below the preflight floor (15 GB, Phase 2a / H) blocks, with its own reason.
    d.setSize(root, 12 * 1024);
    expect(req(d, 'm2_req_rootfloor_err')?.level, ReqLevel.err);
    expect(manualV2RootFloorMiB, 15 * 1024);
    // Root below its 10 GiB floor blocks.
    d.setSize(root, 4096);
    expect(req(d, 'm2_req_small_err')?.level, ReqLevel.err);
  });

  // Phase 2a / C (changed from phase 1, where this blocked with
  // m2_req_boot_err and manualV2TargetProblem said 'boot').
  test('without a separate /boot the draft only warns, as the install says; '
      'the root then holds the /boot budget too', () {
    final d = windowsDraft();
    d.fillRecommended();
    d.delete(d.parts.firstWhere((p) => p.mount == '/boot'));
    expect(req(d, 'm2_req_boot_warn')?.level, ReqLevel.warn);
    expect(req(d, 'm2_req_boot_ok'), isNull);
    // Review decision (a): a Btrfs root without /boot gets a visible menu.
    expect(req(d, 'm2_req_bootmenu_warn')?.level, ReqLevel.warn);
    expect(d.requirements().where((r) => r.level == ReqLevel.err), isEmpty);
    // The install's own check agrees (UI and install never disagree).
    expect(manualV2TargetProblem(d.build().plan!), isNull);
    final root = d.parts.firstWhere((p) => p.mount == '/');
    final floor = manualV2RootFloorMiB + manualV2BootMiB;
    d.setSize(root, floor - 1024);
    expect(req(d, 'm2_req_rootfloor_err')?.params['need'], '${floor ~/ 1024}');
    d.setSize(root, floor);
    expect(req(d, 'm2_req_rootfloor_ok')?.params['need'], '${floor ~/ 1024}');
    expect(d.requirements().where((r) => r.level == ReqLevel.err), isEmpty);
    // An XFS root without /boot is fine too (Fedora's GRUB reads XFS).
    root.fs = 'xfs';
    expect(req(d, 'm2_req_bootmenu_warn'), isNull);
    expect(d.build().error, isNull);
    expect(d.requirements().where((r) => r.level == ReqLevel.err), isEmpty);
    expect(manualV2TargetProblem(d.build().plan!), isNull);
    // With a separate /boot the root floor stays 15 GiB.
    final e = windowsDraft()..fillRecommended();
    e.setSize(e.parts.firstWhere((p) => p.mount == '/'), manualV2RootFloorMiB);
    expect(req(e, 'm2_req_rootfloor_ok')?.params['need'], '15');
    expect(req(e, 'm2_req_boot_ok')?.level, ReqLevel.ok);
    expect(req(e, 'm2_req_bootmenu_warn'), isNull);
  });

  test('the suggestion proposes /boot 2 GiB and a root of at least 15 GiB', () {
    final d = windowsDraft();
    d.fillRecommended();
    final ops = d.build().plan!.request.operations;
    expect(ops.firstWhere((o) => o.mountPoint == '/boot').sizeMiB, 2048);
    expect(
      ops.firstWhere((o) => o.mountPoint == '/').sizeMiB,
      greaterThanOrEqualTo(15 * 1024),
    );
    expect(d.requirements().where((r) => r.level == ReqLevel.err), isEmpty);
    // A gap that cannot hold ESP-less /boot 2 GiB + root 15 GiB: no suggestion.
    final tight = ManualV2Draft(
      snapshot: GptDiskSnapshot.fromJson(
        snapshotV2([(1, 1, 100, espType, 'EFI')], sizeGiB: 16),
      ),
      candidates: candidatesFor(
        GptDiskSnapshot.fromJson(
          snapshotV2([(1, 1, 100, espType, 'EFI')], sizeGiB: 16),
        ),
        {1: 'vfat'},
      ),
    );
    expect(tight.fillRecommended(), FillResult.noSpace);
  });

  test('duplicate mounts are reported', () {
    final d = windowsDraft();
    final gap = d.gaps.first;
    final a = d.add(gap, sizeMiB: 11000, mount: '/')!;
    final b = d.add(d.gaps.first, sizeMiB: 11000, mount: '/')!;
    expect(a.mount, b.mount);
    final dup = req(d, 'm2_req_dup_err');
    expect(dup?.level, ReqLevel.err);
    expect(dup?.params['mounts'], '/');
  });

  // Phase 2a / D: kept unformatted as /, /boot or /var only warns now (the
  // helper admits it only when it proves the partition empty); resized there
  // it still blocks (was: blocks for kept too).
  test('an old partition kept as / /boot or /var warns; resized it blocks, '
      'as the install says', () {
    final d = linuxDraft();
    final root = d.byNumber(2)!;
    root.mount = '/';
    d.normalise(root);
    expect(root.format, isFalse);
    expect(req(d, 'm2_req_kept_err'), isNull);
    final warn = req(d, 'm2_req_keptsys_warn');
    expect(warn?.level, ReqLevel.warn);
    expect(warn?.params['parts'], '2 → /');
    expect(req(d, 'm2_req_kept_ok'), isNull);
    // /tmp stays the other warning.
    final tmp = linuxDraft().byNumber(3)!..mount = '/tmp';
    expect(tmp.format, isFalse);
    expect(
      d.build().plan,
      isNull,
      reason: 'no EFI mount yet: the model refuses',
    );
    final esp = d.byNumber(1)!..mount = '/boot/efi';
    d.normalise(esp);
    final plan = d.build().plan!;
    expect(plan.request.operations.map((o) => o.kind.name), ['keep', 'keep']);
    expect(manualV2TargetProblem(plan), isNull);
    // Resized there: blocking, and the install refuses it too.
    d.setSize(root, 30000);
    expect(req(d, 'm2_req_keptsys_warn'), isNull);
    final err = req(d, 'm2_req_kept_err');
    expect(err?.level, ReqLevel.err);
    expect(err?.params['parts'], '2 → /');
    expect(manualV2TargetProblem(d.build().plan!), 'kept_system');
    // /var and /boot alike; formatted: neither.
    for (final mount in ['/var', '/boot']) {
      final v = linuxDraft();
      final part = v.byNumber(3)!..mount = mount;
      v.normalise(part);
      expect(part.format, isFalse, reason: mount);
      expect(req(v, 'm2_req_keptsys_warn')?.params['parts'], '3 → $mount');
      part.format = true;
      expect(req(v, 'm2_req_keptsys_warn'), isNull, reason: mount);
      expect(req(v, 'm2_req_kept_ok')?.level, ReqLevel.ok, reason: mount);
    }
  });

  test('an existing NTFS partition used as /home is formatted', () {
    final d = windowsDraft();
    final c = d.byNumber(3)!..mount = '/home';
    d.normalise(c);
    expect(c.format, isTrue);
    expect(c.fs, 'btrfs');
    // As a custom path NTFS may stay.
    final c2 = windowsDraft().byNumber(3)!..mount = '/data';
    expect(c2.format, isFalse);
  });

  test('shrinking an existing partition becomes a resize', () {
    final d = windowsDraft();
    final c = d.byNumber(3)!;
    expect(d.canShrink(c), isTrue);
    d.setSize(c, 60 * 1024);
    expect(d.isShrunk(c), isTrue);
    final op = d.requestJson['operations'] as List;
    expect(op.single['kind'], 'resize');
    expect(op.single['sizeMiB'], 61440);
    // The freed tail joins the free space.
    expect(d.gaps.single.sizeBytes(512), greaterThan(190 * gibBytes));
    // Same size again: no operation.
    d.setSize(c, (c.endSector - c.startSector + 1) ~/ 2048);
    expect(d.requestJson['operations'], isEmpty);
  });

  test('growing is limited to the free space right behind', () {
    final d = windowsDraft();
    final c = d.byNumber(3)!;
    expect(d.canGrow(c), isTrue);
    final max = d.maxMiB(c);
    expect(max, greaterThan(102400));
    // The ESP has the MSR right behind it: no room.
    expect(d.canGrow(d.byNumber(1)!), isFalse);
  });

  test('formatting an existing partition locks its size', () {
    final d = windowsDraft();
    final c = d.byNumber(3)!;
    d.setSize(c, 60 * 1024);
    c
      ..format = true
      ..fs = 'ext4'
      ..mount = '/home';
    d.normalise(c);
    expect(c.sizeMiB, isNull);
    final op = (d.requestJson['operations'] as List).single;
    expect(op['kind'], 'format');
    expect(op['fileSystem'], 'ext4');
  });

  test('"Tüm bölümleri sil" starts a new table and Başa al returns', () {
    final d = windowsDraft();
    d.wipe();
    expect(d.newTable, isTrue);
    expect(d.rows.length, 1);
    expect(d.rows.single.isFree, isTrue);
    expect(d.fillRecommended(), FillResult.filled);
    final built = d.build();
    expect(built.error, isNull);
    expect(built.plan!.newTable, isTrue);
    expect(built.plan!.request.operations.every((o) => o.isCreate), isTrue);
    d.reset();
    expect(d.newTable, isFalse);
    expect(d.dirty, isFalse);
    expect(d.rows.length, 4);
  });

  group('Phase 2a / G: no recognised file system (dm-crypt/VeraCrypt)', () {
    // Linux data / Basic data with no signature (blkid empty): plain dm-crypt
    // and VeraCrypt look exactly like that. Deleting or formatting one warns;
    // it never blocks.
    ManualV2Draft mixed({Map<int, String?> fs = const {1: 'vfat', 2: 'ext4'}}) {
      final s = GptDiskSnapshot.fromJson(
        snapshotV2([
          (1, 1, 600, espType, 'EFI'),
          (2, 601, 81920, linuxType, 'root'),
          (3, 82521, 40960, linuxType, 'secret'),
          (4, 123481, 40960, dataType, 'vault'),
          (5, 164441, 8192, swapType, 'swap'),
        ]),
      );
      return ManualV2Draft(snapshot: s, candidates: candidatesFor(s, fs));
    }

    Req? warning(ManualV2Draft d) => req(d, 'm2_req_nosig_warn');

    test('Basic data rows are described by the probe too', () {
      final s = windowsDisk();
      expect(
        s.partitions.where(ManualCandidate.possible).map((p) => p.number),
        [1, 3],
      );
      // An unsigned Basic data row is no NTFS; a known one is what blkid said.
      expect(ManualV2Draft(snapshot: s).byNumber(3)!.existingFs, 'ntfs');
      expect(
        ManualV2Draft(
          snapshot: s,
          candidates: candidatesFor(s, {1: 'vfat'}),
        ).byNumber(3)!.existingFs,
        isNull,
      );
      expect(
        ManualV2Draft(
          snapshot: s,
          candidates: candidatesFor(s, {1: 'vfat', 3: 'ntfs'}),
        ).byNumber(3)!.existingFs,
        'ntfs',
      );
    });

    test('kept untouched: no warning', () {
      final d = mixed();
      expect(d.unsignedNumbers, {3, 4});
      expect(d.unsignedErased, isEmpty);
      expect(warning(d), isNull);
    });

    test('deleted or formatted: a warning naming the partitions', () {
      final d = mixed();
      expect(d.delete(d.byNumber(3)!), isTrue);
      expect(d.unsignedErased, [3]);
      expect(warning(d)?.level, ReqLevel.warn);
      expect(warning(d)?.params['parts'], '/dev/vda3');
      d.byNumber(4)!
        ..mount = '/home'
        ..format = true;
      d.normalise(d.byNumber(4)!);
      expect(d.unsignedErased, [3, 4]);
      expect(warning(d)?.params['parts'], '/dev/vda3, /dev/vda4');
      // Non-blocking: nothing else changes the level of the box.
      expect(
        d.requirements().where((r) => r.key.startsWith('m2_req_nosig')),
        hasLength(1),
      );
    });

    test('a new table erases them too', () {
      final d = mixed()..wipe();
      expect(d.unsignedErased, [3, 4]);
      expect(warning(d)?.level, ReqLevel.warn);
    });

    test('recognised content, an ESP or swap never warns', () {
      final d = mixed(fs: {1: null, 2: 'ext4', 3: 'ext4', 4: 'ntfs'})..wipe();
      expect(d.unsignedNumbers, isEmpty);
      expect(warning(d), isNull);
      // Not probed (no candidates): unknown is not "no signature".
      final bare = ManualV2Draft(snapshot: mixed().snapshot)..wipe();
      expect(bare.unsignedErased, isEmpty);
    });
  });

  test('protected and foreign EFI partitions cannot be deleted', () {
    final d = windowsDraft(foreign: {1});
    expect(d.delete(d.byNumber(1)!), isFalse);
    expect(d.delete(d.byNumber(2)!), isFalse, reason: 'MSR is protected');
    expect(d.byNumber(1)!.foreignEsp, isTrue);
    expect(d.delete(d.byNumber(3)!), isTrue);
  });

  test('an old /home is offered only for a Linux partition named home', () {
    expect(linuxDraft().oldHome?.number, 3);
    expect(windowsDraft().oldHome, isNull);
  });

  test('mount choices keep file system and flags consistent', () {
    final d = windowsDraft();
    final p = d.add(d.gaps.first, sizeMiB: 600, mount: '/boot/efi')!;
    expect(p.fs, 'vfat');
    expect(p.flags, {'esp'});
    p.mount = '/home';
    d.normalise(p);
    expect(p.fs, 'btrfs');
    expect(p.flags.contains('esp'), isFalse);
    final swap = d.add(d.gaps.first, sizeMiB: 4096, mount: 'swap')!;
    expect(swap.fs, 'swap');
    final reserve = d.add(d.gaps.first, sizeMiB: 1000)!;
    expect(reserve.fs, 'none');
    expect(reserve.mount, isNull);
  });

  test('the request is what the model canonicalises', () {
    final d = windowsDraft();
    d.fillRecommended();
    final root = d.parts.firstWhere((p) => p.mount == '/');
    root
      ..label = 'RoASD'
      ..gptName = '  ro   root '
      ..options = ['noatime', 'compress=zstd:1'];
    final op = d.build().plan!.request.operations.last;
    expect(op.gptName, 'ro root');
    expect(op.mountOptions, ['compress=zstd:1', 'noatime']);
    root.options = ['bogus'];
    expect(d.build().error, 'mount_options');
    expect(
      d
          .requirements(buildError: 'mount_options')
          .any((r) => r.key == 'm2_req_build_err'),
      isTrue,
    );
  });

  test('disk names are cleaned before they are shown', () {
    expect(sanitizeDiskText('a\u202Eb\u0000c​d'), 'abcd');
    expect(sanitizeDiskText('x\uD800y'), 'xy');
    expect(sanitizeDiskText('😀 ok'), '😀 ok');
    expect(sanitizeDiskText('a' * 80).length, 36);
  });

  test('the draft never invents a start that is not MiB aligned', () {
    final d = windowsDraft();
    final p = d.add(d.gaps.first, sizeMiB: 1024, mount: '/boot')!;
    expect(p.startSector % 2048, 0);
    expect(
      ManualPlanV2Request.fromJson(d.requestJson).operations.single.startMiB,
      p.startSector ~/ 2048,
    );
  });

  group('final fixes', () {
    /// The Windows disk with its ESP kept, a 2 GiB /boot and a 50 GiB root.
    ManualV2Draft base() {
      final d = windowsDraft();
      final esp = d.byNumber(1)!..mount = '/boot/efi';
      d.normalise(esp);
      d.add(d.gaps.first, sizeMiB: manualV2BootMiB, mount: '/boot');
      d.add(d.gaps.first, sizeMiB: 50 * 1024, mount: '/');
      return d;
    }

    test('G2: a separate mount smaller than what is copied there blocks', () {
      expect(manualV2CopiedMiB['/var'], 512);
      final d = base();
      final v = d.add(d.gaps.first, sizeMiB: 511, mount: '/var')!;
      final r = req(d, 'm2_req_copied_err');
      expect(r?.level, ReqLevel.err);
      expect(r?.params['mount'], '/var');
      expect(r?.params['need'], '512');
      expect(r?.params['bytes'], '${511 * 1024 * 1024}');
      expect(d.build().error, isNull, reason: 'a preflight size, no plan rule');
      d.delete(v);
      d.add(d.gaps.first, sizeMiB: 512, mount: '/var');
      expect(req(d, 'm2_req_copied_err'), isNull);
      // Any other copied-into mount needs at least the per-mount reserve.
      final small = d.add(d.gaps.first, sizeMiB: 40, mount: '/data')!;
      expect(small.fs, 'ext4');
      expect(req(d, 'm2_req_copied_err')?.params['mount'], '/data');
      expect(
        req(d, 'm2_req_copied_err')?.params['need'],
        '$manualV2CopiedReserveMiB',
      );
    });

    test('G2: a kept partition receives nothing from the copy', () {
      final d = base();
      final c = d.byNumber(3)!..mount = '/data';
      d.normalise(c);
      expect(c.format, isFalse);
      expect(req(d, 'm2_req_copied_err'), isNull);
    });

    test('G3: nothing may be mounted inside a kept partition', () {
      final d = base();
      final c = d.byNumber(3)!..mount = '/data';
      d.normalise(c);
      expect(req(d, 'm2_req_belowkept_err'), isNull);
      d.add(d.gaps.first, sizeMiB: 1024, mount: '/data/linux');
      final r = req(d, 'm2_req_belowkept_err');
      expect(r?.level, ReqLevel.err);
      expect(r?.params['mounts'], '/data/linux');
      expect(d.build().error, 'below_kept');
      expect(req(d, 'm2_req_build_err'), isNull, reason: 'its own line');
      // A formatted /data is a new file system: mounts inside it are fine.
      c.format = true;
      d.normalise(c);
      expect(req(d, 'm2_req_belowkept_err'), isNull);
    });

    test('G4: a kept EFI partition is only ever /boot/efi', () {
      final d = linuxDraft();
      final esp = d.byNumber(1)!..mount = '/srv/efi';
      d.normalise(esp);
      expect(esp.format, isFalse);
      d.add(d.gaps.first, sizeMiB: 600, mount: '/boot/efi');
      d.add(d.gaps.first, sizeMiB: manualV2BootMiB, mount: '/boot');
      d.add(d.gaps.first, sizeMiB: 50 * 1024, mount: '/');
      final r = req(d, 'm2_req_espmount_err');
      expect(r?.level, ReqLevel.err);
      expect(r?.params['parts'], '1 → /srv/efi');
      expect(d.build().error, 'esp_mount');
      expect(req(d, 'm2_req_build_err'), isNull, reason: 'its own line');
      esp.mount = null;
      d.normalise(esp);
      expect(req(d, 'm2_req_espmount_err'), isNull);
      expect(d.build().error, isNull);
    });

    test('kept partitions are known to the refusal texts', () {
      final d = base();
      final c = d.byNumber(3)!..mount = '/data';
      d.normalise(c);
      expect(d.keptMountedNumbers, {3});
      c.format = true;
      d.normalise(c);
      expect(d.keptMountedNumbers, isEmpty);
    });

    test('G1/G4 refusals of a kept partition are not about erasing', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final state = InstallerState(
        translations: await InstallerTranslationCatalog.loadBundled(),
      )..selectedDisk = '/dev/vda';
      for (final (code, kept, erased) in [
        ('other_os', 'm2_refuse_kept_os', 'm2_refuse_other_os'),
        ('occupied_esp', 'm2_refuse_kept_esp', 'm2_refuse_occupied_esp'),
      ]) {
        final error = HelperException(
          'INVALID_REQUEST',
          'Manual plan refused: $code 3',
        );
        final part = {'part': '/dev/vda3'};
        expect(manualV2ErrorText(state, error, kept: {3}), state.t(kept, part));
        expect(manualV2ErrorText(state, error), state.t(erased, part));
        expect(state.t(kept, part), isNot(kept));
      }
    });
  });

  group('Phase 2a / E: Btrfs subvolumes of a new root', () {
    ManualV2Draft filled() {
      final d = windowsDraft();
      expect(d.fillRecommended(), FillResult.filled);
      return d;
    }

    DraftPart rootOf(ManualV2Draft d) =>
        d.parts.firstWhere((p) => !p.deleted && p.mount == '/');

    test('untouched: no list on the wire, the standard list shown', () {
      final d = filled();
      final root = rootOf(d);
      expect(d.subvolumesEditable(root), isTrue);
      expect(d.requestJson.containsKey('subvolumes'), isFalse);
      expect(
        [for (final v in d.subvolumesOf(root)) v.name],
        ['root', 'home', 'var_log', 'var_cache', 'var_tmp'],
      );
    });

    test('an edited list is sent and canonicalised by the model', () {
      final d = filled();
      final scratch = d.scratchOf(rootOf(d));
      final list = d.editSubvolumes(scratch);
      list.removeWhere((v) => v.name == 'home');
      list.add(DraftSubvolume('data', '/srv/data', 'zstd'));
      list.add(DraftSubvolume('scratch', null, null));
      d.commit(scratch);
      final plan = d.build().plan!;
      expect(
        [for (final v in plan.subvolumes!) v.name],
        ['root', 'data', 'scratch', 'var_cache', 'var_log', 'var_tmp'],
      );
      expect(req(d, 'm2_req_subvol_warn')!.params['names'], 'home');
      expect(req(d, 'm2_req_subvol_warn')!.level, ReqLevel.warn);
      d.resetSubvolumes(rootOf(d));
      expect(d.requestJson.containsKey('subvolumes'), isFalse);
      expect(req(d, 'm2_req_subvol_warn'), isNull);
    });

    test('a separate /home leaves home out of the standard list, without a '
        'warning', () {
      final d = filled();
      d.commit(d.scratchOf(d.byNumber(3)!)..mount = '/home');
      final root = rootOf(d);
      expect([
        for (final v in d.subvolumesOf(root)) v.name,
      ], isNot(contains('home')));
      final scratch = d.scratchOf(root);
      d.editSubvolumes(scratch).add(DraftSubvolume('x', null, null));
      d.commit(scratch);
      expect(d.build().error, isNull);
      expect(req(d, 'm2_req_subvol_warn'), isNull);
    });

    test('problems are named per row and block the request', () {
      final d = filled();
      final scratch = d.scratchOf(rootOf(d));
      final list = d.editSubvolumes(scratch);
      list.add(DraftSubvolume('.bad', null, null));
      list.add(DraftSubvolume('home', '/x', null));
      list.add(DraftSubvolume('logs', '/var/log', null));
      list.add(DraftSubvolume('boot', '/boot', null));
      expect(d.subvolumeProblems(scratch), {
        5: 'm2_sv_err_name',
        6: 'm2_sv_err_name',
        7: 'm2_sv_err_mount',
        8: 'm2_sv_err_mount',
      });
      list.removeRange(5, 9);
      list.add(DraftSubvolume('efi', '/boot/efi/x', null));
      expect(d.subvolumeProblems(scratch), {5: 'm2_sv_err_mount'});
    });

    test('G/E review E3: a standard name only at its standard mount point; '
        'a missing one only warns', () {
      final d = filled();
      final scratch = d.scratchOf(rootOf(d));
      final list = d.editSubvolumes(scratch);
      list.firstWhere((v) => v.name == 'var_log').mount = '/var/logs';
      list.firstWhere((v) => v.name == 'var_cache').mount = '';
      expect(d.subvolumeProblems(scratch), {
        2: 'm2_sv_err_std',
        3: 'm2_sv_err_std',
      });
      d.commit(scratch);
      expect(d.build().error, 'subvolumes');
      expect(req(d, 'm2_req_subvol_err')!.level, ReqLevel.err);
      final again = d.scratchOf(rootOf(d));
      final fixed = d.editSubvolumes(again);
      fixed.firstWhere((v) => v.name == 'var_log').mount = '/var/log';
      fixed.removeWhere((v) => v.name == 'var_cache');
      fixed.add(DraftSubvolume('logs2', '/var/logs', null));
      expect(d.subvolumeProblems(again), isEmpty);
      d.commit(again);
      expect(d.build().error, isNull);
      expect(req(d, 'm2_req_subvol_warn')!.params['names'], 'var_cache');
    });

    test('G/E review E2: the sheet offers algorithms only and off', () {
      expect(manualV2SubvolumeCompressions, [
        null,
        'zstd',
        'lzo',
        'zlib',
        'none',
      ]);
      final d = filled();
      final scratch = d.scratchOf(rootOf(d));
      d
          .editSubvolumes(scratch)
          .add(DraftSubvolume('cold', '/srv/cold', 'none'));
      d.commit(scratch);
      expect(
        d
            .build()
            .plan!
            .subvolumes!
            .firstWhere((v) => v.name == 'cold')
            .compress,
        'none',
      );
    });

    test('a subvolume where a partition mounts is blocking', () {
      final d = filled();
      final scratch = d.scratchOf(rootOf(d));
      d.editSubvolumes(scratch);
      d.commit(scratch);
      d.commit(d.scratchOf(d.byNumber(3)!)..mount = '/home');
      expect(d.build().error, 'subvolume_mount');
      final r = req(d, 'm2_req_subvolmount_err')!;
      expect((r.level, r.params['mounts']), (ReqLevel.err, '/home'));
      expect(req(d, 'm2_req_build_err'), isNull);
      expect(d.subvolumeProblems(rootOf(d)), {1: 'm2_sv_err_part'});
    });

    test('only a new Btrfs root: a kept, ext4 or XFS root sends nothing', () {
      final d = filled();
      final root = rootOf(d);
      final scratch = d.scratchOf(root);
      d.editSubvolumes(scratch).add(DraftSubvolume('x', null, 'lzo'));
      d.commit(scratch);
      expect(d.requestJson.containsKey('subvolumes'), isTrue);
      final ext4 = d.scratchOf(root)..fs = 'ext4';
      d.commit(ext4);
      expect(d.subvolumesEditable(rootOf(d)), isFalse);
      expect(d.requestJson.containsKey('subvolumes'), isFalse);
      expect(d.build().error, isNull);
      d.commit(d.scratchOf(rootOf(d))..fs = 'btrfs');
      // The edited list comes back with the Btrfs root.
      expect(
        (d.requestJson['subvolumes'] as List).map((v) => v['name']),
        contains('x'),
      );
    });
  });

  group('Phase 2a / F: LUKS encryption', () {
    ManualV2Draft filled({bool luks = true}) {
      final s = windowsDisk();
      return ManualV2Draft(
        snapshot: s,
        candidates: candidatesFor(s, {1: 'vfat', 3: 'ntfs'}),
        luksEnabled: luks,
      )..fillRecommended();
    }

    DraftPart at(ManualV2Draft d, String mount) =>
        d.parts.firstWhere((p) => p.mount == mount);
    List<Req> reqs(ManualV2Draft d, [String a = '', String? b]) =>
        d.requirements(
          buildError: d.build().error,
          passphrase: a,
          passphraseAgain: b ?? a,
        );
    Req? find(List<Req> l, String key) =>
        l.where((r) => r.key == key).firstOrNull;

    test('only a new Btrfs/ext4/XFS with a mount point other than /boot can '
        'be encrypted', () {
      final d = filled();
      expect(d.encryptable(at(d, '/')), isTrue);
      expect(d.encryptable(at(d, '/boot')), isFalse);
      expect(d.encryptable(at(d, '/boot/efi')), isFalse);
      final root = at(d, '/')..fs = 'vfat';
      expect(d.encryptable(root), isFalse);
    });

    test('the request carries encrypt: true only for encrypted rows, and '
        'only when the build has LUKS', () {
      for (final luks in [true, false]) {
        final d = filled(luks: luks);
        at(d, '/').encrypt = true;
        final ops = (d.requestJson['operations'] as List)
            .cast<Map<String, dynamic>>();
        expect(
          ops
              .where((o) => o.containsKey('encrypt'))
              .map((o) => o['mountPoint']),
          luks ? ['/'] : isEmpty,
        );
        expect(d.encryptedMounts, luks ? ['/'] : isEmpty);
        expect(d.build().plan!.partitions.any((p) => p.encrypt), luks);
      }
      // A row that is no longer encryptable keeps its flag but sends nothing.
      final d = filled();
      at(d, '/').encrypt = true;
      at(d, '/').mount = '/data';
      expect(d.encryptedMounts, ['/data']);
      at(d, '/data').fs = 'vfat';
      expect(d.encryptedMounts, isEmpty);
      expect(jsonEncodeOps(d), isNot(contains('encrypt')));
    });

    test('requirements: the startup note, the passphrase and /boot', () {
      final d = filled();
      expect(find(reqs(d), 'm2_req_luks_ok'), isNull);
      at(d, '/').encrypt = true;
      var l = reqs(d);
      expect(find(l, 'm2_req_luks_ok')!.params, {'mounts': '/'});
      expect(find(l, 'm2_req_luks_ok')!.level, ReqLevel.ok);
      expect(find(l, 'm2_req_luks_pass_err')!.level, ReqLevel.err);
      expect(find(l, 'm2_req_luks_pass_err')!.params, {'min': '8'});
      l = reqs(d, 'abcdefg');
      expect(find(l, 'm2_req_luks_pass_err'), isNotNull);
      l = reqs(d, 'şifreşifre1');
      expect(find(l, 'm2_req_luks_pass_err'), isNotNull);
      l = reqs(d, 'abcdefgh', 'abcdefgH');
      expect(find(l, 'm2_req_luks_match_err')!.level, ReqLevel.err);
      l = reqs(d, 'abcdefgh');
      expect(l.where((r) => r.level == ReqLevel.err), isEmpty);
      expect(find(l, 'm2_req_luks_weak_warn')!.level, ReqLevel.warn);
      l = reqs(d, 'Long-Passphrase 2026');
      expect(find(l, 'm2_req_luks_weak_warn'), isNull);
      expect(l.where((r) => r.level == ReqLevel.err), isEmpty);
      // An encrypted root without a separate /boot blocks (plan rule
      // encrypt_boot, both languages); an encrypted /home alone does not.
      at(d, '/boot').mount = null;
      l = reqs(d, 'Long-Passphrase 2026');
      expect(d.build().error, 'encrypt_boot');
      expect(find(l, 'm2_req_luks_boot_err')!.level, ReqLevel.err);
      expect(find(l, 'm2_req_build_err'), isNull);
      at(d, '/').encrypt = false;
      expect(
        find(reqs(d, 'Long-Passphrase 2026'), 'm2_req_luks_boot_err'),
        isNull,
      );
    });

    test('the copy of a part keeps its flag (the edit sheet works on one)', () {
      final d = filled();
      final scratch = d.scratchOf(at(d, '/'))..encrypt = true;
      d.commit(scratch);
      expect(at(d, '/').encrypt, isTrue);
    });
  });
}

String jsonEncodeOps(ManualV2Draft d) => d.requestJson.toString();
