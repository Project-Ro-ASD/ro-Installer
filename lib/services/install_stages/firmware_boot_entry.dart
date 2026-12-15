/// The installed system's own UEFI firmware entry (Faz 1 F1-H): the label the
/// firmware boot menu shows is "Ro-ASD". The loader path stays Fedora's signed
/// shim in `EFI/fedora`, which the system's packages own and update.
library;

const roAsdBootLabel = 'Ro-ASD';
const roAsdLoaderPath = r'\EFI\fedora\shimx64.efi';

/// Labels under which Fedora's tools (Anaconda, shim's fallback reading the
/// stock `BOOTX64.CSV`) or an earlier install created an entry for the same
/// loader. Compared ignoring case.
const _ownLabels = {'fedora', 'fedora linux', 'ro-asd'};

final _entryLine = RegExp(r'^Boot([0-9A-Fa-f]{4})[* ] (.*?)\t(.*)$');

/// Exactly `\EFI\fedora\shimx64.efi` below a GPT partition, in both
/// efibootmgr path styles, with nothing after it: an entry with load options
/// (arguments) is never taken for one of ours.
final _ownLoader = RegExp(
  r'(?:^|/)(HD\(([0-9]+),GPT,([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-'
  r'[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}),[^)]*\))'
  r'/(?:File\(\\EFI\\fedora\\shimx64\.efi\)|\\EFI\\fedora\\shimx64\.efi)$',
  caseSensitive: false,
);

class _Entry {
  const _Entry(this.number, this.label, this.partition, this.guid, this.disk);
  final String number;
  final String label;

  /// Partition number, GUID and the whole `HD(...)` node (start and size
  /// included, lower case) when the entry starts exactly [roAsdLoaderPath]
  /// from one GPT partition; null otherwise.
  final int? partition;
  final String? guid;
  final String? disk;
}

List<_Entry> _entries(String efibootmgrVerbose) {
  final entries = <_Entry>[];
  for (final raw in efibootmgrVerbose.split('\n')) {
    final line = _entryLine.firstMatch(raw.trimRight());
    if (line == null) continue;
    final path = line.group(3)!.trim();
    // A second tab: the label holds one, so where it ends is unclear.
    final loader =
        !path.contains('\t') && 'HD('.allMatches(path.toUpperCase()).length == 1
        ? _ownLoader.firstMatch(path)
        : null;
    entries.add(
      _Entry(
        line.group(1)!.toUpperCase(),
        line.group(2)!,
        loader == null ? null : int.tryParse(loader.group(2)!),
        loader?.group(3)!.toLowerCase(),
        loader?.group(1)!.toLowerCase(),
      ),
    );
  }
  return entries;
}

/// The `Boot####` number (upper case) that `efibootmgr -c` just created: the
/// only entry of [after] that is not in [before], is labelled
/// [roAsdBootLabel] and starts [roAsdLoaderPath] from partition [espNumber].
/// Null unless there is exactly one.
String? createdRoAsdEntry(
  String before,
  String after, {
  required int espNumber,
}) {
  final known = {for (final e in _entries(before)) e.number};
  final created = [
    for (final e in _entries(after))
      if (!known.contains(e.number) &&
          e.label == roAsdBootLabel &&
          e.partition == espNumber &&
          e.guid != null)
        e.number,
  ];
  return created.toSet().length == 1 ? created.first : null;
}

/// Entries of [after] other than [created] that start the same loader from
/// the same ESP (the same `HD(...)` node as [created]: partition number,
/// GUID, start and size) under a
/// Fedora or Ro-ASD label: the new entry replaces them. Entries of other
/// systems, other ESPs or disks, other files, other labels and entries with
/// load options are never returned.
List<String> supersededBootEntries(String after, {required String created}) {
  final entries = _entries(after);
  final own = entries.where((e) => e.number == created.toUpperCase());
  if (own.length != 1 || own.single.guid == null) return const [];
  final target = own.single;
  return {
    for (final e in entries)
      if (e.number != target.number &&
          e.disk == target.disk &&
          _ownLabels.contains(e.label.trim().toLowerCase()))
        e.number,
  }.toList();
}

/// Contents of `EFI/fedora/BOOTX64.CSV`, the file shim's fallback
/// (`EFI/BOOT/fbx64.efi`) reads when the firmware starts the removable path:
/// UCS-2 little endian with a byte order mark, like the shim package's own.
/// With the stock "Fedora" label the fallback would not recognise the Ro-ASD
/// entry (it compares the whole load option, label included) and would add
/// a "Fedora" entry first in BootOrder.
const roAsdFallbackCsv =
    'shimx64.efi,$roAsdBootLabel,,This is the boot entry for Ro-ASD\n';

List<int> fallbackCsvBytes() => [
  0xFF,
  0xFE,
  for (final unit in roAsdFallbackCsv.codeUnits) ...[unit & 0xFF, unit >> 8],
];

/// Replaces `<espFedoraDirectory>/BOOTX64.CSV` through a temporary file in
/// the same directory. Every byte is an octal escape, so the printf format
/// holds no `%`, `\` or quote of its own.
String fallbackCsvScript(String espFedoraDirectory) {
  final escaped = fallbackCsvBytes()
      .map((b) => '\\${b.toRadixString(8).padLeft(3, '0')}')
      .join();
  final target = '$espFedoraDirectory/BOOTX64.CSV';
  return '''
set -e
tmp='$target.ro-new'
trap 'rm -f "\$tmp"' EXIT
rm -f "\$tmp"
printf '$escaped' > "\$tmp"
mv -f "\$tmp" '$target'
''';
}
