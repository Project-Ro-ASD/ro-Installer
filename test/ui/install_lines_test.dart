import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/ui/install/install_lines.dart';

const _gib = 1024 * 1024 * 1024;

String _t(String key, [Map<String, String> p = const {}]) {
  var text = key;
  for (final e in p.entries) {
    text = '$text|${e.key}=${e.value}';
  }
  return text;
}

CopyProgress _copy(int bytes) =>
    CopyProgress(phase: 'main', bytesProcessed: bytes);

void main() {
  test('keeps the last three lines, oldest first', () {
    final lines = installLines([
      const StageStarted(1),
      const StageDone(1),
      const StageStarted(3),
      const StageDone(3),
      const StageStarted(4),
    ], _t);
    expect(lines, [
      'install_line_started|stage=install_u_partitions',
      'install_line_done|stage=install_u_partitions',
      'install_line_started|stage=install_u_copy',
    ]);
  });

  test('engine stages of one user stage read as one', () {
    final lines = installLines([
      const StageStarted(1),
      const StageDone(1),
      const StageStarted(2),
      const StageDone(2),
      const StageStarted(3),
    ], _t);
    expect(lines, [
      'install_line_started|stage=install_u_prepare',
      'install_line_done|stage=install_u_prepare',
      'install_line_started|stage=install_u_partitions',
    ]);
  });

  test('max is respected and fewer events give fewer lines', () {
    expect(installLines([const StageStarted(1)], _t), hasLength(1));
    expect(
      installLines(
        [const StageStarted(1), const StageDone(1), const StageStarted(3)],
        _t,
        max: 2,
      ),
      hasLength(2),
    );
    expect(installLines(const [], _t), isEmpty);
  });

  test('copy line formats the size with formatGb, the latest of a run', () {
    final lines = installLines([
      const StageStarted(5),
      Copy(_copy(1 * _gib)),
      Copy(_copy(5 * _gib)),
    ], _t);
    expect(lines, [
      'install_line_started|stage=install_u_copy',
      'install_line_copy|bytes=5.0 GB',
    ]);
  });

  test('a shrink names its disk stage as shrinking', () {
    final lines = installLines([const StageStarted(2)], _t, shrink: true);
    expect(lines, ['install_line_started|stage=install_u_shrink']);
  });

  test('engine stages map to the seven user stages', () {
    expect(
      [for (var i = 0; i < 10; i++) userStageOf(i)],
      [
        0, 1, 1, 2, 3, 3, 4, 5, 6, 6, //
      ],
    );
    expect(installUserStages, 7);
  });
}
