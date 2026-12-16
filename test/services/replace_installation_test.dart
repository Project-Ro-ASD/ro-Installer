import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/approved_manual_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/models/replace_candidate.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_stages/leftover_cleanup.dart';
import 'package:ro_installer/services/install_stages/manual_partitioning.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import '../support/prepared_source.dart';
import 'protected_esp_session_test.dart' as e;
import 'helper_client_test.dart' as h;

const espGuid = '22222222-2222-2222-2222-222222222222';
const bootGuid = '66666666-6666-6666-6666-666666666666';
const rootGuid = '77777777-7777-7777-7777-777777777777';
final proof = 'c' * 64;
const leftoverPath = '${e.stage}/EFI/ubuntu';

/// Firmware entries: only 0003 and 0005 start EFI/ubuntu on this very ESP.
const nvram =
    'BootCurrent: 0000\n'
    'Timeout: 1 seconds\n'
    'BootOrder: 0003,0000,0004,0005,0006,0007,0008\n'
    'Boot0000* Windows Boot Manager\tHD(1,GPT,$espGuid,0x800,0x100000)/File(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)WINDOWS.x\n'
    'Boot0003* ubuntu\tHD(1,GPT,$espGuid,0x800,0x100000)/File(\\EFI\\ubuntu\\shimx64.efi)\n'
    'Boot0004* ubuntu on another ESP\tHD(1,GPT,99999999-2222-2222-2222-222222222222,0x800,0x100000)/File(\\EFI\\ubuntu\\shimx64.efi)\n'
    'Boot0005* Ubuntu (efivar 38)\tHD(1,GPT,22222222-2222-2222-2222-222222222222,0x800,0x100000)/\\EFI\\UBUNTU\\grubx64.efi\n'
    'Boot0006* ubuntu, other partition number\tHD(2,GPT,$espGuid,0x800,0x100000)/File(\\EFI\\ubuntu\\shimx64.efi)\n'
    'Boot0007* prefix only\tHD(1,GPT,$espGuid,0x800,0x100000)/File(\\EFI\\ubuntu2\\shimx64.efi)\n'
    'Boot0008* UEFI PXE\tPciRoot(0x0)/Pci(0x2,0x0)/MAC(525400123456,1)\n';

Map<String, dynamic> copy(Object? v) =>
    jsonDecode(jsonEncode(v)) as Map<String, dynamic>;

/// {snapshot, plan} made by the helper's gpt.replace_plan for partition 2,
/// with EFI/ubuntu proven to belong to the replaced system.
Map<String, dynamic> fixture() =>
    jsonDecode(File('test/fixtures/replace_plan_v1.json').readAsStringSync())
        as Map<String, dynamic>;

ApprovedManualPlan approval({
  List<Map<String, dynamic>>? leftovers,
  int? credit,
}) {
  final f = fixture();
  final plan = f['plan'] as Map<String, dynamic>;
  if (leftovers != null) {
    plan['leftovers'] = leftovers;
    if (!leftovers.any((l) => l['action'] == 'delete')) {
      plan['leftoverBytes'] = 0;
    }
  }
  if (credit != null) plan['leftoverBytes'] = credit;
  return ApprovedManualPlan.fromJson({
    'snapshot': f['snapshot'],
    'approval': {
      'intent': plan,
      'allocationGuids': {'boot': bootGuid, 'root': rootGuid},
      'preservationFingerprint': proof,
    },
  });
}

/// The table after the delete and append: N's entry now is the new root.
Map<String, dynamic> created(ApprovedManualPlan plan) {
  final snapshot = copy(plan.plan.snapshot.json);
  final parts = (snapshot['partitions'] as List).cast<Map<String, dynamic>>();
  parts.removeWhere((p) => p['number'] == plan.plan.replaced!.number);
  for (final b in [plan.plan.boot, plan.plan.root]) {
    parts.add({
      'number': b.number,
      'startSector': b.startSector,
      'endSector': b.endSector,
      'typeGuid': b.typeGuid,
      'partitionGuid': plan.allocationGuids[b.role.name],
      'attributesHex': '0000000000000000',
    });
  }
  parts.sort(
    (a, b) => (a['startSector'] as int).compareTo(b['startSector'] as int),
  );
  snapshot['tableFingerprint'] = 'd' * 64;
  return snapshot;
}

class ReplaceGraph extends e.EspGraph {
  ReplaceGraph({this.leftovers, this.credit}) {
    configurePreparedSource(this, disk: '/dev/vda', diskBytes: 274877906944);
    addResponse('uname', ['-m'], stdout: 'x86_64');
  }
  final List<Map<String, dynamic>>? leftovers;
  final int? credit;

  /// An EFI/fedora folder already on the reused ESP.
  bool fedoraExists = false;
  ApprovedManualPlan get approved =>
      approval(leftovers: leftovers, credit: credit);
  final faults = <String>{};
  bool isCreated = false, deleted = false, leftoverGone = false;
  final writes = <String, String>{};

  /// Marks commands in order, also the ones handled by the base graphs.
  final order = <String>[];

  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    CommandResult result([String data = '', int code = 0]) {
      commandLog.add(RecordedCommand(command: command, args: args));
      return CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: code,
        stdout: data,
        stderr: '',
      );
    }

    order.add('$command ${args.join(' ')}');
    if (stdinText != null && args.isNotEmpty) writes[args.last] = stdinText;
    if (command == 'lsblk' && args.first == '-dnro') {
      return result(
        args.last == approved.plan.esp.target
            ? '8:1'
            : '8:${args.last[args.last.length - 1]}',
      );
    }
    if (command == '/usr/bin/python3' && args.contains('--layout')) {
      return result(
        jsonEncode(
          isCreated
              ? {
                  'snapshot': created(approved),
                  'preservationFingerprint': proof,
                }
              : {
                  'snapshot': approved.plan.snapshot.json,
                  'preservationFingerprint': proof,
                },
        ),
      );
    }
    if (command == 'wipefs' && args.first == '-a') {
      return result('', faults.contains('wipefs') ? 1 : 0);
    }
    if (command == 'wipefs' && args.first == '--noheadings') {
      final root = args.last == approved.plan.root.target;
      return result(
        root
            ? (faults.contains('signature') ? 'btrfs\nntfs\n' : 'btrfs\n')
            : 'ext4\n',
      );
    }
    if (command == 'sfdisk' && args.contains('--delete')) {
      if (faults.contains('delete')) return result('', 1);
      deleted = true;
      return result();
    }
    if (command == 'sfdisk' && args.contains('--append')) {
      if (faults.contains('append')) return result('', 1);
      isCreated = true;
      return result();
    }
    if (command == 'test' &&
        fedoraExists &&
        (args.last == '${e.stage}/EFI/fedora' ||
            args.last == '${e.probe}/EFI/fedora')) {
      return result('', args.first == '-L' ? 1 : 0);
    }
    if (command == 'test' && args.last == leftoverPath) {
      return result('', leftoverGone ? 1 : 0);
    }
    if (command == 'rm' && args.last == leftoverPath) {
      if (faults.contains('rm')) return result('', 1);
      leftoverGone = true;
      return result();
    }
    if (command == '/usr/bin/python3' &&
        args.contains('--efi-budget') &&
        faults.contains('space') &&
        !leftoverGone) {
      return result(
        jsonEncode({
          'requiredBytes': 20000000,
          'availableBytes': 1,
          'sourceBytes': 1000000,
          'fileCount': 2,
          'clusterBytes': 4096,
          'sufficient': false,
        }),
      );
    }
    if (command == 'efibootmgr' && args.length == 1 && args.single == '-v') {
      return result(nvram);
    }
    if (command == 'efibootmgr' && args.contains('-B')) {
      return result('', faults.contains('nvram') ? 1 : 0);
    }
    return super.run(
      command,
      args,
      isMock: isMock,
      onLog: onLog,
      timeout: timeout,
      stdinText: stdinText,
    );
  }
}

Map<String, dynamic> state(ReplaceGraph g) => {
  'selectedDisk': '/dev/vda',
  'partitionMethod': 'replace',
  'fileSystem': 'btrfs',
  '_approvedManualPlan': g.approved.json,
};

InstallService service(
  ReplaceGraph graph, {
  void Function(StageContext)? observe,
}) => InstallService(
  commandRunner: graph,
  sessionFactory: (_) async => graph.session(),
  contextObserver: observe,
);

void empty(ReplaceGraph graph) => expect(
  graph.rows.where((m) => m.target == '/mnt' || m.target.startsWith('/mnt/')),
  isEmpty,
);

int at(ReplaceGraph g, String prefix) =>
    g.order.indexWhere((c) => c.startsWith(prefix));

ReplaceCandidate replaceCandidateFor(GptDiskSnapshot snapshot) {
  final p = snapshot.partitions.firstWhere((p) => p.number == 2);
  return ReplaceCandidate.fromJson({
    'number': 2,
    'sizeBytes':
        (p.endSector - p.startSector + 1) * snapshot.logicalSectorBytes,
    'typeGuid': p.typeGuid,
    'label': 'Windows',
    'fileSystem': 'ntfs',
    'fsUuid': '1a2b3c4d5e6f7a8b',
    'usedBytes': 4096,
    'system': {'kind': 'windows', 'name': 'Windows 11'},
    'replaceable': true,
    'reason': null,
    'linkedBoot': null,
  });
}

void main() {
  test(
    'replace wipes and deletes N, appends the slots and installs all nine stages',
    () async {
      final g = ReplaceGraph();
      final stages = <int>[], logs = <String>[];
      StageContext? ctx;
      final runner = service(g, observe: (c) => ctx = c);
      expect(
        await runner.runInstall(
          state(g),
          (_, _) {},
          logs.add,
          isMock: true,
          onStage: stages.add,
        ),
        true,
        reason: logs.join('\n'),
      );
      expect(stages, List.generate(9, (i) => i + 1));
      // Exactly one wipe, of N, then N's entry goes, then the new slots.
      expect(
        g.commandLog
            .where((c) => c.command == 'wipefs' && c.args.first == '-a')
            .map((c) => c.args),
        [
          ['-a', '/dev/vda2'],
        ],
      );
      expect(
        g.wasCalledWith('sfdisk', [
          '--delete',
          '--no-reread',
          '--no-tell-kernel',
          '--wipe',
          'never',
          '--wipe-partitions',
          'never',
          '/dev/vda',
          '2',
        ]),
        true,
      );
      final wipe = at(g, 'wipefs -a'),
          delete = at(g, 'sfdisk --delete'),
          append = at(g, 'sfdisk --append'),
          partprobe = at(g, 'partprobe'),
          settle = at(g, 'udevadm settle');
      expect(wipe, greaterThan(0));
      expect(wipe, lessThan(delete));
      expect(delete, lessThan(append));
      expect(append, lessThan(partprobe));
      expect(partprobe, lessThan(settle));
      expect(g.writes['/dev/vda'], contains('name="RoASD_Boot"'));
      expect(g.writes['/dev/vda'], contains('name="RoASD_Root"'));
      expect(g.writes['/dev/vda'], contains('uuid=$rootGuid'));
      // Layout A in N's range on the reused ESP.
      expect(g.wasCommandCalled('mkfs.fat'), false);
      expect(
        g.wasCalledWith('mkfs.ext4', ['-F', '-L', 'RoASD_Boot', '/dev/vda3']),
        true,
      );
      expect(
        g.wasCalledWith('mkfs.btrfs', ['-f', '-L', 'Ro-ASD', '/dev/vda2']),
        true,
      );
      // The proven folder goes while the full ESP view is writable, before
      // the space check and before any boot file is written.
      expect(
        g.wasCalledWith('rm', ['-r', '--one-file-system', '--', leftoverPath]),
        true,
      );
      expect(
        at(g, 'rm -r'),
        lessThan(g.order.lastIndexWhere((c) => c.contains('--efi-budget'))),
      );
      expect(at(g, 'rm -r'), lessThan(at(g, 'efibootmgr -c')));
      expect(
        g.commandLog.where((c) => c.command == 'rm' && c.args.contains('-r')),
        hasLength(1),
      );
      // Only the two entries of EFI/ubuntu on this ESP, before the new one.
      expect(
        g.commandLog
            .where((c) => c.command == 'efibootmgr' && c.args.contains('-B'))
            .map((c) => c.args),
        [
          ['-b', '0003', '-B'],
          ['-b', '0005', '-B'],
        ],
      );
      expect(at(g, 'efibootmgr -b 0005'), lessThan(at(g, 'efibootmgr -c')));
      // Each new file system is the only signature on its partition.
      for (final dev in ['/dev/vda2', '/dev/vda3']) {
        expect(
          g.wasCalledWith('wipefs', ['--noheadings', '--output', 'TYPE', dev]),
          true,
        );
      }
      final metadata = jsonDecode(g.writes['/mnt$installMetadataPath']!);
      expect(metadata['install_mode'], 'replace');
      expect(
        isValidInstallerHandoff(
          jsonDecode(g.writes['/mnt$installerSeedPath']!),
          metadata,
          expectedMode: 'replace',
        ),
        true,
      );
      expect(ctx!.leftoverCleanup, LeftoverCleanup.done);
      expect(runner.lastOutcome!.leftoverCleanup, LeftoverCleanup.done);
      expect(runner.lastOutcome!.success, true);
      empty(g);
    },
  );

  for (final fault in ['wipefs', 'delete', 'append']) {
    test(
      '$fault failure stops partitioning before anything is formatted',
      () async {
        final g = ReplaceGraph()..faults.add(fault);
        final runner = service(g);
        expect(
          await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
          false,
        );
        expect(runner.lastOutcome!.primaryFailure, 'STAGE_2_FAILED');
        expect(
          g.commandLog.where((c) => c.command.startsWith('mkfs.')),
          isEmpty,
        );
        expect(g.wasCommandCalled('partprobe'), false);
        if (fault == 'wipefs') expect(g.wasCommandCalled('sfdisk'), false);
        if (fault == 'delete') {
          expect(
            g.order.where((c) => c.startsWith('sfdisk --append')),
            isEmpty,
          );
        }
        empty(g);
      },
    );
  }

  test('a stale replace approval never wipes or deletes', () async {
    final g = ReplaceGraph();
    final data = state(g);
    var calls = 0;
    final runner = service(g);
    expect(
      await runner.runInstall(
        data,
        (_, _) {},
        (_) {},
        isMock: true,
        beforeFirstMutation: () async {
          calls++;
          data['partitionMethod'] = 'manual';
        },
      ),
      false,
    );
    expect(calls, 1);
    expect(g.wasCommandCalled('wipefs'), false);
    expect(g.wasCommandCalled('sfdisk'), false);
    empty(g);
  });

  test('a replace approval is refused under the manual method', () async {
    final g = ReplaceGraph();
    final runner = service(g);
    expect(
      await runner.runInstall(
        state(g)..['partitionMethod'] = 'manual',
        (_, _) {},
        (_) {},
        isMock: true,
      ),
      false,
    );
    expect(runner.lastOutcome!.primaryFailure, 'PREFLIGHT_FAILED');
    expect(g.wasCommandCalled('wipefs'), false);
    expect(g.wasCommandCalled('sfdisk'), false);
  });

  test(
    'a failed folder delete is a warning when the ESP still has room',
    () async {
      final g = ReplaceGraph()..faults.add('rm');
      final logs = <String>[];
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
        true,
        reason: logs.join('\n'),
      );
      expect(runner.lastOutcome!.leftoverCleanup, LeftoverCleanup.failed);
      expect(g.wasCommandCalled('efibootmgr'), true);
      empty(g);
    },
  );

  test(
    'ESP short of room only through the leftover: preflight passes, the delete makes room',
    () async {
      final g = ReplaceGraph()..faults.add('space');
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
        true,
      );
      expect(runner.lastOutcome!.leftoverCleanup, LeftoverCleanup.done);
    },
  );

  test(
    'failed delete and no room fails stage 4 before any boot file is written',
    () async {
      final g = ReplaceGraph()..faults.addAll(['space', 'rm']);
      final logs = <String>[];
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
        false,
      );
      expect(runner.lastOutcome!.primaryFailure, 'STAGE_4_FAILED');
      expect(
        logs.join('\n'),
        contains('EFI bölümünde yer kalmadı; eski sistemin klasörü silinemedi'),
      );
      expect(g.wasCommandCalled('efibootmgr'), false);
      expect(
        g.commandLog.where(
          (c) =>
              c.command == 'rsync' &&
              c.args.any((a) => a.contains('/boot/efi')),
        ),
        isEmpty,
      );
      empty(g);
    },
  );

  test('the same ESP is still short without leftovers to delete', () async {
    final g = ReplaceGraph(leftovers: const [])..faults.add('space');
    // Without a delete verdict the old free space is the only measure.
    g.insufficient = true;
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      false,
    );
    expect(runner.lastOutcome!.primaryFailure, 'PREFLIGHT_FAILED');
    expect(g.wasCommandCalled('wipefs'), false);
  });

  test('failed firmware entry removal is a warning', () async {
    final g = ReplaceGraph()..faults.add('nvram');
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      true,
    );
    expect(runner.lastOutcome!.leftoverCleanup, LeftoverCleanup.failed);
    expect(g.wasCommandCalled('efibootmgr'), true);
  });

  test('hide and keep leftovers touch neither folders nor entries', () async {
    final g = ReplaceGraph(
      leftovers: const [
        {'directory': 'debian', 'kind': 'linux', 'action': 'keep'},
        {'directory': 'ubuntu', 'kind': 'linux', 'action': 'hide'},
      ],
    );
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      true,
    );
    expect(
      g.commandLog.where((c) => c.command == 'rm' && c.args.contains('-r')),
      isEmpty,
    );
    expect(g.wasCalledWith('efibootmgr', ['-v']), false);
    expect(g.commandLog.where((c) => c.args.contains('-B')), isEmpty);
    expect(runner.lastOutcome!.leftoverCleanup, isNull);
  });

  test('an old signature left on the new root fails validation', () async {
    final g = ReplaceGraph()..faults.add('signature');
    final logs = <String>[];
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
      false,
    );
    expect(runner.lastOutcome!.primaryFailure, 'STAGE_8_FAILED');
    empty(g);
  });

  test('deletable leftovers are re-checked against unsafe names', () {
    ApprovedManualPlan with_(String dir) => approval(
      leftovers: [
        {'directory': dir, 'kind': 'linux', 'action': 'delete'},
      ],
    );
    expect(deletableLeftoverDirectories(with_('ubuntu')), ['ubuntu']);
    for (final bad in ['.hidden', 'Microsoft', 'BOOT', 'fedora', '...']) {
      expect(deletableLeftoverDirectories(with_(bad)), isEmpty, reason: bad);
    }
    expect(deletableLeftoverDirectories(null), isEmpty);
  });

  test(
    'validate-replace-plan waits 150 s, not the default read timeout',
    () async {
      expect(
        HelperClient.replaceValidationTimeout,
        const Duration(seconds: 150),
      );
      final f = fixture();
      final snapshot = approval().plan.snapshot;
      final process = h.FakeHelperProcess(
        Stream.fromFuture(
          Future.delayed(
            const Duration(milliseconds: 60),
            () => utf8.encode(
              '${jsonEncode({
                ...h.result('validate-replace-plan', {'plan': f['plan']}),
                'protocolVersion': 2,
              })}\n',
            ),
          ),
        ),
      );
      final client = HelperClient(
        protocolVersion: 2,
        start: (_, _) async => process,
        readTimeout: const Duration(milliseconds: 10),
      );
      final candidate = replaceCandidateFor(snapshot);
      final plan = await client.validateReplacePlan(
        snapshot,
        candidate,
        systemsFingerprint: 'cd' * 32,
      );
      expect(plan.replacedNumber, 2);
    },
  );

  test(
    'the preflight credits only the deleted bytes the helper measured',
    () async {
      // available 1 + credit 1000 < required 20000000: refused, nothing wiped.
      final g = ReplaceGraph(credit: 1000)..faults.add('space');
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
        false,
      );
      expect(runner.lastOutcome!.primaryFailure, 'PREFLIGHT_FAILED');
      expect(g.wasCommandCalled('wipefs'), false);
      expect(g.wasCommandCalled('sfdisk'), false);
    },
  );

  test('EFI/fedora of the replaced system is reused and rewritten', () async {
    final g = ReplaceGraph(
      leftovers: const [
        {'directory': 'Fedora', 'kind': 'linux', 'action': 'hide'},
        {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'},
      ],
    )..fedoraExists = true;
    final logs = <String>[];
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
      true,
      reason: logs.join('\n'),
    );
    // The existing folder is the owned bind target; it is never recreated
    // and never deleted, and only the deleted folder's entries go.
    expect(g.wasCalledWith('mkdir', ['${e.stage}/EFI/fedora']), false);
    expect(
      g.wasCalledWith('mount', ['--bind', '${e.stage}/EFI/fedora', e.owned]),
      true,
    );
    expect(
      g.commandLog.where(
        (c) => c.command == 'rm' && c.args.any((a) => a.contains('fedora')),
      ),
      isEmpty,
    );
    expect(
      g.commandLog
          .where((c) => c.command == 'efibootmgr' && c.args.contains('-B'))
          .map((c) => c.args[1]),
      ['0003', '0005'],
    );
    expect(runner.lastOutcome!.success, true);
    empty(g);
  });

  test('EFI/fedora owned by another system is still refused', () async {
    for (final action in ['keep', null]) {
      final g = ReplaceGraph(
        leftovers: [
          if (action != null)
            {'directory': 'fedora', 'kind': 'linux', 'action': action},
          {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'},
        ],
      )..fedoraExists = true;
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
        false,
      );
      expect(runner.lastOutcome!.primaryFailure, 'PREFLIGHT_FAILED');
      expect(g.wasCommandCalled('wipefs'), false);
      expect(g.wasCommandCalled('sfdisk'), false);
    }
  });

  test('a missing wipefs is named before any mutation', () async {
    final g = ReplaceGraph();
    g.addResponse('sh', [
      '-c',
      'command -v sfdisk >/dev/null 2>&1 && command -v wipefs >/dev/null 2>&1',
    ], exitCode: 1);
    var gate = 0;
    final ctx = StageContext(
      state: state(g),
      log: (_) {},
      onProgress: (_, _) {},
      commandRunner: g,
      approvedManualPlan: g.approved,
      beforeFirstMutation: () async => gate++,
      runCmd:
          (
            cmd,
            args,
            log, {
            bool isMock = false,
            List<int> allowedExitCodes = const [0],
          }) async => false,
    );
    final result = await partitionApprovedManual(ctx);
    expect(result.success, false);
    expect(result.message, 'sfdisk veya wipefs bulunamadı.');
    expect(gate, 0);
    expect(g.wasCommandCalled('wipefs'), false);
  });
}
