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

  /// Phase 2a / H: manual v2 floor measured on a VM install (see progress.md,
  /// "Görev H"): uncompressed payload 8 282 817 188 B + 223 102 entries x
  /// 4 KiB = 9.2 GB (8.6 GiB), +30 % = 11.2 GiB; the preflight's own budget
  /// for the same payload (payload + 20 % + 16 KiB per entry + 2 GiB) is
  /// 14.7 GiB, so the floor is 15 GiB: the screen never accepts a root the
  /// preflight would refuse for the live image. Other modes keep 40 GiB.
  static const int manualV2MinimumRootBytes = 15 * 1024 * 1024 * 1024;
  static const int manualV2MinimumDiskBytes =
      espBytes + manualV2MinimumRootBytes + 2 * 1024 * 1024;
  static const int minimumDiskBytes =
      espBytes + bootBytes + temporaryMinimumRootBytes + 2 * 1024 * 1024;

  static const espName = 'RoASD_EFI';
  static const bootName = 'RoASD_Boot';
  static const rootName = 'RoASD_Root';

  /// The root Btrfs's file-system label: what Dolphin and other file managers
  /// show for it. The GPT name above stays an internal handle.
  static const rootLabel = 'Ro-ASD';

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
