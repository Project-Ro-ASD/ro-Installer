import '../../models/approved_manual_plan.dart';
import '../../models/replace_installation_plan.dart';

/// What happened to the proven boot leftovers of a replaced system: its ESP
/// folders and the firmware entries that start them.
enum LeftoverCleanup { done, failed }

/// No dot first: never `.`/`..` or a hidden name, whatever the plan says.
final _safeDirectory = RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]{0,31}$');

/// Never deleted, in any letter case (FAT lookups ignore case).
const _protectedDirectories = {'microsoft', 'boot', 'fedora'};

/// ESP folders the approved replace plan proved deletable, re-checked here.
/// Empty for every other plan.
List<String> deletableLeftoverDirectories(ApprovedManualPlan? approved) => [
  for (final leftover
      in approved?.replace?.leftovers ?? const <ReplaceLeftover>[])
    if (leftover.action == ReplaceLeftoverAction.delete &&
        _safeDirectory.hasMatch(leftover.directory) &&
        !_protectedDirectories.contains(leftover.directory.toLowerCase()))
      leftover.directory,
];

final _bootLine = RegExp(r'^Boot([0-9A-Fa-f]{4})\*?[ \t]');
final _hdNode = RegExp(
  r'(?:^|/)HD\(([0-9]+),GPT,([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-'
  r'[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}),[^)]*\)'
  // efivar < 38 prints File(\EFI\dir\x.efi); newer prints \EFI\dir\x.efi.
  r'/(?:File\()?\\EFI\\([^\\()/]+)\\',
  caseSensitive: false,
);

/// `Boot####` numbers (as printed) of the `efibootmgr -v` entries that start a
/// file below `\EFI\<dir>\` on exactly this ESP: same partition number and
/// partition GUID, `<dir>` one of [directories]. Case is ignored for the GUID
/// and the folder. Anything else, including lines that cannot be read, is
/// never returned.
List<String> leftoverBootEntries(
  String efibootmgrVerbose, {
  required int espNumber,
  required String espPartitionGuid,
  required List<String> directories,
}) {
  final wanted = {for (final d in directories) d.toLowerCase()};
  final found = <String>[];
  for (final line in efibootmgrVerbose.split('\n')) {
    final boot = _bootLine.firstMatch(line);
    final tab = line.indexOf('\t');
    if (boot == null || tab < 0) continue;
    final path = line.substring(tab + 1).trim();
    if ('HD('.allMatches(path.toUpperCase()).length != 1) continue;
    final node = _hdNode.firstMatch(path);
    if (node == null ||
        int.tryParse(node.group(1)!) != espNumber ||
        node.group(2)!.toLowerCase() != espPartitionGuid.toLowerCase() ||
        !wanted.contains(node.group(3)!.toLowerCase())) {
      continue;
    }
    final number = boot.group(1)!;
    if (!found.contains(number)) found.add(number);
  }
  return found;
}

/// Bytes the helper credited to the ESP budget for the deleted folders; 0
/// unless every `delete` verdict is also deletable here.
int leftoverCredit(ApprovedManualPlan? approved) {
  final replace = approved?.replace;
  if (replace == null) return 0;
  final deleted = replace.leftovers
      .where((l) => l.action == ReplaceLeftoverAction.delete)
      .length;
  return deleted > 0 && deletableLeftoverDirectories(approved).length == deleted
      ? replace.leftoverBytes
      : 0;
}

/// A replace plan may take over an existing `EFI/fedora` only when the helper
/// proved it belongs to the replaced system ('hide'); the install rewrites it.
bool replacesRoAsdDirectory(ApprovedManualPlan? approved) =>
    approved?.replace?.leftovers.any(
      (l) =>
          l.directory.toLowerCase() == 'fedora' &&
          l.action == ReplaceLeftoverAction.hide,
    ) ??
    false;
