import 'dart:convert';
import 'dart:io';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:test/test.dart';
import 'package:ro_installer/services/privileged_backend.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_localizer.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/services/install_stages/target_finalization_stage.dart';
import 'install_stages/target_finalization_stage_test.dart' as target;

final identity = DeviceIdentity(
  path: '/dev/vda',
  majorMinor: '252:0',
  size: 68719476736,
  diskSequence: 11,
);
Map<String, dynamic> get request => {
  'protocolVersion': 1,
  'operation': 'install-full-disk',
  'disk': identity.path,
  'expectedDevice': identity.expected,
  'retainedSystems': <Object?>[],
  'bootMenu': 'hidden',
};
Map<String, dynamic> get windows => {
  'kind': 'windows',
  'label': 'Windows Boot Manager',
  'disk': '/dev/nvme0n1',
  'partitionNumber': 1,
  'partitionGuid': '8a1b2c3d-0000-4000-8000-0123456789ab',
  'espUuid': 'ABCD-1234',
  'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
};
Map<String, dynamic> get gate => {
  'protocolVersion': 1,
  'type': 'continue',
  'device': identity.json,
};
Stream<List<int>> input(List<Map<String, dynamic>> data) =>
    Stream.value(utf8.encode('${data.map(jsonEncode).join('\n')}\n'));

class BridgeEngine extends InstallService {
  BridgeEngine({
    this.success = true,
    this.useGate = true,
    this.copy,
    this.mutateBeforeGate,
  });
  final void Function(Map<String, dynamic>)? mutateBeforeGate;
  final CopyProgress? copy;
  final bool success;
  final bool useGate;
  Map<String, dynamic>? state;
  @override
  Future<bool> runInstall(
    Map<String, dynamic> state,
    void Function(double, String) onProgress,
    void Function(String) onTechnicalLog, {
    bool isMock = false,
    InstallTranslator? translate,
    Future<void> Function()? beforeFirstMutation,
    void Function(int)? onStage,
    void Function(CopyProgress)? onCopyProgress,
  }) async {
    this.state = Map.of(state);
    mutateBeforeGate?.call(state);
    if (useGate) await beforeFirstMutation!();
    onStage?.call(5);
    if (copy != null) onCopyProgress?.call(copy!);
    onProgress(0.6, 'arbitrary secret must never cross protocol');
    onTechnicalLog('password secret');
    return success;
  }
}

void main() {
  test('retained systems and boot menu reach engine state typed', () async {
    for (final hidden in [true, false]) {
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([
            {
              ...request,
              'retainedSystems': hidden ? <Object?>[] : [windows],
              'bootMenu': hidden ? 'hidden' : 'visible',
            },
            gate,
          ]),
          (_) {},
          service: engine,
          rootCheck: () async => true,
        ),
        0,
      );
      final retained = engine.state!['_retainedSystems'] as List;
      expect(
        retained.map((v) => (v as DetectedSystem).toJson()),
        hidden ? isEmpty : [windows],
      );
      expect(engine.state!['_bootMenuHidden'], hidden);
    }
    // unreadable ESPs force a visible menu even with nothing retained
    final engine = BridgeEngine();
    expect(
      await runPrivilegedBackend(
        input([
          {...request, 'bootMenu': 'visible'},
          gate,
        ]),
        (_) {},
        service: engine,
        rootCheck: () async => true,
      ),
      0,
    );
    expect(engine.state!['_bootMenuHidden'], false);
  });
  test(
    'missing, malformed or inconsistent boot menu data fails closed',
    () async {
      final missingSystems = Map.of(request)..remove('retainedSystems');
      final missingMenu = Map.of(request)..remove('bootMenu');
      for (final invalid in <Map<String, dynamic>>[
        missingSystems,
        missingMenu,
        {...request, 'bootMenu': 'Hidden'},
        {...request, 'bootMenu': true},
        {...request, 'retainedSystems': 'x'},
        {...request, 'retainedSystems': null},
        {
          ...request,
          'bootMenu': 'hidden',
          'retainedSystems': [windows],
        },
        {
          ...request,
          'bootMenu': 'visible',
          'retainedSystems': [
            {...windows, 'loaderPath': '/EFI/../x.efi'},
          ],
        },
        {
          ...request,
          'bootMenu': 'visible',
          'retainedSystems': [
            {...windows, 'kind': 'macos'},
          ],
        },
        {
          ...request,
          'bootMenu': 'visible',
          'retainedSystems': [
            {...windows, 'extra': 1},
          ],
        },
        {
          ...request,
          'bootMenu': 'visible',
          'retainedSystems': List.filled(17, windows),
        },
      ]) {
        final engine = BridgeEngine();
        final events = <Map<String, dynamic>>[];
        expect(
          await runPrivilegedBackend(
            input([invalid, gate]),
            events.add,
            service: engine,
            rootCheck: () async => true,
          ),
          9,
          reason: '$invalid',
        );
        expect(engine.state, isNull);
      }
    },
  );
  test(
    'approved plan is bound through backend request and mutation handshake',
    () async {
      final plan = ApprovedFullDiskPlan(identity);
      final events = <Map<String, dynamic>>[];
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([
            {...request, 'confirmedPlan': plan.json},
            {...gate, 'confirmedPlan': plan.json},
          ]),
          events.add,
          service: engine,
          rootCheck: () async => true,
        ),
        0,
      );
      expect(
        events.singleWhere((v) => v['type'] == 'ready')['confirmedPlan'],
        plan.json,
      );
      expect(engine.state!['_approvedFullDiskPlan'], plan.json);
      for (final wrong in [
        null,
        {...plan.json, 'espBytes': 1},
        {
          ...plan.json,
          'device': {...identity.json, 'diskSequence': 99},
        },
      ]) {
        final engine = BridgeEngine();
        expect(
          await runPrivilegedBackend(
            input([
              {...request, 'confirmedPlan': wrong},
              gate,
            ]),
            (_) {},
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
      }
      for (final wrongGate in [
        gate,
        {...gate, 'confirmedPlan': null},
        {
          ...gate,
          'confirmedPlan': {...plan.json, 'diskSwap': true},
        },
      ]) {
        final events = <Map<String, dynamic>>[];
        expect(
          await runPrivilegedBackend(
            input([
              {...request, 'confirmedPlan': plan.json},
              wrongGate,
            ]),
            events.add,
            service: BridgeEngine(),
            rootCheck: () async => true,
          ),
          9,
        );
        expect(events.last['ok'], false);
      }
    },
  );
  test(
    'backend retained approval rejects a deleted or changed engine plan before ready',
    () async {
      final plan = ApprovedFullDiskPlan(identity);
      for (final remove in [false, true]) {
        final events = <Map<String, dynamic>>[];
        final engine = BridgeEngine(
          mutateBeforeGate: (state) {
            if (remove) {
              state.remove('_approvedFullDiskPlan');
            } else {
              state['selectedDisk'] = '/dev/vdb';
            }
          },
        );
        expect(
          await runPrivilegedBackend(
            input([
              {...request, 'confirmedPlan': plan.json},
              {...gate, 'confirmedPlan': plan.json},
            ]),
            events.add,
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(events.where((v) => v['type'] == 'ready'), isEmpty);
      }
    },
  );
  test(
    'backend copy telemetry requires opt-in and cannot replace terminal authorization',
    () async {
      const value = CopyProgress(phase: 'main', bytesProcessed: 4096);
      for (final enabled in [false, true]) {
        final events = <Map<String, dynamic>>[];
        expect(
          await runPrivilegedBackend(
            input([
              {...request, if (enabled) 'includeCopyProgress': true},
              gate,
            ]),
            events.add,
            service: BridgeEngine(copy: value),
            rootCheck: () async => true,
          ),
          0,
        );
        expect(
          events.where((e) => e['type'] == 'copy-progress').toList(),
          enabled ? [value.toJson()] : isEmpty,
        );
        expect(events.last['ok'], true);
      }
      for (final invalid in [false, null, 1, 'true', {}, []]) {
        final engine = BridgeEngine(copy: value);
        expect(
          await runPrivilegedBackend(
            input([
              {...request, 'includeCopyProgress': invalid},
              gate,
            ]),
            (_) {},
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
      }
    },
  );
  test(
    'validated backend hint reaches the actual firstboot seed writer',
    () async {
      for (final language in installerUiLanguages) {
        final engine = BridgeEngine();
        expect(
          await runPrivilegedBackend(
            input([
              {...request, 'uiLanguage': language},
              gate,
            ]),
            (_) {},
            service: engine,
            rootCheck: () async => true,
          ),
          0,
        );
        final runner = target.RecordingWriter();
        final ctx = target.context(runner);
        ctx.state.addAll(engine.state!);
        expect(
          (await const TargetFinalizationStage().execute(ctx)).success,
          isTrue,
        );
        expect(jsonDecode(runner.writes['/mnt$installerSeedPath']!), {
          'schema_version': 1,
          'installer_ui_language_hint': language,
        });
      }
    },
  );
  test(
    'invalid language hints cannot reach the engine or mutation gate',
    () async {
      for (final language in [
        null,
        true,
        1,
        [],
        {},
        '',
        'TR',
        'tr_TR.UTF-8',
        'tr\n',
        'en;id',
        'x' * 9000,
      ]) {
        final engine = BridgeEngine();
        final events = <Map<String, dynamic>>[];
        expect(
          await runPrivilegedBackend(
            input([
              {...request, 'uiLanguage': language},
              gate,
            ]),
            events.add,
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
        expect(events.where((e) => e['type'] == 'ready'), isEmpty);
      }
    },
  );
  test(
    'fixed normalized full/Btrfs state reuses engine and explicit result',
    () async {
      final events = <Map<String, dynamic>>[];
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([request, gate]),
          events.add,
          service: engine,
          rootCheck: () async => true,
        ),
        0,
      );
      expect(engine.state, {
        'selectedDisk': '/dev/vda',
        'partitionMethod': 'full',
        'fileSystem': 'btrfs',
        'selectedLanguage': 'en',
        '_retainedSystems': isEmpty,
        '_bootMenuHidden': true,
      });
      expect(events.last, {
        'protocolVersion': 1,
        'type': 'result',
        'ok': true,
        'code': 'OK',
      });
      expect(jsonEncode(events), isNot(contains('secret')));
      expect(events.where((e) => e['type'] == 'ready').length, 1);
    },
  );
  test('stage failure or success without gate is failure', () async {
    for (final engine in [
      BridgeEngine(success: false),
      BridgeEngine(useGate: false),
    ]) {
      final events = <Map<String, dynamic>>[];
      expect(
        await runPrivilegedBackend(
          input([request, gate]),
          events.add,
          service: engine,
          rootCheck: () async => true,
        ),
        8,
      );
      expect(events.last['ok'], false);
    }
  });
  test('root required and identity gate cannot switch targets', () async {
    for (final root in [false, true]) {
      final events = <Map<String, dynamic>>[];
      final wrong = {
        'protocolVersion': 1,
        'type': 'continue',
        'device': {...identity.json, 'path': '/dev/sda'},
      };
      expect(
        await runPrivilegedBackend(
          input([request, wrong]),
          events.add,
          service: BridgeEngine(),
          rootCheck: () async => root,
        ),
        9,
      );
      expect(events.last['code'], 'BACKEND_ERROR');
    }
  });
  test(
    'unknown backend fields, versions, paths and operations rejected before engine',
    () async {
      for (final invalid in [
        {...request, 'command': 'sh'},
        {...request, 'protocolVersion': 2},
        {...request, 'protocolVersion': 1.0},
        {...request, 'operation': 'exec'},
        {...request, 'disk': '/dev/vda;id'},
        {
          ...request,
          'expectedDevice': {...identity.expected, 'path': '/dev/sda'},
        },
      ]) {
        final engine = BridgeEngine();
        final events = <Map<String, dynamic>>[];
        expect(
          await runPrivilegedBackend(
            input([invalid, gate]),
            events.add,
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
      }
    },
  );
  test(
    'extra backend messages are rejected before mutation permission',
    () async {
      final events = <Map<String, dynamic>>[];
      expect(
        await runPrivilegedBackend(
          input([
            request,
            gate,
            {'type': 'exec'},
          ]),
          events.add,
          service: BridgeEngine(),
          rootCheck: () async => true,
        ),
        9,
      );
      expect(events.last['code'], 'BACKEND_ERROR');
    },
  );
  test(
    'real nine-stage engine executes under fake runner with one pre-wipe gate',
    () async {
      final runner = FakeCommandRunner();
      final stages = <int>[];
      var gates = 0;
      final ok = await InstallService(commandRunner: runner).runInstall(
        {
          'selectedDisk': '/dev/vda',
          'partitionMethod': 'full',
          'fileSystem': 'btrfs',
          'selectedLanguage': 'en',
        },
        (_, _) {},
        (_) {},
        isMock: true,
        onStage: stages.add,
        beforeFirstMutation: () async {
          gates++;
          expect(runner.wasCommandCalled('wipefs'), false);
        },
      );
      expect(ok, true);
      expect(stages, List.generate(9, (i) => i + 1));
      expect(gates, 1);
      expect(runner.wasCalledWith('wipefs', ['-a', '/dev/vda']), true);
      expect(runner.wasCalledWith('swapoff', ['-a']), false);
      expect(
        runner.commandLog
            .where((c) => c.command.startsWith('mkfs.'))
            .every((c) => c.args.last.startsWith('/dev/vda')),
        true,
      );
    },
  );
  test('failed pre-wipe authorization prevents all disk writes', () async {
    final runner = FakeCommandRunner();
    expect(
      await InstallService(commandRunner: runner).runInstall(
        {
          'selectedDisk': '/dev/vda',
          'partitionMethod': 'full',
          'fileSystem': 'btrfs',
        },
        (_, _) {},
        (_) {},
        isMock: true,
        beforeFirstMutation: () async => throw const FormatException('Denied'),
      ),
      false,
    );
    expect(runner.wasCommandCalled('wipefs'), false);
    expect(runner.wasCommandCalled('sgdisk'), false);
    expect(runner.commandLog.any((c) => c.command.startsWith('mkfs.')), false);
  });

  group('install-replace', () {
    final fixture =
        jsonDecode(
              File('test/fixtures/replace_plan_v1.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final disk = DeviceIdentity.fromJson(fixture['snapshot']['device']);
    Map<String, dynamic> approval() => {
      'intent': jsonDecode(jsonEncode(fixture['plan'])),
      'allocationGuids': {
        'boot': '66666666-6666-6666-6666-666666666666',
        'root': '77777777-7777-7777-7777-777777777777',
      },
      'preservationFingerprint': 'c' * 64,
    };
    Map<String, dynamic> replaceRequest(
      Map<String, dynamic> approved, {
      String operation = 'install-replace',
    }) => {
      ...request,
      'operation': operation,
      'disk': disk.path,
      'expectedDevice': disk.expected,
      'confirmedPlan': approved,
      'sourceSnapshot': fixture['snapshot'],
    };
    Map<String, dynamic> replaceGate(Map<String, dynamic> approved) => {
      ...gate,
      'device': disk.json,
      'confirmedPlan': approved,
    };

    test('binds the approval, the replace state and the gate', () async {
      final events = <Map<String, dynamic>>[];
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([replaceRequest(approval()), replaceGate(approval())]),
          events.add,
          service: engine,
          rootCheck: () async => true,
        ),
        0,
      );
      expect(
        events.singleWhere((v) => v['type'] == 'ready')['confirmedPlan'],
        approval(),
      );
      expect(engine.state!['partitionMethod'], 'replace');
      final approved =
          engine.state!['_approvedManualPlan'] as Map<String, dynamic>;
      expect(approved['approval'], approval());
      expect(engine.state!.containsKey('_approvedFullDiskPlan'), isFalse);
    });
    test('an altered approval or gate stops before any mutation', () async {
      final altered = <Map<String, dynamic> Function()>[
        () => approval()..['intent']['leftovers'][0]['action'] = 'wipe',
        () =>
            approval()
              ..['intent']['replacedContent']['fileSystem'] = 'crypto_LUKS',
        () => approval()
          ..['allocationGuids']['esp'] = '88888888-8888-8888-8888-888888888888',
        () => approval()..['preservationFingerprint'] = 'x',
      ];
      for (final make in altered) {
        final engine = BridgeEngine();
        expect(
          await runPrivilegedBackend(
            input([replaceRequest(make()), replaceGate(make())]),
            (_) {},
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
      }
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([
            replaceRequest(approval()),
            replaceGate(
              approval()..['intent']['leftovers'][0]['action'] = 'wipe',
            ),
          ]),
          (_) {},
          service: engine,
          rootCheck: () async => true,
        ),
        9,
      );
    });
    test('one operation never takes the other\'s approval', () async {
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([
            replaceRequest(approval(), operation: 'install-manual'),
            replaceGate(approval()),
          ]),
          (_) {},
          service: engine,
          rootCheck: () async => true,
        ),
        9,
      );
      expect(engine.state, isNull);
    });
  });

  group('install-shrink', () {
    final fixture =
        jsonDecode(File('test/fixtures/shrink_plan_v1.json').readAsStringSync())
            as Map<String, dynamic>;
    final disk = DeviceIdentity.fromJson(fixture['snapshot']['device']);
    Map<String, dynamic> approval() => {
      'intent': jsonDecode(jsonEncode(fixture['plan'])),
      'allocationGuids': {
        'boot': '66666666-6666-6666-6666-666666666666',
        'root': '77777777-7777-7777-7777-777777777777',
      },
      'preservationFingerprint': 'c' * 64,
      'shrinkDevice': '/dev/vda2',
    };
    Map<String, dynamic> shrinkRequest(
      Map<String, dynamic> approved, {
      String operation = 'install-shrink',
    }) => {
      ...request,
      'operation': operation,
      'disk': disk.path,
      'expectedDevice': disk.expected,
      'confirmedPlan': approved,
      'sourceSnapshot': fixture['snapshot'],
    };
    Map<String, dynamic> shrinkGate(Map<String, dynamic> approved) => {
      ...gate,
      'device': disk.json,
      'confirmedPlan': approved,
    };

    test('binds the approval, the shrink state and the gate', () async {
      final events = <Map<String, dynamic>>[];
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([shrinkRequest(approval()), shrinkGate(approval())]),
          events.add,
          service: engine,
          rootCheck: () async => true,
        ),
        0,
      );
      expect(
        events.singleWhere((v) => v['type'] == 'ready')['confirmedPlan'],
        approval(),
      );
      expect(engine.state!['partitionMethod'], 'shrink');
      final approved =
          engine.state!['_approvedManualPlan'] as Map<String, dynamic>;
      expect(approved['approval'], approval());
      expect(engine.state!.containsKey('_approvedFullDiskPlan'), isFalse);
    });
    test('an altered approval or gate stops before any mutation', () async {
      final altered = <Map<String, dynamic> Function()>[
        () => approval()..['intent']['shrunk']['newEndSector'] -= 2048,
        () => approval()..['intent']['shrunk']['roBytes'] += 4194304,
        () => approval()..remove('shrinkDevice'),
        () => approval()..['shrinkDevice'] = '/dev/vda3',
        () => approval()
          ..['allocationGuids']['esp'] = '88888888-8888-8888-8888-888888888888',
        () => approval()..['preservationFingerprint'] = 'x',
      ];
      for (final make in altered) {
        final engine = BridgeEngine();
        expect(
          await runPrivilegedBackend(
            input([shrinkRequest(make()), shrinkGate(make())]),
            (_) {},
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
      }
      final engine = BridgeEngine();
      expect(
        await runPrivilegedBackend(
          input([
            shrinkRequest(approval()),
            shrinkGate(approval()..['shrinkDevice'] = '/dev/vda3'),
          ]),
          (_) {},
          service: engine,
          rootCheck: () async => true,
        ),
        9,
      );
    });
    test('one operation never takes the other\'s approval', () async {
      for (final operation in ['install-manual', 'install-replace']) {
        final engine = BridgeEngine();
        expect(
          await runPrivilegedBackend(
            input([
              shrinkRequest(approval(), operation: operation),
              shrinkGate(approval()),
            ]),
            (_) {},
            service: engine,
            rootCheck: () async => true,
          ),
          9,
        );
        expect(engine.state, isNull);
      }
    });
  });
}
