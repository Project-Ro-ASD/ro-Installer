import '../../models/gpt_disk_snapshot.dart';
import '../../models/manual_candidate.dart';
import '../../models/manual_installation_plan.dart';
import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_luks.dart';
import '../../models/prepared_mount_capacity.dart';
import '../../models/standard_storage_layout.dart';

/// GPT names and labels are disk content: control, bidi and zero-width
/// characters and lone surrogates are dropped before anything is shown (and
/// they are never logged). Review item R5.
String sanitizeDiskText(String text, {int max = 36}) {
  final out = StringBuffer();
  final units = text.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final u = units[i];
    if (u >= 0xD800 && u <= 0xDBFF) {
      if (i + 1 < units.length &&
          units[i + 1] >= 0xDC00 &&
          units[i + 1] <= 0xDFFF) {
        out.writeCharCode(
          0x10000 + ((u - 0xD800) << 10) + (units[i + 1] - 0xDC00),
        );
        i++;
      }
      continue;
    }
    if (u >= 0xDC00 && u <= 0xDFFF) continue;
    if (u < 0x20 ||
        (u >= 0x7f && u <= 0x9f) ||
        u == 0x061C ||
        (u >= 0x200B && u <= 0x200F) ||
        (u >= 0x2028 && u <= 0x202E) ||
        (u >= 0x2060 && u <= 0x206F) ||
        u == 0xFEFF ||
        u == 0xFFFC ||
        u == 0xFFFD) {
      continue;
    }
    out.writeCharCode(u);
  }
  final clean = out.toString().trim();
  final runes = clean.runes.toList();
  return runes.length > max ? String.fromCharCodes(runes.take(max)) : clean;
}

const _mib = 1024 * 1024;

/// The sizes the install's preflight demands, measured on a VM install
/// (Phase 2a / H, progress.md): root >= 15 GiB (payload 8.28 GB uncompressed,
/// +30 % and the preflight's own budget, [StandardStorageLayout]); /boot 2 GiB
/// is both the default and the floor (the preflight's /boot budget for three
/// kernels is about 1.5 GiB, rounded up to a whole GiB). "Öneri ile doldur"
/// and the blocking requirement both read them.
const manualV2RootFloorMiB =
    StandardStorageLayout.manualV2MinimumRootBytes ~/ _mib;
const manualV2BootMiB = 2 * 1024;

/// Final fixes G2: what the copy puts on a separately mounted, newly made
/// file system, as the preflight budgets it (payload + 20 % + 16 KiB per
/// entry + [manualV2CopiedReserveMiB]). Phase 2a / H: /var measured 131 MB
/// after an install (+ 20 % + entries + reserve is about 260 MiB), so 512 MiB;
/// /opt is not measured and keeps its estimate. The preflight measures the
/// real payload per mount before the first write. Paths not listed receive
/// (almost) nothing and need the reserve only.
const manualV2CopiedMiB = {'/var': 512, '/opt': 1024};
const manualV2CopiedReserveMiB = PreparedMountCapacity.reserveBytes ~/ _mib;

/// Mount points that never receive the main copy's files into a file system
/// of their own (budgeted elsewhere or not a directory).
const _notCopiedInto = {'swap', '/', '/boot', '/boot/efi'};

/// The standard mount points the panel offers, in its order.
const manualV2Mounts = [
  '/',
  '/home',
  '/boot',
  '/boot/efi',
  '/var',
  '/tmp',
  'swap',
];

/// File system of a new partition for [mount] when the user has not chosen.
String autoFileSystem(String? mount) => switch (mount) {
  '/' || '/home' || '/var' => 'btrfs',
  '/boot' || '/tmp' => 'ext4',
  '/boot/efi' => 'vfat',
  'swap' => 'swap',
  null => 'none',
  _ => 'ext4',
};

/// File systems that may be made at [mount] (null: no mount).
List<String> fileSystemsFor(String? mount) => mount == null
    ? const ['btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'none']
    : ManualPlanV2Rules.mountFileSystems[mount] ??
          const ['btrfs', 'ext4', 'xfs', 'vfat'];

/// One partition of the draft: an existing slot (maybe marked deleted,
/// formatted or resized) or a new one.
/// Phase 2a / E: one editable Btrfs subvolume of a new root. [mount] is the
/// text the user typed (empty or null: created, not mounted); [compress] is
/// null (the root row's options) or one of [manualV2SubvolumeCompressions].
final class DraftSubvolume {
  DraftSubvolume(this.name, this.mount, this.compress);
  String name;
  String? mount, compress;
  DraftSubvolume copy() => DraftSubvolume(name, mount, compress);
  Map<String, dynamic> get json => {
    'name': name,
    'mountPoint': (mount ?? '').trim().isEmpty ? null : mount!.trim(),
    'compress': compress,
  };
}

/// The compression choices the edit sheet offers: the model's whole
/// allowlist (an algorithm only, Btrfs has no per-subvolume level; `none` =
/// off) and null = as the root row.
const manualV2SubvolumeCompressions = <String?>[
  null,
  'zstd',
  'lzo',
  'zlib',
  'none',
];

final class DraftPart {
  DraftPart._({
    required this.id,
    required this.isNew,
    this.number,
    required this.startSector,
    required this.endSector,
    this.typeGuid = '',
    this.attributesHex = '0000000000000000',
    this.name = '',
    this.existingFs,
    this.locked = false,
    this.foreignEsp = false,
  });

  final int id;
  final bool isNew;
  final int? number;

  /// Existing: the snapshot's extent. New: [startSector] is `startMiB*spm` and
  /// [endSector] follows [sizeMiB].
  int startSector, endSector;
  final String typeGuid, attributesHex;

  /// The GPT name as read (sanitise before showing).
  final String name;

  /// What the partition holds as far as the UI knows (blkid's name), or null.
  final String? existingFs;

  /// Attribute bit 0, Windows MSR/Recovery: never deleted, formatted or resized.
  final bool locked;

  /// An EFI partition other systems boot from (or one that could not be read):
  /// never formatted, deleted or resized.
  final bool foreignEsp;

  bool deleted = false;
  String? mount;
  bool format = false;
  String fs = 'none';

  /// New: the size. Existing: the resize target, null = unchanged.
  int? sizeMiB;
  Set<String> flags = {};
  String label = '', gptName = '';
  List<String> options = [];
  int reserved = 5;

  /// Phase 2a / E: the root's own subvolume list (null = the standard one).
  /// Sent only while this part is a new Btrfs root.
  List<DraftSubvolume>? subvolumes;

  /// Phase 2a / F: LUKS2 under the new file system. Sent only while the part
  /// can be encrypted ([ManualV2Draft.encryptable]) and the build has LUKS.
  bool encrypt = false;

  bool get isEsp => typeGuid == ManualInstallationPlan.espTypeGuid;
  bool get formatted => isNew || format;
  String? get finalFs => formatted ? fs : existingFs;
  bool get protected => locked || foreignEsp;

  /// The i18n key of the reason a protected partition cannot be changed (null
  /// when it is not protected).
  String? get lockKey {
    if (isNew || !protected) return null;
    if (foreignEsp) return 'm2_lock_esp';
    return switch (typeGuid) {
      ManualInstallationPlan.msrTypeGuid => 'm2_lock_msr',
      ManualInstallationPlan.recoveryTypeGuid => 'm2_lock_recovery',
      _ => 'm2_lock_generic',
    };
  }

  DraftPart _copy({int? id}) {
    final c = DraftPart._(
      id: id ?? this.id,
      isNew: isNew,
      number: number,
      startSector: startSector,
      endSector: endSector,
      typeGuid: typeGuid,
      attributesHex: attributesHex,
      name: name,
      existingFs: existingFs,
      locked: locked,
      foreignEsp: foreignEsp,
    );
    return c
      ..deleted = deleted
      ..mount = mount
      ..format = format
      ..fs = fs
      ..sizeMiB = sizeMiB
      ..flags = {...flags}
      ..label = label
      ..gptName = gptName
      ..options = [...options]
      ..reserved = reserved
      ..subvolumes = subvolumes?.map((v) => v.copy()).toList()
      ..encrypt = encrypt;
  }
}

/// A free range of the disk (sectors, inclusive) and the partitions marked
/// deleted that lie in it.
final class FreeGap {
  const FreeGap(this.startSector, this.endSector, this.deleted);
  final int startSector, endSector;
  final List<DraftPart> deleted;
  int sizeBytes(int sector) => (endSector - startSector + 1) * sector;
}

/// One line of the partition list.
final class DraftRow {
  const DraftRow.part(DraftPart this.part) : gap = null;
  const DraftRow.free(FreeGap this.gap) : part = null;
  final DraftPart? part;
  final FreeGap? gap;
  bool get isFree => gap != null;
  int get startSector => part?.startSector ?? gap!.startSector;
}

enum ReqLevel { ok, warn, err, idle }

/// One line of the requirement box; [key] is an i18n key, [params] its values.
final class Req {
  const Req(this.level, this.key, [this.params = const {}]);
  final ReqLevel level;
  final String key;
  final Map<String, String> params;
}

enum FillResult { filled, noSpace }

/// The manual partitioning screen's state without widgets: what the user
/// changed on the scanned table, the free ranges it leaves, the requirement
/// list and the v2 request. The request is built (and canonicalised) by
/// [ManualPlanV2], exactly as the helper will; its errors are the inline
/// validation.
class ManualV2Draft {
  ManualV2Draft({
    required this.snapshot,
    Map<int, ManualCandidate> candidates = const {},
    Set<int> foreignEsps = const {},
    this.luksEnabled = manualV2LuksImplemented,
  }) : _candidates = candidates,
       _foreign = foreignEsps {
    _load();
  }

  final DiskTableSnapshot snapshot;

  /// Phase 2a / F: the build has LUKS (`RO_MANUAL_V2_LUKS`); off, no row is
  /// ever sent encrypted and the UI toggle is disabled ("test aşamasında").
  final bool luksEnabled;
  final Map<int, ManualCandidate> _candidates;
  final Set<int> _foreign;
  final _parts = <DraftPart>[];
  var _next = 1;
  bool _wiped = false;

  /// Bumped by every change: views and caches compare it.
  int version = 0;

  int get sector => snapshot.logicalSectorBytes;
  int get spm => _mib ~/ sector;
  int get diskBytes => snapshot.device.size;

  /// No usable GPT: only a new table can be made.
  bool get tableForced => snapshot is! GptDiskSnapshot;

  /// A new table replaces the scanned one (forced, or asked for).
  bool get newTable => tableForced || _wiped;
  bool get wiped => _wiped;

  List<DraftPart> get parts => List.unmodifiable(_parts);
  DraftPart? byId(int id) => _parts.where((p) => p.id == id).firstOrNull;
  DraftPart? byNumber(int number) =>
      _parts.where((p) => !p.isNew && p.number == number).firstOrNull;

  int get firstUsable {
    if (!newTable) return (snapshot as GptDiskSnapshot).firstUsableSector;
    return 2 + 16384 ~/ sector;
  }

  int get lastUsable {
    if (!newTable) return (snapshot as GptDiskSnapshot).lastUsableSector;
    return diskBytes ~/ sector - 16384 ~/ sector - 2;
  }

  // ---- loading ----

  String? _guessFs(GptPartitionSnapshot p) {
    final candidate = _candidates[p.number];
    // Basic data was not probed before phase 2a / G: keep the NTFS guess
    // unless the probe saw something (or nothing at all).
    if (candidate != null &&
        (p.typeGuid != ManualInstallationPlan.basicDataTypeGuid ||
            candidate.state == ManualCandidateState.known ||
            candidate.state == ManualCandidateState.unrecognized)) {
      return candidate.state == ManualCandidateState.known
          ? candidate.fileSystem
          : null;
    }
    return switch (p.typeGuid) {
      ManualPlanV2Rules.swapTypeGuid => 'swap',
      ManualInstallationPlan.basicDataTypeGuid => 'ntfs',
      _ => null,
    };
  }

  /// The flags an existing entry's type and attributes stand for.
  static Set<String> _flagsOf(GptPartitionSnapshot p) {
    final bits = BigInt.parse(p.attributesHex, radix: 16);
    return {
      if (p.typeGuid == ManualInstallationPlan.espTypeGuid) 'esp',
      if (p.typeGuid == ManualPlanV2Rules.biosBootTypeGuid) 'bios_grub',
      if (p.typeGuid == ManualInstallationPlan.basicDataTypeGuid) 'msftdata',
      if (bits.bitLength > 62 && (bits >> 62) & BigInt.one == BigInt.one)
        'hidden',
      if ((bits >> 2) & BigInt.one == BigInt.one) 'boot',
    };
  }

  void _load() {
    _parts.clear();
    _next = 1;
    _wiped = false;
    for (final p in snapshot.partitions) {
      final isEsp = p.typeGuid == ManualInstallationPlan.espTypeGuid;
      final candidate = _candidates[p.number];
      final unread =
          isEsp &&
          (candidate == null || candidate.state != ManualCandidateState.known);
      _parts.add(
        DraftPart._(
          id: _next++,
          isNew: false,
          number: p.number,
          startSector: p.startSector,
          endSector: p.endSector,
          typeGuid: p.typeGuid,
          attributesHex: p.attributesHex,
          name: p.name ?? '',
          existingFs: _guessFs(p),
          locked:
              int.parse(p.attributesHex[15], radix: 16) & 1 != 0 ||
              p.typeGuid == ManualInstallationPlan.msrTypeGuid ||
              p.typeGuid == ManualInstallationPlan.recoveryTypeGuid,
          foreignEsp: isEsp && (_foreign.contains(p.number) || unread),
        )..flags = _flagsOf(p),
      );
    }
    version++;
  }

  /// Back to the scanned table, every change gone.
  void reset() {
    _load();
  }

  /// "Tüm bölümleri sil": the table is written again, empty.
  void wipe() {
    if (tableForced) {
      _parts.clear();
    } else {
      _parts.clear();
      _wiped = true;
    }
    version++;
  }

  bool get dirty {
    if (_wiped) return true;
    if (tableForced) return _parts.isNotEmpty;
    return _parts.any(
      (p) =>
          p.isNew ||
          p.deleted ||
          p.mount != null ||
          p.format ||
          p.sizeMiB != null,
    );
  }

  // ---- geometry ----

  int _partEnd(DraftPart p) => p.isNew
      ? p.startSector + p.sizeMiB! * spm - 1
      : p.sizeMiB != null
      ? p.startSector + p.sizeMiB! * spm - 1
      : p.endSector;

  /// The end sector the part has in the plan.
  int endOf(DraftPart p) => _partEnd(p);
  int bytesOf(DraftPart p) => (endOf(p) - p.startSector + 1) * sector;

  List<DraftPart> get _occupying {
    final list = _parts.where((p) => !p.deleted).toList()
      ..sort((a, b) => a.startSector.compareTo(b.startSector));
    return list;
  }

  /// Free ranges between the surviving partitions (padding under 16 MiB is
  /// dropped unless a deleted partition lies in it).
  List<FreeGap> get gaps {
    final out = <FreeGap>[];
    var cursor = firstUsable;
    void close(int end) {
      if (end < cursor) return;
      final deleted = [
        for (final p in _parts)
          if (p.deleted && p.startSector >= cursor && p.endSector <= end) p,
      ];
      if (deleted.isNotEmpty || (end - cursor + 1) * sector >= 16 * _mib) {
        out.add(FreeGap(cursor, end, deleted));
      }
    }

    for (final p in _occupying) {
      close(p.startSector - 1);
      cursor = endOf(p) + 1;
    }
    close(lastUsable);
    return out;
  }

  List<DraftRow> get rows {
    final gaps = this.gaps;
    final out = <DraftRow>[
      for (final p in _occupying) DraftRow.part(p),
      for (final g in gaps) DraftRow.free(g),
    ]..sort((a, b) => a.startSector.compareTo(b.startSector));
    return out;
  }

  /// MiB range a new partition can take in [gap]: aligned start, size.
  (int startMiB, int sizeMiB) gapMiB(FreeGap gap) {
    final start = (gap.startSector + spm - 1) ~/ spm;
    final end = (gap.endSector + 1) ~/ spm;
    return (start, end > start ? end - start : 0);
  }

  /// How far [p] may grow, in MiB (its own size included): up to the next
  /// partition or the end of the usable range.
  int maxMiB(DraftPart p) {
    var limit = lastUsable + 1;
    for (final o in _occupying) {
      if (!identical(o, p) && o.startSector > p.startSector) {
        limit = o.startSector;
        break;
      }
    }
    return (limit - p.startSector) ~/ spm;
  }

  /// The smallest size [p] may be given.
  int minMiB(DraftPart p) {
    final fs = p.finalFs ?? 'none';
    var need = fs == 'vfat' && sector == 4096
        ? ManualPlanV2Rules.vfat4kMinimumMib
        : ManualPlanV2Rules.fsMinimumMib[fs] ?? 1;
    final role = ManualPlanV2Rules.roleMinimumMib[p.mount];
    if (role != null && role > need) need = role;
    return need;
  }

  // ---- edits ----

  /// Marks [p] deleted (an existing one) or removes it (a new one).
  bool delete(DraftPart p) {
    if (p.protected && !p.isNew) return false;
    if (p.isNew) {
      _parts.remove(p);
    } else {
      p
        ..deleted = true
        ..mount = null
        ..format = false
        ..sizeMiB = null;
    }
    version++;
    return true;
  }

  void undoDelete(DraftPart p) {
    if (!p.deleted) return;
    p.deleted = false;
    version++;
  }

  /// Makes a new partition at the start of [gap]; null if no whole MiB fits.
  DraftPart? add(
    FreeGap gap, {
    required int sizeMiB,
    String? mount,
    String? fs,
    Set<String> flags = const {},
  }) {
    final (start, room) = gapMiB(gap);
    if (room < 1 || sizeMiB < 1 || sizeMiB > room) return null;
    final p = DraftPart._(
      id: _next++,
      isNew: true,
      startSector: start * spm,
      endSector: (start + sizeMiB) * spm - 1,
    );
    p
      ..sizeMiB = sizeMiB
      ..mount = mount
      ..fs = fs ?? autoFileSystem(mount)
      ..flags = {...flags}
      ..format = true;
    normalise(p);
    _parts.add(p);
    version++;
    return p;
  }

  /// Applies the invariants the model enforces, so a panel choice can never
  /// build an impossible request: mount-driven file system and flags.
  void normalise(DraftPart p) {
    final mount = p.mount;
    if (!p.formatted) {
      // A kept partition keeps its file system: the mount must suit it, else
      // it is formatted.
      final fs = p.existingFs;
      final ok =
          fs != null &&
          !p.protected &&
          (mount == null ||
              (ManualPlanV2Rules.mountFileSystems[mount] ??
                      ManualPlanV2Rules.customFileSystems)
                  .contains(fs));
      if (!ok && mount != null && !p.protected) {
        p
          ..format = true
          ..fs = autoFileSystem(mount);
      }
    }
    if (p.formatted) {
      final allowed = fileSystemsFor(mount);
      if (!allowed.contains(p.fs)) p.fs = autoFileSystem(mount);
      if (mount == '/boot/efi') p.flags.add('esp');
      if (mount != null && mount != '/boot/efi') p.flags.remove('esp');
      if (p.fs != 'vfat') p.flags.remove('esp');
      if (p.flags.contains('bios_grub')) {
        if (mount == null) {
          p.fs = 'none';
          p.flags.remove('esp');
          p.flags.remove('msftdata');
        } else {
          p.flags.remove('bios_grub');
        }
      }
      if (p.flags.contains('esp')) p.flags.remove('msftdata');
      if (p.fs == 'swap' ||
          mount == '/' ||
          mount == '/boot' ||
          mount == '/boot/efi') {
        p.flags.remove('msftdata');
      }
      if (p.fs != 'ext4') p.reserved = 5;
    }
    if (p.mount == null || p.mount == 'swap') p.options = [];
    if (!p.isNew && p.format) p.sizeMiB = null;
  }

  /// A copy of [p] the edit panel may change freely; [commit] applies it.
  DraftPart scratchOf(DraftPart p) => p._copy();

  /// A new partition at the start of [gap] for the panel, not yet in the
  /// draft: the first missing role is suggested, as the prototype does.
  DraftPart scratchNew(FreeGap gap) {
    final (start, room) = gapMiB(gap);
    final live = _final;
    bool has(String m) => live.any((p) => p.mount == m);
    final mount = !has('/boot/efi')
        ? '/boot/efi'
        : !has('/')
        ? '/'
        : !has('/boot')
        ? '/boot'
        : !has('/home')
        ? '/home'
        : null;
    final p = DraftPart._(
      id: -1,
      isNew: true,
      startSector: start * spm,
      endSector: (start + (room < 1 ? 1 : room)) * spm - 1,
    );
    p
      ..format = true
      ..mount = mount
      ..fs = autoFileSystem(mount)
      ..sizeMiB = defaultSizeMiB(mount, room);
    normalise(p);
    return p;
  }

  /// The size a new partition for [mount] starts with (MiB), at most [room].
  static int defaultSizeMiB(String? mount, int room) {
    final want = switch (mount) {
      '/boot/efi' => 600,
      '/boot' => manualV2BootMiB,
      'swap' => 4096,
      '/var' => 20480,
      '/tmp' => 5120,
      _ => room,
    };
    return want < room ? want : room;
  }

  /// Applies an edited [scratch]: onto the part with its id, or as a new part.
  DraftPart? commit(DraftPart scratch) {
    normalise(scratch);
    if (scratch.id < 0) {
      final copy = scratch._copy(id: _next++);
      if (copy.sizeMiB == null || copy.sizeMiB! < 1) return null;
      copy.endSector = copy.startSector + copy.sizeMiB! * spm - 1;
      _parts.add(copy);
      version++;
      return copy;
    }
    final target = byId(scratch.id);
    if (target == null) return null;
    target
      ..mount = scratch.mount
      ..format = scratch.format
      ..fs = scratch.fs
      ..sizeMiB = scratch.sizeMiB
      ..flags = {...scratch.flags}
      ..label = scratch.label
      ..gptName = scratch.gptName
      ..options = [...scratch.options]
      ..reserved = scratch.reserved
      ..subvolumes = scratch.subvolumes?.map((v) => v.copy()).toList()
      ..encrypt = scratch.encrypt;
    if (target.isNew) target.endSector = endOf(target);
    version++;
    return target;
  }

  /// Sets the resize target of an existing partition, clamped; [mib] equal to
  /// the current size clears it.
  void setSize(DraftPart p, int mib) {
    if (p.isNew) {
      p.sizeMiB = mib.clamp(1, maxMiB(p));
      p.endSector = endOf(p);
    } else {
      final length = p.endSector - p.startSector + 1;
      p.sizeMiB = mib * spm == length ? null : mib;
    }
    version++;
  }

  /// Whether an existing partition may be shrunk / grown.
  bool canShrink(DraftPart p) =>
      !p.isNew &&
      !p.protected &&
      !p.format &&
      p.existingFs != null &&
      ManualPlanV2Rules.shrinkable.contains(p.existingFs) &&
      (ManualPlanV2Rules.resizeTypes[p.existingFs]?.contains(p.typeGuid) ??
          false);
  bool canGrow(DraftPart p) =>
      !p.isNew &&
      !p.protected &&
      !p.format &&
      p.existingFs != null &&
      (ManualPlanV2Rules.resizeTypes[p.existingFs]?.contains(p.typeGuid) ??
          false) &&
      maxMiB(p) * spm > p.endSector - p.startSector + 1;

  bool isShrunk(DraftPart p) =>
      !p.isNew && !p.deleted && p.sizeMiB != null && endOf(p) < p.endSector;
  bool isGrown(DraftPart p) =>
      !p.isNew && !p.deleted && p.sizeMiB != null && endOf(p) > p.endSector;

  /// "Öneri ile doldur": ESP (an existing one is reused, else a new
  /// 600 MiB), /boot ([manualV2BootMiB]) and / in the rest of the largest free
  /// range. New partitions and the old partitions' mounts at /, /boot and
  /// /boot/efi are dropped first; deletions stay, and so does what the user
  /// chose for an old partition elsewhere (a kept /home, a data partition).
  FillResult fillRecommended({bool newEsp = false}) {
    _parts.removeWhere((p) => p.isNew);
    for (final p in _parts) {
      // What the user decided about an old partition outside the suggested
      // places (a kept /home, a data partition, a swap) stays; the places
      // the suggestion fills itself start over.
      if (!p.isNew &&
          !p.deleted &&
          p.mount != null &&
          !const {'/', '/boot', '/boot/efi'}.contains(p.mount)) {
        continue;
      }
      p
        ..mount = null
        ..format = false
        ..sizeMiB = null;
    }
    DraftPart? esp;
    if (!newEsp) {
      for (final p in _parts) {
        if (p.isEsp &&
            !p.deleted &&
            p.existingFs == 'vfat' &&
            (p.endSector - p.startSector + 1) * sector >= 100 * _mib) {
          esp = p;
          break;
        }
      }
    }
    final needMiB =
        (esp == null ? 600 : 0) + manualV2BootMiB + manualV2RootFloorMiB;
    FreeGap? best;
    var bestRoom = 0;
    for (final g in gaps) {
      final room = gapMiB(g).$2;
      if (room > bestRoom) {
        best = g;
        bestRoom = room;
      }
    }
    if (best == null || bestRoom < needMiB) {
      version++;
      return FillResult.noSpace;
    }
    esp?.mount = '/boot/efi';
    var (start, room) = gapMiB(best);
    void put(int size, String mount) {
      final p = DraftPart._(
        id: _next++,
        isNew: true,
        startSector: start * spm,
        endSector: (start + size) * spm - 1,
      );
      p
        ..sizeMiB = size
        ..mount = mount
        ..fs = autoFileSystem(mount)
        ..format = true;
      normalise(p);
      _parts.add(p);
      start += size;
      room -= size;
    }

    if (esp == null) put(600, '/boot/efi');
    put(manualV2BootMiB, '/boot');
    put(room, '/');
    version++;
    return FillResult.filled;
  }

  /// An old /home worth offering: an unmounted Linux partition of a known file
  /// system whose label or GPT name says "home".
  DraftPart? get oldHome {
    for (final p in _parts) {
      if (p.isNew || p.deleted || p.mount != null || p.protected || p.isEsp) {
        continue;
      }
      if (!const {'ext4', 'btrfs', 'xfs'}.contains(p.existingFs)) continue;
      final label = _candidates[p.number]?.label ?? '';
      if (RegExp(
        'home',
        caseSensitive: false,
      ).hasMatch('${sanitizeDiskText(p.name)} ${sanitizeDiskText(label)}')) {
        return p;
      }
    }
    return null;
  }

  // ---- request ----

  String _fsOf(DraftPart p) => p.finalFs ?? 'none';

  Map<String, dynamic>? _op(DraftPart p) {
    final mount = p.mount;
    if (p.isNew) {
      return {
        'kind': 'create',
        'startMiB': p.startSector ~/ spm,
        'sizeMiB': p.sizeMiB,
        'fileSystem': p.fs,
        'mountPoint': mount,
        'label': p.label.isEmpty ? null : p.label,
        'mountOptions': [...p.options],
        'gptName': p.gptName.isEmpty ? null : p.gptName,
        'flags': p.flags.toList(),
        'reservedPercent': p.fs == 'ext4' ? p.reserved : null,
        if (encrypts(p)) 'encrypt': true,
      };
    }
    if (p.deleted) return {'kind': 'delete', 'number': p.number};
    if (p.format) {
      return {
        'kind': 'format',
        'number': p.number,
        'fileSystem': p.fs,
        'mountPoint': mount,
        'label': p.label.isEmpty ? null : p.label,
        'mountOptions': [...p.options],
        'gptName': p.gptName.isEmpty ? null : p.gptName,
        'flags': p.flags.toList(),
        'reservedPercent': p.fs == 'ext4' ? p.reserved : null,
        if (encrypts(p)) 'encrypt': true,
      };
    }
    if (p.sizeMiB != null) {
      return {
        'kind': 'resize',
        'number': p.number,
        'sizeMiB': p.sizeMiB,
        'fileSystem': _fsOf(p),
        'mountPoint': mount,
        'mountOptions': [...p.options],
      };
    }
    if (mount != null) {
      return {
        'kind': 'keep',
        'number': p.number,
        'fileSystem': _fsOf(p),
        'mountPoint': mount,
        'mountOptions': [...p.options],
      };
    }
    return null;
  }

  Map<String, dynamic> get requestJson {
    final root = _final.where((p) => p.mount == '/').firstOrNull;
    final list = root != null && subvolumesEditable(root)
        ? root.subvolumes
        : null;
    return {
      'schemaVersion': 2,
      'mode': 'manual',
      'newTable': newTable,
      'operations': [
        for (final p in _parts)
          if (!(newTable && !p.isNew)) ?_op(p),
      ],
      if (list != null) 'subvolumes': [for (final v in list) v.json],
    };
  }

  // ---- LUKS encryption (phase 2a / F) ----

  /// A part that can be encrypted: a new (created or formatted) Btrfs, ext4
  /// or XFS file system with a mount point other than /boot (the ESP and
  /// swap have other file systems; encrypted swap is not offered).
  bool encryptable(DraftPart p) =>
      p.formatted &&
      ManualPlanV2Rules.encryptFileSystems.contains(p.fs) &&
      p.mount != null &&
      p.mount != '/boot';

  /// [p] is sent encrypted.
  bool encrypts(DraftPart p) => luksEnabled && p.encrypt && encryptable(p);

  /// Mount points of the parts that are sent encrypted (none: no passphrase
  /// is asked).
  List<String> get encryptedMounts => [
    for (final p in _final)
      if (!(newTable && !p.isNew) && encrypts(p)) p.mount!,
  ];

  // ---- Btrfs subvolumes (phase 2a / E) ----

  /// The subvolume list is editable for a new (created or formatted) Btrfs
  /// root only; a kept root keeps the standard list (and is refused anyway).
  bool subvolumesEditable(DraftPart p) =>
      p.mount == '/' && p.formatted && p.fs == 'btrfs';

  /// Mount points of the other partitions of the draft (not [p], not swap).
  Set<String> _partitionMounts(DraftPart p) => {
    for (final o in _final)
      if (o.id != p.id && o.mount != null && o.mount != 'swap') o.mount!,
  };

  /// What the install creates without an edited list: the standard
  /// subvolumes minus those a partition's mount point covers.
  List<DraftSubvolume> standardSubvolumes(DraftPart p) {
    final mounts = _partitionMounts(p)..remove('/');
    return [
      for (final MapEntry(key: name, value: path)
          in StandardStorageLayout.subvolumes.entries)
        if (path == '/' ||
            !mounts.any((m) => path == m || path.startsWith('$m/')))
          DraftSubvolume(name, path, null),
    ];
  }

  List<DraftSubvolume> subvolumesOf(DraftPart p) =>
      p.subvolumes ?? standardSubvolumes(p);

  /// [p]'s own list, made from the standard one on the first edit.
  List<DraftSubvolume> editSubvolumes(DraftPart p) =>
      p.subvolumes ??= standardSubvolumes(p);

  void resetSubvolumes(DraftPart p) {
    p.subvolumes = null;
    version++;
  }

  /// Row index -> i18n key of what is wrong with it (the model refuses the
  /// whole list; this says which row). `root` (row 0) is fixed.
  Map<int, String> subvolumeProblems(DraftPart p) {
    final list = subvolumesOf(p);
    final parts = _partitionMounts(p)..remove('/');
    final names = <String>{}, mounts = <String>{};
    final out = <int, String>{};
    for (var i = 0; i < list.length; i++) {
      final v = list[i];
      final isRoot = v.name == 'root' && i == 0;
      if (!isRoot &&
          (v.name == 'root' ||
              !RegExp(
                '^(?:${ManualPlanV2Rules.subvolumeName})\$',
              ).hasMatch(v.name) ||
              names.contains(v.name))) {
        out[i] = 'm2_sv_err_name';
      }
      names.add(v.name);
      if (isRoot) continue;
      String? mount;
      try {
        mount = canonicalMountPoint((v.mount ?? '').trim());
      } on ManualPlanV2Error {
        out[i] ??= 'm2_sv_err_mount';
        continue;
      }
      // G/E review E3: the handoff carries names only, so a standard name
      // lives only at its standard mount point (never elsewhere/unmounted).
      final standard = ManualPlanV2Rules.standardSubvolumes[v.name];
      if (standard != null && standard != mount) {
        out[i] ??= 'm2_sv_err_std';
        continue;
      }
      if (mount == null) continue;
      if (mount == '/' ||
          mount == 'swap' ||
          ManualPlanV2Rules.subvolumeReserved.contains(mount) ||
          !mounts.add(mount)) {
        out[i] ??= 'm2_sv_err_mount';
      } else if (parts.any((m) => mount == m || mount!.startsWith('$m/'))) {
        out[i] ??= 'm2_sv_err_part';
      }
    }
    return out;
  }

  /// The resolved plan, or the model's error code in [error].
  ({ManualPlanV2? plan, String? error}) build() {
    try {
      return (
        plan: ManualPlanV2.build(snapshot: snapshot.json, request: requestJson),
        error: null,
      );
    } on ManualPlanV2Error catch (e) {
      return (plan: null, error: e.code);
    }
  }

  // ---- requirements ----

  /// Existing Linux data / Basic data partitions on which the probe found no
  /// signature at all (blkid empty): plain dm-crypt and VeraCrypt have no
  /// header and look exactly like that (phase 2a / G). Unknown or busy rows are
  /// not "no signature".
  Set<int> get unsignedNumbers => {
    if (snapshot is GptDiskSnapshot)
      for (final p in (snapshot as GptDiskSnapshot).partitions)
        if ((p.typeGuid == ManualInstallationPlan.rootTypeGuid ||
                p.typeGuid == ManualInstallationPlan.basicDataTypeGuid) &&
            _candidates[p.number]?.state == ManualCandidateState.unrecognized)
          p.number,
  };

  /// [unsignedNumbers] the draft deletes or formats (a new table erases them
  /// all), in number order: the non-blocking dm-crypt/VeraCrypt warning.
  List<int> get unsignedErased {
    final kept = {
      for (final p in _final)
        if (!p.isNew && !p.format) p.number!,
    };
    return [
      for (final n in unsignedNumbers)
        if (!kept.contains(n)) n,
    ]..sort();
  }

  String _partName(int number) {
    final disk = snapshot.device.path;
    return '$disk${RegExp(r'[0-9]$').hasMatch(disk) ? 'p' : ''}$number';
  }

  /// Numbers of existing partitions the draft keeps (unformatted, maybe
  /// resized) at a mount point other than /boot/efi: the only rows the helper
  /// refuses for an OS tree or EFI loaders they hold (G1/G4), so its refusal
  /// text for them is not about erasing.
  Set<int> get keptMountedNumbers => {
    for (final p in _final)
      if (!p.isNew &&
          !p.format &&
          p.mount != null &&
          p.mount != 'swap' &&
          p.mount != '/boot/efi')
        p.number!,
  };

  List<DraftPart> get _final => [
    for (final p in _parts)
      if (!p.deleted && !(newTable && !p.isNew)) p,
  ];

  /// The requirement box: blocking errors, soft warnings and passed checks.
  List<Req> requirements({
    String? buildError,
    String passphrase = '',
    String passphraseAgain = '',
  }) {
    final items = <Req>[];
    void add(ReqLevel l, String k, [Map<String, String> p = const {}]) =>
        items.add(Req(l, k, p));
    final parts = _final;
    bool mounted(DraftPart p) => p.mount != null;
    final byMount = <String, List<DraftPart>>{};
    for (final p in parts.where(mounted)) {
      if (p.mount != 'swap') (byMount[p.mount!] ??= []).add(p);
    }
    final root = byMount['/']?.firstOrNull;
    final efi = byMount['/boot/efi']?.firstOrNull;
    final sizeOf = bytesOf;
    String gb(int bytes) => '$bytes';
    root == null
        ? add(ReqLevel.err, 'm2_req_root_err')
        : add(ReqLevel.ok, 'm2_req_root_ok', {
            'bytes': gb(sizeOf(root)),
            'fs': _fsOf(root),
          });
    efi == null
        ? add(ReqLevel.err, 'm2_req_esp_err')
        : add(ReqLevel.ok, 'm2_req_esp_ok', {
            'bytes': gb(sizeOf(efi)),
            'fs': _fsOf(efi),
          });
    final dup = [
      for (final e in byMount.entries)
        if (e.value.length > 1) e.key,
    ];
    dup.isEmpty
        ? add(ReqLevel.ok, 'm2_req_dup_ok')
        : add(ReqLevel.err, 'm2_req_dup_err', {'mounts': dup.join(', ')});
    DraftPart? small;
    var need = 0;
    for (final p in parts) {
      if (!p.formatted && p.sizeMiB == null) continue;
      final min = minMiB(p);
      if (bytesOf(p) < min * _mib) {
        small = p;
        need = min;
        break;
      }
    }
    small == null
        ? add(ReqLevel.ok, 'm2_req_small_ok')
        : add(ReqLevel.err, 'm2_req_small_err', {
            'bytes': gb(bytesOf(small)),
            'need': '$need',
            'mount': small.mount ?? '',
          });
    if (buildError != null &&
        !const {
          'no_root',
          'no_esp',
          'duplicate_mount',
          'below_minimum',
          'below_kept',
          'esp_mount',
          'subvolumes',
          'subvolume_mount',
          'subvolumes_root',
          'encrypt_boot',
        }.contains(buildError)) {
      add(ReqLevel.err, 'm2_req_build_err', {'code': buildError});
    }
    // Phase 2a / F: what encryption needs: a separate, plain /boot under an
    // encrypted root, and one passphrase (twice, printable ASCII, >= 8).
    final encrypted = encryptedMounts;
    if (encrypted.isNotEmpty) {
      add(ReqLevel.ok, 'm2_req_luks_ok', {'mounts': encrypted.join(', ')});
      if (buildError == 'encrypt_boot' ||
          encrypted.contains('/') && !byMount.containsKey('/boot')) {
        add(ReqLevel.err, 'm2_req_luks_boot_err');
      }
      if (!ManualV2Luks.validPassphrase(passphrase)) {
        add(ReqLevel.err, 'm2_req_luks_pass_err', {
          'min': '${ManualV2Luks.minimumLength}',
        });
      } else if (passphrase != passphraseAgain) {
        add(ReqLevel.err, 'm2_req_luks_match_err');
      } else if (ManualV2Luks.weakPassphrase(passphrase)) {
        add(ReqLevel.warn, 'm2_req_luks_weak_warn');
      }
    }
    // Phase 2a / E: the root's own subvolume list.
    if (buildError == 'subvolume_mount' && root != null) {
      final parts = _partitionMounts(root)..remove('/');
      add(ReqLevel.err, 'm2_req_subvolmount_err', {
        'mounts': [
          for (final v in subvolumesOf(root))
            if (v.json['mountPoint'] case final String m
                when m != '/' &&
                    parts.any((p) => m == p || m.startsWith('$p/')))
              m,
        ].join(', '),
      });
    } else if (buildError == 'subvolumes' || buildError == 'subvolumes_root') {
      add(ReqLevel.err, 'm2_req_subvol_err');
    }
    if (root != null && subvolumesEditable(root) && root.subvolumes != null) {
      // Btrfs Manager and roll-back expect the standard names at their
      // standard places: a missing one is only a warning (a moved one is
      // refused by the model, G/E review E3).
      final own = {for (final v in root.subvolumes!) v.name};
      final missing = [
        for (final v in standardSubvolumes(root))
          if (v.name != 'root' && !own.contains(v.name)) v.name,
      ];
      if (missing.isNotEmpty) {
        add(ReqLevel.warn, 'm2_req_subvol_warn', {'names': missing.join(', ')});
      }
    }
    // A root below the preflight floor blocks (the install would refuse it
    // after the dialog). Phase 2a / C: without a separate /boot the kernels
    // live on the root, which then holds the /boot budget too (the
    // preflight adds both), and the missing /boot is only a warning.
    final separateBoot = byMount.containsKey('/boot');
    final rootFloorMiB =
        manualV2RootFloorMiB + (separateBoot ? 0 : manualV2BootMiB);
    if (root == null) {
      add(ReqLevel.idle, 'm2_req_btrfs_idle');
      add(ReqLevel.idle, 'm2_req_rootfloor_idle', {
        'need': '${manualV2RootFloorMiB ~/ 1024}',
      });
      add(ReqLevel.idle, 'm2_req_boot_idle');
    } else {
      _fsOf(root) == 'btrfs'
          ? add(ReqLevel.ok, 'm2_req_btrfs_ok')
          : add(ReqLevel.warn, 'm2_req_btrfs_warn');
      sizeOf(root) < rootFloorMiB * _mib
          ? add(ReqLevel.err, 'm2_req_rootfloor_err', {
              'bytes': gb(sizeOf(root)),
              'need': '${rootFloorMiB ~/ 1024}',
            })
          : add(ReqLevel.ok, 'm2_req_rootfloor_ok', {
              'need': '${rootFloorMiB ~/ 1024}',
            });
      separateBoot
          ? add(ReqLevel.ok, 'm2_req_boot_ok')
          : add(ReqLevel.warn, 'm2_req_boot_warn');
      // Review decision (a): the install keeps the boot menu visible for a
      // Btrfs root without a separate /boot (StageContext.bootMenuHiddenApplied).
      if (!separateBoot && _fsOf(root) == 'btrfs') {
        add(ReqLevel.warn, 'm2_req_bootmenu_warn');
      }
    }
    if (efi == null) {
      add(ReqLevel.idle, 'm2_req_espfree_idle');
    } else if (!efi.formatted && bytesOf(efi) < 200 * _mib) {
      add(ReqLevel.warn, 'm2_req_espfree_warn', {'bytes': gb(sizeOf(efi))});
    } else {
      add(ReqLevel.ok, 'm2_req_espfree_ok');
    }
    // An existing partition kept unformatted as /, /boot or /var: Phase 2a /
    // D, a warning (the helper admits it only when it proves it empty); a
    // resized one there stays blocking (manualV2TargetProblem kept_system).
    // Elsewhere (/tmp, /usr, /etc) a warning as before.
    List<DraftPart> keptAt(Set<String> mounts) => [
      for (final p in parts)
        if (!p.isNew &&
            !p.format &&
            p.mount != null &&
            mounts.contains(p.mount))
          p,
    ];
    String listOf(List<DraftPart> l) =>
        [for (final p in l) '${p.number} → ${p.mount}'].join(', ');
    final system = keptAt(ManualPlanV2Rules.emptyProofMountPoints);
    final blocked = [
      for (final p in system)
        if (p.sizeMiB != null) p,
    ];
    final empty = [
      for (final p in system)
        if (p.sizeMiB == null) p,
    ];
    final warned = keptAt(const {'/tmp', '/usr', '/etc'});
    if (blocked.isNotEmpty) {
      add(ReqLevel.err, 'm2_req_kept_err', {'parts': listOf(blocked)});
    }
    if (empty.isNotEmpty) {
      add(ReqLevel.warn, 'm2_req_keptsys_warn', {'parts': listOf(empty)});
    }
    // G4 (plan rule esp_mount): a kept EFI partition only as /boot/efi.
    final espElsewhere = [
      for (final p in parts)
        if (!p.isNew &&
            !p.format &&
            p.isEsp &&
            p.mount != null &&
            p.mount != '/boot/efi')
          p,
    ];
    if (espElsewhere.isNotEmpty) {
      add(ReqLevel.err, 'm2_req_espmount_err', {'parts': listOf(espElsewhere)});
    }
    // G3 (plan rule below_kept): nothing mounted inside a kept partition
    // (a kept / or /boot is m2_req_kept_err above).
    final keptMounts = [
      for (final p in parts)
        if (!p.isNew &&
            !p.format &&
            p.mount != null &&
            !const {'swap', '/', '/boot'}.contains(p.mount))
          p.mount!,
    ];
    final inside = [
      for (final p in parts)
        if (p.mount != null &&
            p.mount != 'swap' &&
            keptMounts.any((k) => p.mount!.startsWith('$k/')))
          p.mount!,
    ];
    if (inside.isNotEmpty) {
      add(ReqLevel.err, 'm2_req_belowkept_err', {'mounts': inside.join(', ')});
    }
    // G2: a new separate file system must hold what the copy puts there.
    for (final p in parts) {
      if (!p.formatted ||
          p.mount == null ||
          _notCopiedInto.contains(p.mount) ||
          p.fs == 'swap' ||
          p.fs == 'none') {
        continue;
      }
      final need = manualV2CopiedMiB[p.mount] ?? manualV2CopiedReserveMiB;
      if (bytesOf(p) < need * _mib) {
        add(ReqLevel.err, 'm2_req_copied_err', {
          'mount': p.mount!,
          'bytes': gb(bytesOf(p)),
          'need': '$need',
        });
        break;
      }
    }
    final unsigned = unsignedErased;
    if (unsigned.isNotEmpty) {
      add(ReqLevel.warn, 'm2_req_nosig_warn', {
        'parts': unsigned.map(_partName).join(', '),
      });
    }
    warned.isEmpty && system.isEmpty
        ? add(ReqLevel.ok, 'm2_req_kept_ok')
        : warned.isEmpty
        ? null
        : add(ReqLevel.warn, 'm2_req_kept_warn', {'parts': listOf(warned)});
    return items;
  }
}
