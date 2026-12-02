import '../services/helper_protocol.dart';

/// One operating system found on an EFI System Partition by the helper.
///
/// Every field is validated strictly: the values later end up in generated
/// bootloader configuration, so anything outside the expected shape is refused.
final class DetectedSystem {
  const DetectedSystem._({
    required this.kind,
    required this.label,
    required this.disk,
    required this.partitionNumber,
    required this.partitionGuid,
    required this.espUuid,
    required this.loaderPath,
  });

  final String kind, label, disk, partitionGuid, espUuid, loaderPath;
  final int partitionNumber;

  static final _loaderPattern = RegExp(
    // FAT names keep their case, and some systems write /efi or .EFI.
    r'^/[Ee][Ff][Ii]/[A-Za-z0-9._/-]{1,200}\.[Ee][Ff][Ii]$',
  );
  static final _espUuidPattern = RegExp(r'^[0-9A-F]{4}-[0-9A-F]{4}$');
  static final _guidPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static const _fields = {
    'kind',
    'label',
    'disk',
    'partitionNumber',
    'partitionGuid',
    'espUuid',
    'loaderPath',
  };

  static bool validPartitionNumber(Object? value) =>
      value is int && value >= 1 && value <= 128;

  /// True for a display label that is safe inside a GRUB single-quoted string.
  static bool validLabel(String value) {
    final length = value.runes.length;
    if (length < 1 || length > 64) return false;
    for (final rune in value.runes) {
      if (rune < 0x20 || (rune >= 0x7f && rune <= 0x9f) || rune == 0x27) {
        return false;
      }
    }
    return true;
  }

  /// True for an `/EFI/...efi` loader path without traversal.
  static bool validLoaderPath(String value) =>
      _loaderPattern.hasMatch(value) &&
      !value.contains('//') &&
      !value.split('/').contains('..');

  /// True for a FAT volume serial such as `ABCD-1234`.
  static bool validEspUuid(String value) => _espUuidPattern.hasMatch(value);

  /// True for a lower-case GPT partition GUID.
  static bool validPartitionGuid(String value) => _guidPattern.hasMatch(value);

  factory DetectedSystem.fromJson(Object? input) {
    if (input is! Map<String, dynamic> || !exactFields(input, _fields)) {
      throw const FormatException('Invalid detected system');
    }
    final kind = input['kind'];
    final label = input['label'];
    final disk = input['disk'];
    final number = input['partitionNumber'];
    final guid = input['partitionGuid'];
    final esp = input['espUuid'];
    final loader = input['loaderPath'];
    if (kind is! String ||
        (kind != 'windows' && kind != 'linux') ||
        label is! String ||
        !validLabel(label) ||
        disk is! String ||
        !DeviceIdentity.pathPattern.hasMatch(disk) ||
        !validPartitionNumber(number) ||
        guid is! String ||
        !validPartitionGuid(guid) ||
        esp is! String ||
        !validEspUuid(esp) ||
        loader is! String ||
        !validLoaderPath(loader)) {
      throw const FormatException('Invalid detected system');
    }
    return DetectedSystem._(
      kind: kind,
      label: label,
      disk: disk,
      partitionNumber: number as int,
      partitionGuid: guid,
      espUuid: esp,
      loaderPath: loader,
    );
  }

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'label': label,
    'disk': disk,
    'partitionNumber': partitionNumber,
    'partitionGuid': partitionGuid,
    'espUuid': espUuid,
    'loaderPath': loaderPath,
  };
}

/// Result of the helper's read-only `probe-systems` operation.
final class DetectedSystems {
  const DetectedSystems._(this.systems, this.unreadable, this.fingerprint);

  static const maxEntries = 16;
  static final _fingerprintPattern = RegExp(r'^[0-9a-f]{64}$');

  final List<DetectedSystem> systems;
  final List<({String disk, int partitionNumber})> unreadable;
  final String fingerprint;

  static const empty = DetectedSystems._([], [], '');

  /// True when [value] is a well formed systems fingerprint.
  static bool validFingerprint(Object? value) =>
      value is String && _fingerprintPattern.hasMatch(value);

  factory DetectedSystems.fromJson(Object? input) {
    if (input is! Map<String, dynamic> ||
        !exactFields(input, {'systems', 'unreadable', 'systemsFingerprint'})) {
      throw const FormatException('Invalid detected systems');
    }
    final rawSystems = input['systems'];
    final rawUnreadable = input['unreadable'];
    final fingerprint = input['systemsFingerprint'];
    if (rawSystems is! List ||
        rawUnreadable is! List ||
        rawSystems.length > maxEntries ||
        rawUnreadable.length > maxEntries ||
        !validFingerprint(fingerprint)) {
      throw const FormatException('Invalid detected systems');
    }
    final systems = [
      for (final item in rawSystems) DetectedSystem.fromJson(item),
    ];
    final unreadable = <({String disk, int partitionNumber})>[];
    for (final item in rawUnreadable) {
      if (item is! Map<String, dynamic> ||
          !exactFields(item, {'disk', 'partitionNumber'})) {
        throw const FormatException('Invalid unreadable entry');
      }
      final disk = item['disk'];
      final number = item['partitionNumber'];
      if (disk is! String ||
          !DeviceIdentity.pathPattern.hasMatch(disk) ||
          !DetectedSystem.validPartitionNumber(number)) {
        throw const FormatException('Invalid unreadable entry');
      }
      unreadable.add((disk: disk, partitionNumber: number as int));
    }
    return DetectedSystems._(
      List.unmodifiable(systems),
      List.unmodifiable(unreadable),
      fingerprint as String,
    );
  }
}
