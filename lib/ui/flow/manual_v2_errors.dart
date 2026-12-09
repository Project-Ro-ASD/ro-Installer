import '../../models/manual_v2_validation.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import 'manual_v2_lines.dart';

/// The text of a helper failure while a manual v2 plan is admitted: every
/// refusal code (`ManualV2Refusal`) has its own clear, translated sentence;
/// anything else is the generic helper error with its code. [kept]: numbers
/// of the existing partitions the plan keeps; an OS or EFI loaders found on
/// one of them (final fixes G1/G4) is not about erasing it.
String manualV2ErrorText(
  InstallerState s,
  HelperException error, {
  Set<int> kept = const {},
}) {
  final refusal = ManualV2Refusal.parse(error.code, error.message);
  if (refusal == null) {
    return '${s.t('helper_error')} (${error.code})';
  }
  final disk = s.selectedDisk;
  final part = refusal.number == null || refusal.number == 0
      ? disk
      : manualV2PartName(disk, refusal.number!);
  final isKept = refusal.number != null && kept.contains(refusal.number);
  final key = switch (refusal.code) {
    'other_os' when isKept => 'm2_refuse_kept_os',
    'occupied_esp' when isKept => 'm2_refuse_kept_esp',
    'below_keep_floor' => 'm2_refuse_below_keep_floor',
    'busy' || 'live' || 'swap_active' => 'm2_refuse_inuse',
    'cannot_shrink' => 'm2_refuse_cannot_shrink',
    'dirty' => 'm2_refuse_dirty',
    'esp_space' => 'm2_refuse_esp_space',
    'esp_unusable' || 'unreadable_esp' => 'm2_refuse_esp_unusable',
    'fs_mismatch' => 'm2_refuse_fs_mismatch',
    'grow_not_free' => 'm2_refuse_grow_not_free',
    'hibernated' => 'm2_refuse_hibernated',
    'kept_not_empty' => 'm2_refuse_kept_not_empty',
    'kept_uuid_duplicate' => 'm2_refuse_kept_uuid_duplicate',
    'kept_features' => 'm2_refuse_kept_features',
    'kept_in_use' => 'm2_refuse_kept_in_use',
    'kept_resized' => 'm2_refuse_kept_resized',
    'occupied_esp' => 'm2_refuse_occupied_esp',
    'other_os' => 'm2_refuse_other_os',
    'resize_tool' => 'm2_refuse_resize_tool',
    'shares_boot_dir' => 'm2_refuse_shares_boot_dir',
    'unreadable' => 'm2_refuse_unreadable',
    'lvm_raid' => 'm2_refuse_lvm_raid',
    _ => 'm2_refuse_other',
  };
  return s.t(key, {'part': part});
}
