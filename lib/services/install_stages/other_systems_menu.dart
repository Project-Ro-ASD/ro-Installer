import '../../models/detected_systems.dart';
import '../helper_protocol.dart';

/// Plain fields of one retained system, as consumed by the menu renderer.
typedef OtherSystemFields = ({
  String kind,
  String label,
  String disk,
  int partitionNumber,
  String partitionGuid,
  String espUuid,
  String loaderPath,
});

const otherSystemsScriptHeader = '#!/bin/sh\nexec tail -n +3 "\$0"\n';
const _osProberBegin = '### BEGIN /etc/grub.d/30_os-prober ###';
const _osProberEnd = '### END /etc/grub.d/30_os-prober ###';

OtherSystemFields _fieldsOf(DetectedSystem s) => (
  kind: s.kind,
  label: s.label,
  disk: s.disk,
  partitionNumber: s.partitionNumber,
  partitionGuid: s.partitionGuid,
  espUuid: s.espUuid,
  loaderPath: s.loaderPath,
);

bool _safeMenuText(String value) {
  if (value.isEmpty) return false;
  for (final rune in value.runes) {
    if (rune < 0x20 || (rune >= 0x7f && rune <= 0x9f) || rune == 0x27) {
      return false;
    }
  }
  return true;
}

void _check(OtherSystemFields s) {
  if ((s.kind != 'windows' && s.kind != 'linux') ||
      !DetectedSystem.validLabel(s.label) ||
      !DeviceIdentity.pathPattern.hasMatch(s.disk) ||
      !DetectedSystem.validPartitionNumber(s.partitionNumber) ||
      !DetectedSystem.validPartitionGuid(s.partitionGuid) ||
      !DetectedSystem.validEspUuid(s.espUuid) ||
      !DetectedSystem.validLoaderPath(s.loaderPath)) {
    throw ArgumentError('Refusing to render an invalid retained system.');
  }
}

List<String> _labels(List<OtherSystemFields> systems) {
  final used = <String>{};
  final labels = <String>[];
  for (var i = 0; i < systems.length; i++) {
    final s = systems[i];
    _check(s);
    var name = s.label;
    if (used.contains(name)) name = '${s.label} (${s.disk.split('/').last})';
    if (used.contains(name)) name = '$name #${s.partitionNumber}';
    if (used.contains(name)) {
      // Last resort (same label on the same disk and ESP): 1-based list index,
      // stepping by the list length should a label already end that way.
      final base = name;
      var k = i + 1;
      name = '$base #$k';
      while (used.contains(name)) {
        k += systems.length;
        name = '$base #$k';
      }
    }
    if (!_safeMenuText(name)) {
      throw ArgumentError('Unsafe menu label for ${s.label}.');
    }
    used.add(name);
    labels.add(name);
  }
  return labels;
}

/// Menu ids: `ro-os-<partitionGuid>`; further systems on the same ESP get
/// `-2`, `-3`, ... in list order so every id stays unique.
List<String> _ids(List<OtherSystemFields> systems) {
  final seen = <String, int>{};
  return [
    for (final s in systems)
      () {
        _check(s);
        final n = seen[s.partitionGuid] = (seen[s.partitionGuid] ?? 0) + 1;
        return n == 1
            ? 'ro-os-${s.partitionGuid}'
            : 'ro-os-${s.partitionGuid}-$n';
      }(),
  ];
}

/// De-duplicated display labels in [systems] order.
List<String> menuLabels(List<DetectedSystem> systems) =>
    _labels(systems.map(_fieldsOf).toList());

/// GRUB menu ids in [systems] order.
List<String> menuIds(List<DetectedSystem> systems) =>
    _ids(systems.map(_fieldsOf).toList());

/// A named variable, never `root`: after a refused chainload GRUB returns to
/// the menu with `root` still changed, and Ro-ASD's own entries, whose paths
/// have no device, would no longer be found.
///
/// Cleared first: a search that finds nothing leaves the variable alone, and
/// the device of a previously tried entry would start the wrong system.
const _unsetLine = 'unset ro_esp';
String _searchLine(OtherSystemFields s) =>
    'search --no-floppy --fs-uuid --set=ro_esp ${s.espUuid}';
String _chainloaderLine(OtherSystemFields s) =>
    'chainloader (\$ro_esp)${s.loaderPath}';
final _espChange = RegExp(r'--set=ro_esp\b|^(un)?set\s+ro_esp\b');
final _rootChange = RegExp(r'--set=root\b|^set\s+root=');

/// `/etc/grub.d/41_ro_other_systems` content: static chainload entries.
String renderOtherSystemsScript(List<DetectedSystem> systems) =>
    renderOtherSystemsScriptFromFields(systems.map(_fieldsOf).toList());

/// Lower-level renderer; re-validates every field and throws [ArgumentError]
/// instead of emitting anything unsafe.
String renderOtherSystemsScriptFromFields(List<OtherSystemFields> systems) {
  final labels = _labels(systems);
  final ids = _ids(systems);
  final out = StringBuffer(otherSystemsScriptHeader);
  for (var i = 0; i < systems.length; i++) {
    final s = systems[i];
    final klass = s.kind == 'windows' ? 'windows' : 'gnu-linux';
    out
      ..write("menuentry '${labels[i]}' --class $klass --class os ")
      ..write('--id ${ids[i]} {\n')
      ..write('\tinsmod part_gpt\n')
      ..write('\tinsmod fat\n')
      ..write('\t$_unsetLine\n')
      ..write('\t${_searchLine(s)}\n')
      ..write('\t${_chainloaderLine(s)}\n')
      ..write('}\n');
  }
  return out.toString();
}

/// Checks a generated `grub.cfg`; returns error messages (empty = passed).
List<String> verifyOtherSystemsInGrubCfg(
  String grubCfg,
  List<DetectedSystem> systems,
) {
  final errors = <String>[];
  final lines = grubCfg.split('\n').map((l) => l.trim()).toList();
  final ids = menuIds(systems);
  final idPattern = RegExp(r'--id (ro-os-[0-9a-f-]+) \{$');
  for (var i = 0; i < systems.length; i++) {
    bool isEntry(String l) =>
        l.startsWith('menuentry ') && l.endsWith('--id ${ids[i]} {');
    final count = lines.where(isEntry).length;
    if (count != 1) {
      errors.add('Menu entry ${ids[i]} found $count times (expected 1).');
      continue;
    }
    // Both lines must sit inside this entry's own block, search first.
    final start = lines.indexWhere(isEntry);
    final end = lines.indexOf('}', start + 1);
    final block = end < 0 ? const <String>[] : lines.sublist(start + 1, end);
    final search = _searchLine(_fieldsOf(systems[i]));
    final chainloader = _chainloaderLine(_fieldsOf(systems[i]));
    final searchAt = block.indexOf(search);
    final chainloaderAt = block.indexOf(chainloader);
    if (searchAt < 0) {
      errors.add('Missing ESP search line in ${ids[i]}: $search');
    }
    if (chainloaderAt < 0) {
      errors.add('Missing chainloader line in ${ids[i]}: $chainloader');
    } else if (chainloaderAt < searchAt) {
      errors.add('Chainloader before the ESP search in ${ids[i]}.');
    }
    final espLines = block.where(_espChange.hasMatch).toList();
    if (espLines.length != 2 ||
        espLines[0] != _unsetLine ||
        !espLines[1].startsWith('search ')) {
      errors.add('Entry ${ids[i]} must clear and search ro_esp exactly once.');
    }
    if (block.any(_rootChange.hasMatch)) {
      errors.add('Entry ${ids[i]} changes the global GRUB root.');
    }
  }
  for (final l in lines) {
    final match = idPattern.firstMatch(l);
    if (l.startsWith('menuentry ') &&
        match != null &&
        !ids.contains(match.group(1))) {
      errors.add('Unexpected menu entry ${match.group(1)}.');
    }
  }
  var inProber = false;
  for (final l in lines) {
    if (l == _osProberBegin) {
      inProber = true;
    } else if (l == _osProberEnd) {
      inProber = false;
    } else if (inProber && l.startsWith('menuentry')) {
      errors.add('30_os-prober block contains a menuentry.');
    }
  }
  if (inProber) errors.add('30_os-prober block is not terminated.');
  return errors;
}
