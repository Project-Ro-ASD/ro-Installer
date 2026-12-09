import 'package:test/test.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/privileged_backend.dart';
import '../support/prepared_source.dart';
import 'protected_esp_session_test.dart' as e;
import 'privileged_backend_test.dart' as b;

/// The v1 manual plan is gone (manual partitioning is v2 only): everything
/// that still carries one is refused before any command runs.
void main() {
  Future<bool> runManual(
    e.EspGraph graph,
    Map<String, dynamic> state,
  ) async {
    configurePreparedSource(graph, disk: '/dev/vda');
    final service = InstallService(
      commandRunner: graph,
      sessionFactory: (_) async => graph.session(),
    );
    return service.runInstall(state, (_, _) {}, (_) {}, isMock: true);
  }

  for (var index = 0; index < 6; index++) {
    test('manual case $index with a v1 plan is refused before any command', () async {
      final graph = e.EspGraph();
      final ok = await runManual(graph, {
        'selectedDisk': '/dev/vda',
        'partitionMethod': 'manual',
        'fileSystem': 'btrfs',
        '_approvedManualPlan': e.approval(index).json,
      });
      expect(ok, false);
      expect(graph.commandLog, isEmpty);
    });
  }

  test('manual without any approval is refused before any command', () async {
    final graph = e.EspGraph();
    final ok = await runManual(graph, {
      'selectedDisk': '/dev/vda',
      'partitionMethod': 'manual',
      'fileSystem': 'btrfs',
      'manualPartitions': [
        {'name': '/dev/vda7', 'delete': true},
      ],
    });
    expect(ok, false);
    expect(graph.commandLog, isEmpty);
  });

  test('the backend refuses a v1 manual install request', () async {
    final plan = e.approval(3), events = <Map<String, dynamic>>[];
    final request = {
      'protocolVersion': 1,
      'operation': 'install-manual',
      'disk': '/dev/vda',
      'expectedDevice': plan.plan.snapshot.device.expected,
      'retainedSystems': <Object?>[],
      'bootMenu': 'hidden',
      'sourceSnapshot': plan.plan.snapshot.json,
      'confirmedPlan': plan.approval,
    };
    final engine = b.BridgeEngine();
    expect(
      await runPrivilegedBackend(
        b.input([
          request,
          {
            'protocolVersion': 1,
            'type': 'continue',
            'device': plan.plan.snapshot.device.json,
            'confirmedPlan': plan.approval,
          },
        ]),
        events.add,
        service: engine,
        rootCheck: () async => true,
      ),
      9,
    );
    expect(engine.state, isNull, reason: 'the install never started');
    expect(events.where((e) => e['type'] == 'ready'), isEmpty);
  });
}
