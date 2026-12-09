import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_plan_v2.dart';
import '../services/helper_protocol.dart';

/// The helper's v2 manual admission refusal codes (linux/ro_installer_gpt.py
/// V2_ADMISSION_REFUSALS); a test compares the two lists.
const manualV2Refusals = [
  'below_keep_floor',
  'busy',
  'cannot_shrink',
  'dirty',
  'erase_systems',
  'esp_space',
  'esp_unusable',
  'fs_mismatch',
  'grow_not_free',
  'hibernated',
  'kept_features',
  'kept_in_use',
  'kept_not_empty',
  'kept_resized',
  'kept_uuid_duplicate',
  'live',
  'lvm_raid',
  'nothing_to_erase',
  'occupied_esp',
  'other_os',
  'resize_tool',
  'shares_boot_dir',
  'swap_active',
  'unreadable',
  'unreadable_esp',
];

/// Why the helper refused a v2 manual plan, from its error message:
/// `Manual plan refused: <code>[ <number>]` (an admission rule; [number] is
/// the partition, null for the whole plan) or `Manual plan invalid: <code>`
/// (a manual_plan_v2 rejection on the helper's own fresh probe; [planError]).
final class ManualV2Refusal {
  const ManualV2Refusal._(this.code, this.number, this.planError);
  final String code;
  final int? number;
  final bool planError;

  static final _refused = RegExp(
    r'^Manual plan refused: ([a-z_]{1,32})(?: (0|[1-9][0-9]{0,3}))?$',
  );
  static final _invalid = RegExp(r'^Manual plan invalid: ([a-z_]{1,32})$');

  /// The refusal an INVALID_REQUEST [message] carries, or null for any other
  /// helper error (device changes, topology, transport...).
  static ManualV2Refusal? parse(String code, String? message) {
    if (code != 'INVALID_REQUEST' || message == null) return null;
    final refused = _refused.firstMatch(message);
    if (refused != null) {
      final number = refused[2] == null ? null : int.parse(refused[2]!);
      if (!manualV2Refusals.contains(refused[1]) ||
          (number != null && number > 4096)) {
        return null;
      }
      return ManualV2Refusal._(refused[1]!, number, false);
    }
    final invalid = _invalid.firstMatch(message);
    return invalid == null ? null : ManualV2Refusal._(invalid[1]!, null, true);
  }
}

/// Something the plan erases that needs the explicit erase confirmation:
/// partition [number] (0: the whole disk without a usable GPT) and what is on
/// it as far as the helper could tell (`encrypted`: LUKS or BitLocker). A new
/// table erases every partition; an
/// existing table only the ones it deletes or formats (an old Linux root, a
/// Windows C:). The UI names them by [number] in the confirmation dialog.
final class ManualV2ErasedSystem {
  const ManualV2ErasedSystem(this.number, this.kind);
  static const kinds = ['encrypted', 'linux', 'unknown', 'windows'];
  final int number;
  final String kind;
  Map<String, dynamic> get json => {'number': number, 'kind': kind};

  /// A list the helper can answer (and an install can confirm): known kinds,
  /// numbers 0..4096, sorted by (number, kind) without repeats, at most one
  /// row per final and removed entry plus the whole disk.
  static bool canonicalList(List<ManualV2ErasedSystem> rows) {
    if (rows.length > 2 * ManualPlanV2Rules.maxPartitions + 1) return false;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (!kinds.contains(row.kind) || row.number < 0 || row.number > 4096) {
        return false;
      }
      if (i > 0) {
        final last = rows[i - 1];
        if (last.number > row.number ||
            last.number == row.number && last.kind.compareTo(row.kind) >= 0) {
          return false;
        }
      }
    }
    return true;
  }
}

/// A v2 manual plan the helper admitted, and the systems it erases.
final class ManualV2Validation {
  ManualV2Validation._(
    this.plan,
    List<ManualV2ErasedSystem> erased,
    this.reusesEspFedora,
  ) : erasedSystems = List.unmodifiable(erased);
  final ManualPlanV2 plan;
  final List<ManualV2ErasedSystem> erasedSystems;

  /// D2: the kept ESP's `EFI/fedora` belongs to a system the plan erases and
  /// is rewritten with Ro-ASD's boot files (the Summary says so).
  final bool reusesEspFedora;

  /// The helper's answer for [plan]: its plan must be exactly
  /// [ManualPlanV2.intentJson]; erased systems sorted and unique, each a
  /// removed (deleted) or formatted slot of the GPT (or, without one, a kernel
  /// partition or 0); non-empty exactly when the request confirmed
  /// [eraseSystems] (the helper refuses either mismatch). [reusesEspFedora]
  /// (D2) is a bool, true only on an existing table that keeps its ESP at
  /// /boot/efi and erases a system.
  factory ManualV2Validation.fromHelper(
    Object? answerPlan,
    Object? answerErased,
    ManualPlanV2 plan, {
    required bool eraseSystems,
    Object? reusesEspFedora = false,
  }) {
    if (!samePlanValue(answerPlan, plan.intentJson) ||
        answerErased is! List ||
        answerErased.length > 2 * ManualPlanV2Rules.maxPartitions + 1) {
      throw const FormatException('Invalid manual validation');
    }
    final snapshot = plan.snapshot;
    final allowed = snapshot is OtherDiskSnapshot
        ? {
            if (!snapshot.blank) 0,
            for (final row in snapshot.kernelPartitions) row[0],
          }
        : {
            for (final p in plan.removed) p.number,
            for (final p in plan.partitions)
              if (p.operation == ManualV2Kind.format) p.number,
          };
    final rows = <ManualV2ErasedSystem>[];
    for (final item in answerErased) {
      if (item is! Map<String, dynamic> ||
          !exactFields(item, {'number', 'kind'}) ||
          item['number'] is! int ||
          !allowed.contains(item['number']) ||
          item['kind'] is! String ||
          !ManualV2ErasedSystem.kinds.contains(item['kind'])) {
        throw const FormatException('Invalid erased system');
      }
      final row = ManualV2ErasedSystem(item['number'], item['kind']);
      if (rows.isNotEmpty) {
        final last = rows.last;
        if (last.number > row.number ||
            last.number == row.number && last.kind.compareTo(row.kind) >= 0) {
          throw const FormatException('Erased systems must be sorted');
        }
      }
      rows.add(row);
    }
    if (rows.isNotEmpty != eraseSystems) {
      throw const FormatException('Unconfirmed erase');
    }
    if (reusesEspFedora is! bool ||
        reusesEspFedora &&
            (plan.newTable ||
                rows.isEmpty ||
                !plan.partitions.any(
                  (p) =>
                      p.operation == ManualV2Kind.keep &&
                      p.mountPoint == '/boot/efi',
                ))) {
      throw const FormatException('Invalid EFI/fedora reuse verdict');
    }
    return ManualV2Validation._(plan, rows, reusesEspFedora);
  }
}
