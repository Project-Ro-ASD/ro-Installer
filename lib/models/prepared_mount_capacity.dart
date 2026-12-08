import 'prepared_root_capacity.dart';

/// Manual v2 (final fixes G2): the budget of one separately mounted target
/// that receives part of the copy (a new /var, /home, /opt or custom path).
/// Same conservative shape as [PreparedRootCapacity] without the root's
/// floor and operational reserve: nothing but the copy writes there during
/// the install.
final class PreparedMountCapacity {
  PreparedMountCapacity._(this.sourceBytes, this.entryCount);

  /// Slack for file-system metadata and journal on top of the measured
  /// payload; also the least a copied-into mount must offer.
  static const reserveBytes = 64 * 1024 * 1024;
  final int sourceBytes, entryCount;

  int get requiredBytes {
    final measured =
        sourceBytes +
        (sourceBytes + 4) ~/ 5 +
        entryCount * PreparedRootCapacity.entryReserveBytes +
        reserveBytes;
    const mib = 1048576;
    return (measured + mib - 1) ~/ mib * mib;
  }

  /// A subtree may be empty (directories only).
  factory PreparedMountCapacity.fromRsyncStats(String raw) {
    final (size, count) = PreparedRootCapacity.parseRsyncStats(
      raw,
      allowEmpty: true,
    );
    return PreparedMountCapacity._(size, count);
  }
}
