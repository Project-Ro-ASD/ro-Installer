/// Standard layout: ESP (FAT32), /boot (ext4) and / (Btrfs), in this order.
/// Ro-Compose owns the prepared system's ZRAM policy.
class StandardStorageLayout {
  const StandardStorageLayout._();

  /// 1 was the layout without a separate /boot; both sides reject it.
  static const int layoutVersion = 2;
  static const int espBytes = 512 * 1024 * 1024;

  /// GRUB can write its environment as a plain file only outside Btrfs, so
  /// /boot is ext4. 2 GiB holds the rescue image and several kernels.
  static const int bootBytes = 2 * 1024 * 1024 * 1024;

  // Temporary safety floor inherited from the previous root-space guard.
  // Keep this floor together with the measured preflight budget. This is NOT
  // the final Ro-ASD product minimum; lowering it needs validated payload and
  // filesystem-headroom evidence.
  static const int temporaryMinimumRootBytes = 40 * 1024 * 1024 * 1024;
  static const int minimumDiskBytes =
      espBytes + bootBytes + temporaryMinimumRootBytes + 2 * 1024 * 1024;

  static const espName = 'RoASD_EFI';
  static const bootName = 'RoASD_Boot';
  static const rootName = 'RoASD_Root';

  static const Map<String, String> subvolumes = {
    'root': '/',
    'home': '/home',
    'var_log': '/var/log',
    'var_cache': '/var/cache',
    'var_tmp': '/var/tmp',
  };

  static String mountOptions(String subvolume) =>
      'compress=zstd:1,subvol=$subvolume';
}
