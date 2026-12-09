import 'dart:convert';
import 'package:test/test.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_preflight.dart';
import 'package:ro_installer/services/install_service.dart';

import '../support/prepared_source.dart';
import 'install_preflight_test.dart' as checks;
import 'install_service_finalization_test.dart' as pipeline;

String stats(int bytes) =>
    'Number of files: 100 (reg: 90, dir: 10)\n'
    'Total file size: $bytes bytes\nTotal transferred file size: 0 bytes\n';

/// Every refusal path names itself with a short fixed reason (the session
/// relays it in the failure detail); the pass/fail answer is unchanged.
void main() {
  Future<String?> reason(FakeCommandRunner f) =>
      const InstallPreflight().inspect(checks.ctx(f));

  test('a healthy source has no reason', () async {
    expect(await reason(healthy()), isNull);
  });

  FakeCommandRunner prepared({
    int diskBytes = 80 << 30,
    String? budgetStats,
    int budgetExitCode = 0,
    String? bootStats,
    int bootExitCode = 0,
    int kernels = 1,
  }) {
    final f = FakeCommandRunner();
    configurePreparedSource(
      f,
      diskBytes: diskBytes,
      budgetStats: budgetStats,
      budgetExitCode: budgetExitCode,
      bootStats: bootStats,
      bootExitCode: bootExitCode,
      kernels: kernels,
    );
    return f;
  }

  // Answers only up to the check under test (the first match wins).
  FakeCommandRunner bare({
    String release = '',
    int releaseExit = 0,
    String size = '',
  }) {
    final f = FakeCommandRunner();
    f.addResponse('findmnt', [
      '--json',
      '--list',
      '--output',
      'TARGET,FSTYPE',
    ], stdout: '{"filesystems":[{"target":"/","fstype":"overlay"}]}');
    f.addResponse(
      'cat',
      ['/usr/lib/ro-asd/release.json'],
      stdout: release,
      exitCode: releaseExit,
    );
    f.addResponse('blockdev', ['--getsize64', '/dev/fixture'], stdout: size);
    return f;
  }

  const gptSgdisk = ['-c', 'command -v sgdisk >/dev/null 2>&1'];
  const gptParted = ['-c', 'command -v parted >/dev/null 2>&1'];
  final cases = <String, (FakeCommandRunner Function(), Pattern)>{
    'tools_missing': (
      () => healthy()
        ..addResponse('sh', InstallPreflight.toolCheckArguments, exitCode: 1),
      'tools_missing',
    ),
    'partition_tool_missing': (
      () => healthy()
        ..addResponse('sh', gptSgdisk, exitCode: 1)
        ..addResponse('sh', gptParted, exitCode: 1),
      'partition_tool_missing',
    ),
    'source_file_missing': (
      () =>
          healthy()
            ..addResponse('test', ['-s', '/usr/lib/os-release'], exitCode: 1),
      'source_file_missing',
    ),
    'release_metadata_unreadable': (
      () => bare(releaseExit: 1),
      'release_metadata_unreadable',
    ),
    'release_metadata_mismatch': (
      () => bare(release: '{"schema_version":"x"}'),
      'release_metadata_mismatch',
    ),
    'disk_size_unreadable': (
      () => bare(release: jsonEncode(releaseMetadata), size: 'oops'),
      'disk_size_unreadable',
    ),
    'disk_too_small': (
      () => prepared(diskBytes: 1 << 30),
      RegExp(r'^disk_too_small need=\d+\.\dGiB have=1\.0GiB$'),
    ),
    'kernel_fs_unsupported btrfs': (
      () => healthy()
        ..addResponse('sh', [
          '-c',
          'grep -qw btrfs /proc/filesystems || modprobe -n -q btrfs',
        ], exitCode: 1),
      'kernel_fs_unsupported btrfs',
    ),
    'no_kernels': (() => prepared(kernels: 0), 'no_kernels'),
    'source_measure_failed': (
      () => prepared(budgetExitCode: 23),
      'source_measure_failed',
    ),
    'boot_measure_failed': (
      () => prepared(bootExitCode: 23),
      'boot_measure_failed',
    ),
    'boot_too_small': (
      () => prepared(bootStats: stats(3 << 30)),
      RegExp(r'^boot_too_small need=\d+\.\dGiB have=1\.\dGiB$'),
    ),
    'root_too_small': (
      () => prepared(budgetStats: stats(100 << 30)),
      RegExp(r'^root_too_small need=\d+\.\dGiB have=\d+\.\dGiB$'),
    ),
  };
  for (final entry in cases.entries) {
    test('refusal names ${entry.key}', () async {
      final f = entry.value.$1();
      final result = await reason(f);
      expect(result, matches(entry.value.$2));
      expect(result!.length, lessThan(80));
      // The bool API agrees (a second run on fresh answers).
      final g = entry.value.$1();
      expect(await const InstallPreflight().check(checks.ctx(g)), isFalse);
      checks.noMutations(f);
    });
  }

  test('the refusal reaches the session as a stage 1 reason', () async {
    final graph = pipeline.PipelineGraph();
    graph.reset();
    configurePreparedSource(
      graph,
      disk: '/dev/vda',
      budgetStats: stats(100 << 30),
    );
    graph.addResponse('uname', ['-m'], stdout: 'x86_64');
    final reasons = <Map<String, dynamic>>[];
    final service = InstallService(
      commandRunner: graph,
      sessionFactory: (_) async => graph.session(),
      failureReasonSink: (request) async => reasons.add(request),
    );
    expect(
      await service.runInstall(pipeline.state(), (_, _) {}, (_) {}),
      isFalse,
    );
    expect(service.lastOutcome!.primaryFailure, 'PREFLIGHT_FAILED');
    expect(reasons, hasLength(1));
    expect(reasons.single['op'], 'reason');
    expect(reasons.single['stage'], 1);
    expect(
      (reasons.single['lines'] as List).single,
      matches(RegExp(r'^preflight: root_too_small need=\d+\.\dGiB have=')),
    );
  });
}
