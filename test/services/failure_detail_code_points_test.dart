// Final review I1: the helper cuts failure lines to 200 code points; the
// client counts the same unit, so an astral line never becomes PROTOCOL_ERROR.
import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'helper_client_test.dart' as f;

const _emitDetail = r'''
import importlib.machinery, importlib.util, json, sys
loader = importlib.machinery.SourceFileLoader('helper', 'linux/ro-installer-helper')
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
sys.dont_write_bytecode = True
loader.exec_module(module)
lines = ['rsync: ' + '\U0001F600' * 300, '\U00010348' * 250 + ' end', 'plain']
frame = module.failure_detail(False, {'tool': 'rsync', 'stage': 5, 'lines': lines})
sys.stdout.write(json.dumps(dict(frame, protocolVersion=2), separators=(',', ':')) + '\n')
''';

Map<String, dynamic> _failed() => {
  'protocolVersion': 2,
  'type': 'result',
  'operation': 'install-full-disk',
  'ok': false,
  'error': {'code': 'INSTALL_FAILED', 'message': 'failure'},
};

void main() {
  test('a 200-code-point astral line parses; 201 does not', () {
    Map<String, dynamic> frame(String line) => {
      'protocolVersion': 2,
      'type': 'failure-detail',
      'untouched': false,
      'tool': 'rsync',
      'stage': 5,
      'lines': [line],
    };
    final ok = '\u{1F600}' * 200;
    expect(ok.length, 400);
    expect(FailureDetail.parse(frame(ok)).lines.single, ok);
    expect(
      () => FailureDetail.parse(frame('\u{1F600}' * 201)),
      throwsFormatException,
    );
    expect(() => FailureDetail.parse(frame('x' * 201)), throwsFormatException);
  });

  test(
    'helper-cut astral lines reach the caller with the real error',
    () async {
      final run = await Process.run('/usr/bin/python3', [
        '-I',
        '-c',
        _emitDetail,
      ]);
      expect(run.exitCode, 0, reason: run.stderr as String);
      final line = (run.stdout as String).trim();
      final frame = jsonDecode(line) as Map<String, dynamic>;
      final sent = (frame['lines'] as List).cast<String>();
      expect(sent.first.runes.length, 200);
      expect(sent.first.length, greaterThan(200));
      expect(sent[1].runes.length, 200);
      final got = <FailureDetail>[];
      final process = f.FakeHelperProcess(
        Stream.fromIterable([
          utf8.encode('$line\n'),
          utf8.encode('${jsonEncode(_failed())}\n'),
        ]),
      );
      await expectLater(
        HelperClient(
          protocolVersion: 2,
          start: (_, _) async => process,
        ).installWithReport(
          f.identity,
          (_, _) {},
          systemsFingerprint: 'ab' * 32,
          onFailureDetail: got.add,
        ),
        throwsA(f.helperError('INSTALL_FAILED')),
      );
      expect(got.single.lines, sent);
      expect(got.single.tool, 'rsync');
    },
  );
}
