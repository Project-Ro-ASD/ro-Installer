import '../../models/manual_plan_v2.dart';
import '../../models/manual_v2_selection.dart';
import '../../state/installer_state.dart';
import '../format.dart';
import 'manual_v2_draft.dart';
import 'summary_view.dart';

/// "/dev/vda3", "/dev/nvme0n1p3".
String manualV2PartName(String disk, int number) =>
    '$disk${RegExp(r'[0-9]$').hasMatch(disk) ? 'p' : ''}$number';

String manualV2MountText(InstallerState s, String? mount) =>
    mount ?? s.t('m2_mount_none');

String manualV2FsText(String fs) => switch (fs) {
  'vfat' => 'FAT32',
  'btrfs' => 'Btrfs',
  'ext4' => 'ext4',
  'xfs' => 'XFS',
  'ntfs' => 'NTFS',
  'swap' => 'swap',
  _ => '—',
};

/// Whether the plan deletes, formats, shrinks or rewrites something (or
/// erases a detected system): what the erase tick and the red lines cover.
bool manualV2Risky(ManualV2Selection selection) {
  final plan = selection.plan;
  return plan.newTable ||
      plan.removed.isNotEmpty ||
      selection.erasedSystems.isNotEmpty ||
      plan.partitions.any(
        (p) =>
            p.operation == ManualV2Kind.format ||
            (p.operation == ManualV2Kind.resize &&
                p.endSector < (p.oldEndSector ?? 0)),
      );
}

/// Every operation of a manual v2 plan, one line each: new table, deletes,
/// formats, shrinks (red), creates, grows, kept partitions, and the systems
/// the helper said are erased (red). Disk names are sanitised.
List<SummaryLine> manualV2Lines(InstallerState s, ManualV2Selection selection) {
  final plan = selection.plan;
  final disk = plan.snapshot.device.path;
  final sector = plan.snapshot.logicalSectorBytes;
  String size(int a, int b) => formatGb((b - a + 1) * sector);
  String name(int n) => manualV2PartName(disk, n);
  final lines = <SummaryLine>[SummaryLine(SummaryTone.info, disk)];
  // The systems the helper says are erased, by partition number: a line that
  // deletes, formats or shrinks that partition carries the system with it
  // instead of a second red line for the same partition.
  final erasedBy = {
    for (final e in selection.erasedSystems)
      if (e.number != 0) e.number: e,
  };
  final merged = <int>{};
  String withSystem(int number, String line) {
    final e = erasedBy[number];
    if (e == null) return line;
    merged.add(number);
    return '$line — ${s.t('m2_sum_os_${e.kind}')}';
  }

  if (plan.newTable) {
    lines.add(SummaryLine(SummaryTone.erase, s.t('m2_sum_newtable')));
  }
  for (final p in plan.removed) {
    final label = sanitizeDiskText(p.name ?? '');
    lines.add(
      SummaryLine(
        SummaryTone.erase,
        withSystem(
          p.number,
          plan.newTable
              ? s.t('m2_sum_removed', {
                  'part': name(p.number),
                  'size': size(p.startSector, p.endSector),
                })
              : s.t('m2_sum_delete', {
                  'part': name(p.number),
                  'size': size(p.startSector, p.endSector),
                  'name': label.isEmpty ? '' : ' “$label”',
                }),
        ),
      ),
    );
  }
  for (final p in plan.partitions) {
    final params = {
      'part': name(p.number),
      'size': size(p.startSector, p.endSector),
      'fs': manualV2FsText(p.fileSystem),
      'mount': manualV2MountText(s, p.mountPoint),
    };
    switch (p.operation) {
      case ManualV2Kind.create:
        // A new partition is not "/dev/vda3" (an old one may have had that
        // number): it is named as new.
        lines.add(
          SummaryLine(
            SummaryTone.ro,
            s.t('m2_sum_create', {
              ...params,
              'part': s.t('m2_sum_newpart', {
                'short': name(p.number).replaceFirst('/dev/', ''),
              }),
            }),
          ),
        );
      case ManualV2Kind.format:
        lines.add(
          SummaryLine(
            SummaryTone.erase,
            withSystem(p.number, s.t('m2_sum_format', params)),
          ),
        );
      case ManualV2Kind.resize:
        final shrink = p.endSector < p.oldEndSector!;
        final from = size(p.startSector, p.oldEndSector!);
        lines.add(
          SummaryLine(
            shrink ? SummaryTone.erase : SummaryTone.info,
            shrink
                ? withSystem(
                    p.number,
                    s.t('m2_sum_shrink', {
                      ...params,
                      'from': from,
                      'to': params['size']!,
                    }),
                  )
                : s.t('m2_sum_grow', {
                    ...params,
                    'from': from,
                    'to': params['size']!,
                  }),
          ),
        );
      case ManualV2Kind.keep:
        // Phase 2a / D: kept at /, /boot or /var only when proven empty.
        final empty = ManualPlanV2Rules.emptyProofMountPoints.contains(
          p.mountPoint,
        );
        lines.add(
          SummaryLine(
            SummaryTone.keep,
            s.t(empty ? 'm2_sum_keep_empty' : 'm2_sum_keep', params),
          ),
        );
      case ManualV2Kind.delete:
        break;
    }
  }
  // Phase 2a / E: the root's own subvolume list (the standard one is not
  // repeated here).
  final subvolumes = plan.subvolumes;
  if (subvolumes != null) {
    lines.add(
      SummaryLine(
        SummaryTone.ro,
        s.t('m2_sum_subvols', {
          'list': [
            for (final v in subvolumes)
              '${v.name} → ${v.mountPoint ?? '—'}'
                  '${switch (v.compress) {
                    null => '',
                    'none' => ' (${s.t('m2_sv_compress_none')})',
                    final c => ' ($c)',
                  }}',
          ].join(', '),
        }),
      ),
    );
  }
  // Phase 2a / F: encrypted file systems (mount points only; the passphrase
  // is never shown).
  final encrypted = [
    for (final p in plan.partitions)
      if (p.encrypt) p.mountPoint!,
  ];
  if (encrypted.isNotEmpty) {
    lines.add(
      SummaryLine(
        SummaryTone.ro,
        s.t('m2_sum_luks', {'mounts': encrypted.join(', ')}),
      ),
    );
  }
  // D2: the old system's EFI/fedora on the kept ESP is rewritten in place.
  if (selection.reusesEspFedora) {
    final esp = plan.partitions.where(
      (p) => p.operation == ManualV2Kind.keep && p.mountPoint == '/boot/efi',
    );
    if (esp.isNotEmpty) {
      lines.add(
        SummaryLine(
          SummaryTone.erase,
          s.t('m2_sum_esp_fedora', {'part': name(esp.first.number)}),
        ),
      );
    }
  }
  // Phase 2a / G: nothing recognised there; may be dm-crypt or VeraCrypt.
  for (final n in selection.unsignedErased) {
    lines.add(
      SummaryLine(SummaryTone.erase, s.t('m2_sum_nosig', {'part': name(n)})),
    );
  }
  for (final e in selection.erasedSystems) {
    if (merged.contains(e.number)) continue;
    lines.add(
      SummaryLine(
        SummaryTone.erase,
        s.t('m2_sum_erased_${e.kind}', {
          'part': e.number == 0 ? disk : name(e.number),
        }),
      ),
    );
  }
  return lines;
}
