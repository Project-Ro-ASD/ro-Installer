import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import 'package:test/test.dart';

StageContext ctx({List<DetectedSystem>? retained, bool? hidden}) {
  final runner = FakeCommandRunner();
  return StageContext(
    state: {},
    log: (_) {},
    onProgress: (_, _) {},
    commandRunner: runner,
    runCmd: (_, _, _, {isMock = false, allowedExitCodes = const [0]}) async =>
        true,
    retainedSystems: retained ?? const [],
    bootMenuHidden: hidden ?? false,
  );
}

void main() {
  test('StageContext carries retained systems and menu state', () {
    final system = DetectedSystem.fromJson({
      'kind': 'linux',
      'label': 'Fedora',
      'disk': '/dev/sda',
      'partitionNumber': 1,
      'partitionGuid': '8a1b2c3d-0000-4000-8000-0123456789ab',
      'espUuid': 'ABCD-1234',
      'loaderPath': '/EFI/fedora/shimx64.efi',
    });
    final value = ctx(retained: [system], hidden: false);
    expect(value.retainedSystems, [system]);
    expect(value.bootMenuHidden, false);
    expect(ctx().retainedSystems, isEmpty);
  });
  DetectedSystem linux() => DetectedSystem.fromJson({
    'kind': 'linux',
    'label': 'Fedora',
    'disk': '/dev/sda',
    'partitionNumber': 1,
    'partitionGuid': '8a1b2c3d-0000-4000-8000-0123456789ab',
    'espUuid': 'ABCD-1234',
    'loaderPath': '/EFI/fedora/shimx64.efi',
  });
  Future<({bool ok, StageContext? ctx, FakeCommandRunner runner})> run(
    Map<String, dynamic> extra,
  ) async {
    final runner = FakeCommandRunner();
    StageContext? seen;
    final ok =
        await InstallService(
          commandRunner: runner,
          contextObserver: (c) => seen = c,
        ).runInstall(
          {
            'selectedDisk': '/dev/vda',
            'partitionMethod': 'full',
            'fileSystem': 'btrfs',
            ...extra,
          },
          (_, _) {},
          (_) {},
          isMock: true,
        );
    return (ok: ok, ctx: seen, runner: runner);
  }

  test('neither key defaults to visible menu with nothing retained', () async {
    final r = await run({});
    expect(r.ok, true);
    expect(r.ctx!.retainedSystems, isEmpty);
    expect(r.ctx!.bootMenuHidden, false);
  });
  test('valid pairs reach the stage context unchanged', () async {
    final system = linux();
    final visible = await run({
      '_retainedSystems': [system],
      '_bootMenuHidden': false,
    });
    expect(visible.ok, true);
    expect(visible.ctx!.retainedSystems, [system]);
    expect(visible.ctx!.bootMenuHidden, false);
    final hidden = await run({
      '_retainedSystems': <DetectedSystem>[],
      '_bootMenuHidden': true,
    });
    expect(hidden.ok, true);
    expect(hidden.ctx!.retainedSystems, isEmpty);
    expect(hidden.ctx!.bootMenuHidden, true);
  });
  test(
    'partial, mistyped or inconsistent state is rejected before any stage',
    () async {
      for (final extra in <Map<String, dynamic>>[
        {'_retainedSystems': <DetectedSystem>[]},
        {'_bootMenuHidden': true},
        {'_bootMenuHidden': false},
        {
          '_retainedSystems': [linux()],
          '_bootMenuHidden': 'false',
        },
        {'_retainedSystems': <DetectedSystem>[], '_bootMenuHidden': null},
        {'_retainedSystems': null, '_bootMenuHidden': false},
        {'_retainedSystems': <Object?>[], '_bootMenuHidden': false},
        {
          '_retainedSystems': [linux().toJson()],
          '_bootMenuHidden': false,
        },
        {
          '_retainedSystems': [linux()],
          '_bootMenuHidden': true,
        },
        {
          '_retainedSystems': List.filled(17, linux()),
          '_bootMenuHidden': false,
        },
      ]) {
        final r = await run(extra);
        expect(r.ok, false, reason: '$extra');
        expect(r.ctx, isNull, reason: '$extra');
        expect(r.runner.commandLog, isEmpty, reason: '$extra');
      }
    },
  );
}
