import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_installation_plan.dart';
import 'replace_installation_plan.dart';
import 'shrink_installation_plan.dart';

/// Private helper-to-backend facts, not a public approval or command API.
final class ApprovedManualPlan {
  ApprovedManualPlan._(
    this.plan,
    Map<String, String> ids,
    this.preservationFingerprint, [
    this.replace,
    this.shrink,
    this.shrinkDevice,
  ]) : allocationGuids = Map.unmodifiable(ids);
  final ManualInstallationPlan plan;

  /// Set when the approval is a replace-one-partition plan: `plan` is then its
  /// layout and the replaced entry, content and leftovers are carried here.
  final ReplaceInstallationPlan? replace;

  /// Set when the approval is a shrink-one-NTFS-partition plan. `plan` is then
  /// its layout; [shrinkDevice] is the kernel node of the shrunk partition.
  final ShrinkInstallationPlan? shrink;
  final String? shrinkDevice;
  final Map<String, String> allocationGuids;
  final String preservationFingerprint;

  factory ApprovedManualPlan.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {'snapshot', 'approval'}) ||
        value['approval'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid private manual approval');
    }
    final approval = value['approval'] as Map<String, dynamic>;
    final rawIntent = approval['intent'];
    final isShrink =
        rawIntent is Map<String, dynamic> && rawIntent['mode'] == 'shrink';
    if (!exactFields(approval, {
          'intent',
          'allocationGuids',
          'preservationFingerprint',
          if (isShrink) 'shrinkDevice',
        }) ||
        rawIntent is! Map<String, dynamic> ||
        approval['allocationGuids'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid manual ownership');
    }
    final intent = rawIntent;
    final snapshot = GptDiskSnapshot.fromV1Json(value['snapshot']);
    ReplaceInstallationPlan? replace;
    ShrinkInstallationPlan? shrink;
    String? shrinkDevice;
    final ManualInstallationPlan plan;
    if (isShrink) {
      shrink = ShrinkInstallationPlan.fromHelper(intent, snapshot);
      plan = shrink.manual;
      if (!samePlanValue(shrink.json, intent)) {
        throw const FormatException('Shrink intent mismatch');
      }
      final node = approval['shrinkDevice'];
      final disk = snapshot.device.path;
      final slot =
          '$disk${RegExp(r'[0-9]$').hasMatch(disk) ? 'p' : ''}'
          '${shrink.shrunkNumber}';
      // The helper resolved the kernel node; it must be this disk's entry N.
      if (node is! String ||
          !DeviceIdentity.pathPattern.hasMatch(node) ||
          node != slot) {
        throw const FormatException('Invalid shrunk partition device');
      }
      shrinkDevice = node;
    } else if (intent['mode'] == 'replace') {
      replace = ReplaceInstallationPlan.fromHelper(intent, snapshot);
      plan = replace.manual;
      if (!samePlanValue(replace.json, intent)) {
        throw const FormatException('Replace intent mismatch');
      }
    } else {
      plan = ManualInstallationPlan.build(
        snapshot: snapshot,
        esp: ManualPartitionChoice.fromBinding(intent['esp']),
        boot: ManualPartitionChoice.fromBinding(intent['boot']),
        root: ManualPartitionChoice.fromBinding(intent['root']),
      );
      if (!samePlanValue(plan.intentJson, intent)) {
        throw const FormatException('Manual intent mismatch');
      }
    }
    final rawIds = approval['allocationGuids'] as Map<String, dynamic>;
    final newRoles = {
      for (final part in plan.parts)
        if (part.isNew) part.role.name,
    };
    if (!exactFields(rawIds, newRoles)) {
      throw const FormatException('Unexpected allocation identity');
    }
    final used = {
      plan.snapshot.diskGuid,
      ...plan.snapshot.partitions.map((p) => p.partitionGuid),
    };
    final ids = <String, String>{};
    for (final role in ['esp', 'boot', 'root']) {
      if (newRoles.contains(role)) {
        final id = snapshotGuid(rawIds[role]);
        if (!used.add(id)) throw const FormatException('Reused partition GUID');
        ids[role] = id;
      }
    }
    final proof = approval['preservationFingerprint'];
    if (proof is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(proof)) {
      throw const FormatException('Invalid manual preservation proof');
    }
    final result = ApprovedManualPlan._(
      plan,
      ids,
      proof,
      replace,
      shrink,
      shrinkDevice,
    );
    if (!samePlanValue(result.approval, approval)) {
      throw const FormatException('Noncanonical manual ownership');
    }
    return result;
  }

  /// Slots this install may write: new entries, and N for a replace plan.
  List<int> get newSlots => List.unmodifiable([
    for (final part in plan.parts)
      if (part.isNew) part.number,
  ]);
  Map<String, dynamic> get approval => {
    'intent': replace?.json ?? shrink?.json ?? plan.intentJson,
    'allocationGuids': Map<String, String>.of(allocationGuids),
    'preservationFingerprint': preservationFingerprint,
    'shrinkDevice': ?shrinkDevice,
  };
  Map<String, dynamic> get json => {
    'snapshot': plan.snapshot.json,
    'approval': approval,
  };
  bool matchesState(Map<String, dynamic> state) =>
      state['selectedDisk'] == plan.snapshot.device.path &&
      state['partitionMethod'] ==
          (shrink != null
              ? 'shrink'
              : replace == null
              ? 'manual'
              : 'replace') &&
      state['fileSystem'] == 'btrfs' &&
      samePlanValue(state['_approvedManualPlan'], json);

  CreatedManualLayout verifyCreated(GptDiskSnapshot current, String proof) {
    if (proof != preservationFingerprint) {
      throw const FormatException('Unowned GPT metadata changed');
    }
    final before = plan.snapshot.json
      ..remove('partitions')
      ..remove('tableFingerprint');
    final after = current.json
      ..remove('partitions')
      ..remove('tableFingerprint');
    if (!samePlanValue(before, after) ||
        current.partitions.length !=
            plan.snapshot.partitions.length +
                newSlots.length -
                (replace == null ? 0 : 1)) {
      throw const FormatException('Unexpected manual GPT changes');
    }
    for (final old in plan.snapshot.partitions) {
      if (old.number == plan.replaced?.number) continue; // Now the root.
      final rows = current.partitions.where((p) => p.number == old.number);
      // A shrunk entry differs from its old self in its end sector only.
      final expected = old.number == shrink?.shrunkNumber
          ? {...old.json, 'endSector': shrink!.shrunk.newEndSector}
          : old.json;
      if (rows.length != 1 || !samePlanValue(rows.single.json, expected)) {
        throw const FormatException('Existing GPT entry changed');
      }
    }
    for (final binding in plan.parts.where((p) => p.isNew)) {
      final rows = current.partitions.where((p) => p.number == binding.number);
      if (rows.length != 1) {
        throw const FormatException('New manual partition missing');
      }
      final p = rows.single;
      if (p.partitionGuid != allocationGuids[binding.role.name] ||
          p.typeGuid != binding.typeGuid ||
          p.attributesHex != '0000000000000000' ||
          p.startSector != binding.startSector ||
          p.endSector != binding.endSector) {
        throw const FormatException('Manual partition ownership mismatch');
      }
    }
    return CreatedManualLayout._(this, current);
  }
}

/// Only exact post-create GPT identities can construct resolved manual targets.
final class CreatedManualLayout {
  const CreatedManualLayout._(this.approved, this.snapshot);
  final ApprovedManualPlan approved;
  final GptDiskSnapshot snapshot;
  String get rootPath => approved.plan.root.target;
  String get bootPath => approved.plan.boot.target;
  String get espPath => approved.plan.esp.target;
  bool get reusesEsp => !approved.plan.esp.formatOnInstall;
}
