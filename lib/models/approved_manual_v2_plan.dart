import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_plan_v2.dart';

/// One step of the executor program the helper approved (gpt
/// `executor_steps_v2`): `delete`/`entry`/`create`/`table` are table writes
/// done by ro_installer_partition.py; `shrink`/`grow`/`format` are file-system
/// writes the backend runs on the node that worker resolved.
final class ManualV2Step {
  const ManualV2Step._(
    this.kind, {
    this.number,
    this.numbers = const [],
    this.fileSystem,
    this.targetBytes,
    this.inspectionFingerprint,
    this.oldBytes,
  });
  final String kind;
  final int? number, targetBytes, oldBytes;
  final List<int> numbers;
  final String? fileSystem, inspectionFingerprint;

  static const tableKinds = {'delete', 'entry', 'create', 'table'};
  static const _keys = {
    'delete': {'kind', 'numbers'},
    'shrink': {
      'kind',
      'number',
      'fileSystem',
      'targetBytes',
      'inspectionFingerprint',
    },
    'entry': {'kind', 'number'},
    'grow': {'kind', 'number', 'fileSystem', 'oldBytes'},
    'create': {'kind', 'numbers'},
    'table': {'kind'},
    'format': {'kind', 'number', 'fileSystem'},
  };
  bool get writesTable => tableKinds.contains(kind);

  static int _count(Object? value, int low, int high) {
    if (value is! int || value < low || value > high) {
      throw const FormatException('Invalid executor step');
    }
    return value;
  }

  factory ManualV2Step.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value['kind'] is! String ||
        !_keys.containsKey(value['kind']) ||
        !exactFields(value, _keys[value['kind']]!)) {
      throw const FormatException('Invalid executor step');
    }
    final kind = value['kind'] as String;
    List<int> numbers = const [];
    if (value.containsKey('numbers')) {
      final raw = value['numbers'];
      if (raw is! List || raw.isEmpty || raw.length > 128) {
        throw const FormatException('Invalid executor step');
      }
      numbers = List.unmodifiable([for (final n in raw) _count(n, 1, 4096)]);
    }
    final fingerprint = value['inspectionFingerprint'];
    if (value.containsKey('inspectionFingerprint') &&
        (fingerprint is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint))) {
      throw const FormatException('Invalid executor step');
    }
    return ManualV2Step._(
      kind,
      number: value.containsKey('number')
          ? _count(value['number'], 1, 4096)
          : null,
      numbers: numbers,
      fileSystem: value['fileSystem'] as String?,
      targetBytes: value.containsKey('targetBytes')
          ? _count(value['targetBytes'], 1048576, maximumSnapshotBytes)
          : null,
      inspectionFingerprint: fingerprint as String?,
      oldBytes: value.containsKey('oldBytes')
          ? _count(value['oldBytes'], 1048576, maximumSnapshotBytes)
          : null,
    );
  }
}

/// The helper's v2 manual approval as the backend receives it: the v2
/// snapshot, the resolved plan (rebuilt here from its own request and required
/// to be identical), the helper's identities, proof spec and preservation
/// fingerprint, and the executor program. The program's shape is checked
/// against the plan here; ro_installer_partition.py rebuilds it exactly before
/// every table write.
final class ApprovedManualV2Plan {
  ApprovedManualV2Plan._(this.plan, this.approval, this.steps, this.json);
  final ManualPlanV2 plan;
  final Map<String, dynamic> approval;
  final List<ManualV2Step> steps;

  /// `{snapshot, approval}`: also the executor's stdin.
  final Map<String, dynamic> json;

  static const approvalKeys = {
    'intent',
    'allocationGuids',
    'proofSpec',
    'preservationFingerprint',
    'steps',
    'reusesEspFedora',
    'keptFreeBytes',
  };

  /// Phase 2a / D: the free bytes (f_bavail of the read-only mount) of every
  /// partition kept unformatted at /, /boot or /var, which the helper proved
  /// empty (nothing but an empty lost+found, clean, no journal or log
  /// replay, a unique UUID) at admission and again at the ready gate; by
  /// number. Exactly those rows; empty for every other plan.
  Map<int, int> get keptFreeBytes => {
    for (final e in (approval['keptFreeBytes'] as Map<String, dynamic>).entries)
      int.parse(e.key): e.value as int,
  };

  /// D2: the helper proved that the kept ESP's `EFI/fedora` belongs to a
  /// system this plan erases (its GRUB stub names that system's unique
  /// identity), so the mount session may rewrite that folder in place. Only
  /// ever true on an existing table with a kept ESP at /boot/efi.
  bool get reusesEspFedora => approval['reusesEspFedora'] as bool;

  DeviceIdentity get device => plan.snapshot.device;
  int get logicalSectorBytes => plan.snapshot.logicalSectorBytes;

  /// The resize rows a ready gate re-inspects with a facts engine (XFS has none).
  int get inspectedResizes => plan.partitions
      .where((p) => p.operation == ManualV2Kind.resize && p.fileSystem != 'xfs')
      .length;

  ManualPlanV2Partition row(int number) =>
      plan.partitions.firstWhere((p) => p.number == number);

  factory ApprovedManualV2Plan.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {'snapshot', 'approval'}) ||
        value['approval'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid manual v2 approval');
    }
    final approval = value['approval'] as Map<String, dynamic>;
    final intent = approval['intent'];
    final rawSteps = approval['steps'];
    final fingerprint = approval['preservationFingerprint'];
    if (!exactFields(approval, approvalKeys) ||
        intent is! Map<String, dynamic> ||
        approval['allocationGuids'] is! Map<String, dynamic> ||
        approval['proofSpec'] is! Map<String, dynamic> ||
        rawSteps is! List ||
        rawSteps.length > 4 * ManualPlanV2Rules.maxPartitions) {
      throw const FormatException('Invalid manual v2 approval');
    }
    final snapshot = DiskTableSnapshot.fromJson(value['snapshot']);
    if (snapshot is GptDiskSnapshot && snapshot.schemaVersion != 2) {
      throw const FormatException('A v2 snapshot is required');
    }
    final ManualPlanV2 plan;
    try {
      plan = ManualPlanV2.build(
        snapshot: value['snapshot'],
        request: requestFromIntent(intent),
      );
    } on FormatException {
      throw const FormatException('Manual v2 intent is not a resolved plan');
    }
    if (!samePlanValue(plan.intentJson, intent)) {
      throw const FormatException('Manual v2 intent mismatch');
    }
    if ((fingerprint == null) != plan.newTable ||
        fingerprint != null &&
            (fingerprint is! String ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint))) {
      throw const FormatException('Invalid preservation fingerprint');
    }
    final reuses = approval['reusesEspFedora'];
    if (reuses is! bool ||
        reuses &&
            (plan.newTable ||
                !plan.partitions.any(
                  (p) =>
                      p.operation == ManualV2Kind.keep &&
                      p.mountPoint == '/boot/efi',
                ))) {
      throw const FormatException('Invalid EFI/fedora reuse verdict');
    }
    final kept = approval['keptFreeBytes'];
    final keptRows = {
      for (final p in plan.partitions)
        if (p.operation == ManualV2Kind.keep &&
            ManualPlanV2Rules.emptyProofMountPoints.contains(p.mountPoint))
          '${p.number}',
    };
    if (kept is! Map<String, dynamic> ||
        !exactFields(kept, keptRows) ||
        kept.values.any(
          (v) => v is! int || v < 0 || v > maximumSnapshotBytes,
        )) {
      throw const FormatException('Invalid kept file system proof');
    }
    final steps = List<ManualV2Step>.unmodifiable(
      rawSteps.map(ManualV2Step.fromJson),
    );
    _checkProgram(plan, steps);
    return ApprovedManualV2Plan._(plan, approval, steps, value);
  }

  /// Shape of the program against the plan (the full rebuild is the
  /// writer's): a new table is one first table step; table and file-system
  /// steps name exactly the plan's rows; every format step comes last, one per
  /// created or formatted row in disk order.
  static void _checkProgram(ManualPlanV2 plan, List<ManualV2Step> steps) {
    void require(bool condition) {
      if (!condition) throw const FormatException('Invalid executor program');
    }

    final rows = {for (final p in plan.partitions) p.number: p};
    final formats = [
      for (final p in plan.partitions)
        if (p.operation == ManualV2Kind.create ||
            p.operation == ManualV2Kind.format)
          p.number,
    ];
    final firstFormat = steps.indexWhere((s) => s.kind == 'format');
    final head = firstFormat < 0 ? steps : steps.sublist(0, firstFormat);
    final tail = firstFormat < 0
        ? <ManualV2Step>[]
        : steps.sublist(firstFormat);
    require(tail.every((s) => s.kind == 'format'));
    require(samePlanValue([for (final s in tail) s.number], formats));
    for (final s in tail) {
      require(s.fileSystem == rows[s.number]!.fileSystem);
    }
    require(head.every((s) => s.kind != 'table') || plan.newTable);
    if (plan.newTable) {
      require(head.length == 1 && head.single.kind == 'table');
      return;
    }
    final removed = [for (final p in plan.removed) p.number];
    final deletes = head.where((s) => s.kind == 'delete').toList();
    require(
      removed.isEmpty
          ? deletes.isEmpty
          : deletes.length == 1 &&
                head.first == deletes.single &&
                samePlanValue(deletes.single.numbers, removed),
    );
    final created = [
      for (final p in plan.partitions)
        if (p.operation == ManualV2Kind.create) p.number,
    ]..sort();
    final creates = head.where((s) => s.kind == 'create').toList();
    require(
      created.isEmpty
          ? creates.isEmpty
          : creates.length == 1 &&
                head.last == creates.single &&
                samePlanValue(creates.single.numbers, created),
    );
    for (final s in head) {
      switch (s.kind) {
        case 'shrink' || 'grow':
          final row = rows[s.number];
          require(
            row != null &&
                row.operation == ManualV2Kind.resize &&
                row.fileSystem == s.fileSystem &&
                (s.kind == 'shrink') == (row.endSector < row.oldEndSector!),
          );
          final sector = plan.snapshot.logicalSectorBytes;
          require(
            s.kind == 'grow'
                ? s.oldBytes ==
                      (row!.oldEndSector! - row.startSector + 1) * sector
                : s.targetBytes ==
                      (row!.endSector - row.startSector + 1) * sector,
          );
        case 'entry':
          final row = rows[s.number];
          require(
            row != null &&
                (row.operation == ManualV2Kind.resize ||
                    row.operation == ManualV2Kind.format),
          );
        case 'delete' || 'create':
          break;
        default:
          require(false);
      }
    }
    final resized = [
      for (final p in plan.partitions)
        if (p.operation == ManualV2Kind.resize) p.number,
    ]..sort();
    require(
      samePlanValue(
        [
          for (final s in head)
            if (s.kind == 'shrink' || s.kind == 'grow') s.number,
        ]..sort(),
        resized,
      ),
    );
  }

  bool matchesState(Map<String, dynamic> state) =>
      state['selectedDisk'] == device.path &&
      state['partitionMethod'] == 'manual' &&
      samePlanValue(state['_approvedManualV2Plan'], json);
}

/// The canonical v2 request a resolved plan was made from (gpt
/// `request_from_plan_v2`): every row carries its operation's fields.
Map<String, dynamic> requestFromIntent(Map<String, dynamic> intent) {
  final sector = intent['logicalSectorBytes'];
  final rows = intent['partitions'];
  final removed = intent['removed'];
  if (sector is! int ||
      (sector != 512 && sector != 4096) ||
      rows is! List ||
      removed is! List ||
      intent['newTable'] is! bool) {
    throw const FormatException('Invalid manual v2 intent');
  }
  final spm = ManualPlanV2Rules.mib ~/ sector;
  final newTable = intent['newTable'] as bool;
  const own = {
    'keep': ['fileSystem', 'mountPoint', 'mountOptions'],
    'resize': ['fileSystem', 'mountPoint', 'mountOptions'],
    'format': [
      'fileSystem',
      'mountPoint',
      'label',
      'mountOptions',
      'gptName',
      'flags',
      'reservedPercent',
    ],
    'create': [
      'fileSystem',
      'mountPoint',
      'label',
      'mountOptions',
      'gptName',
      'flags',
      'reservedPercent',
    ],
  };
  final operations = <Map<String, dynamic>>[
    if (!newTable)
      for (final r in removed)
        {'kind': 'delete', 'number': (r as Map<String, dynamic>)['number']},
  ];
  for (final raw in rows) {
    if (raw is! Map<String, dynamic> ||
        raw['operation'] is! String ||
        !own.containsKey(raw['operation']) ||
        raw['startSector'] is! int ||
        raw['endSector'] is! int) {
      throw const FormatException('Invalid manual v2 intent');
    }
    final kind = raw['operation'] as String;
    final start = raw['startSector'] as int;
    final length = (raw['endSector'] as int) - start + 1;
    final op = <String, dynamic>{'kind': kind};
    if (kind == 'create') {
      if (start % spm != 0 || length % spm != 0) {
        throw const FormatException('Invalid manual v2 intent');
      }
      op['startMiB'] = start ~/ spm;
      op['sizeMiB'] = length ~/ spm;
    } else {
      op['number'] = raw['number'];
    }
    if (kind == 'resize') {
      if (length % spm != 0) {
        throw const FormatException('Invalid manual v2 intent');
      }
      op['sizeMiB'] = length ~/ spm;
    }
    for (final key in own[kind]!) {
      if (!raw.containsKey(key)) {
        throw const FormatException('Invalid manual v2 intent');
      }
      op[key] = raw[key];
    }
    if ((kind == 'create' || kind == 'format') && raw.containsKey('encrypt')) {
      op['encrypt'] = raw['encrypt'];
    }
    operations.add(op);
  }
  return {
    'schemaVersion': 2,
    'mode': 'manual',
    'newTable': newTable,
    'operations': operations,
    if (intent.containsKey('subvolumes')) 'subvolumes': intent['subvolumes'],
  };
}
