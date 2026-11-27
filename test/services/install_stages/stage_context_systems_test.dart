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
  test('engine accepts typed retained-system state keys', () async {
    final ok = await InstallService(commandRunner: FakeCommandRunner())
        .runInstall(
          {
            'selectedDisk': '/dev/vda',
            'partitionMethod': 'full',
            'fileSystem': 'btrfs',
            '_retainedSystems': <DetectedSystem>[],
            '_bootMenuHidden': true,
          },
          (_, _) {},
          (_) {},
          isMock: true,
        );
    expect(ok, true);
  });
}
