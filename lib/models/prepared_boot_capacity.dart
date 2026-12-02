import 'prepared_root_capacity.dart';

/// Conservative budget for the separate ext4 /boot. Stage 7 adds files the
/// live source does not have: one initramfs per prepared kernel and Fedora's
/// rescue image. Room for one later kernel update is required as well.
///
/// Measured on one F44 install (2026-11-29): about 75 MB per kernel and 286 MB
/// for the rescue image. The reserves are larger on purpose (driver-heavy
/// initramfs); they are an estimate, not a guarantee.
final class PreparedBootCapacity {
  const PreparedBootCapacity(this.payload, this.kernelCount);

  static const kernelReserveBytes = 192 * 1024 * 1024;
  static const rescueReserveBytes = 448 * 1024 * 1024;
  static const operationalReserveBytes = 64 * 1024 * 1024;

  final PreparedRootCapacity payload;
  final int kernelCount;

  int get requiredFileBytes =>
      payload.sourceBytes +
      payload.entryCount * 4096 +
      (kernelCount + 1) * kernelReserveBytes +
      rescueReserveBytes +
      operationalReserveBytes;

  /// Journal, inode tables and the 5% root reserve take just over 10% of a
  /// default 2 GiB ext4 (1842.9 MiB are left to other users, 1843.2 here). The
  /// difference is harmless: the installer runs as root and may use the reserve.
  static int usableBytes(int partitionBytes) =>
      partitionBytes - partitionBytes ~/ 10;

  bool fits(int partitionBytes) =>
      kernelCount > 0 && requiredFileBytes <= usableBytes(partitionBytes);
}
