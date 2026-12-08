import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'helper_client_test.dart' as f;

Map<String, dynamic> response(String op, Map<String, dynamic> value) => {
  ...f.result(op, value),
  'protocolVersion': 2,
};

/// The v2 fixture disk as the v2 probe reports it, with `extra` more entries
/// carrying long non-ASCII names (a frame far above the v1 8192-byte line).
Map<String, dynamic> v2Snapshot({int extra = 0}) {
  final s =
      (jsonDecode(
                File(
                  'test/fixtures/manual_installation_plan_v2.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>)['snapshot']
          as Map<String, dynamic>;
  s['schemaVersion'] = 2;
  s['partitionTable'] = 'gpt';
  final rows = s['partitions'] as List;
  for (final p in rows) {
    p['name'] = 'Basic data partition';
  }
  for (var n = 0; n < extra; n++) {
    rows.add({
      'number': 9 + n,
      'startSector': 340000000 + n * 4096,
      'endSector': 340000000 + n * 4096 + 2047,
      'typeGuid': '0fc63daf-8483-4772-8e79-3d69d8477de4',
      'partitionGuid':
          '00000000-0000-0000-0000-${(n + 4096).toRadixString(16).padLeft(12, '0')}',
      'attributesHex': '0000000000000000',
      'name': 'ğ' * 36,
    });
  }
  return s;
}

HelperClient client(f.FakeHelperProcess process, {int version = 2}) =>
    HelperClient(protocolVersion: version, start: (_, _) async => process);

void main() {
  test(
    'probe-manual-v2 sends a fixed request and reads a large v2 frame',
    () async {
      final data = v2Snapshot(extra: 60);
      final frame = jsonEncode(response('probe-manual-v2', {'snapshot': data}));
      expect(utf8.encode(frame).length, greaterThan(helperLineLimit));
      expect(utf8.encode(frame).length, lessThan(helperV2ManualLineLimit));
      final process = f.FakeHelperProcess(
        f.messages([
          response('probe-manual-v2', {'snapshot': data}),
        ]),
      );
      final snapshot = await client(process).probeManualV2('/dev/vda');
      expect(snapshot, isA<GptDiskSnapshot>());
      expect(snapshot.json, data);
      expect(snapshot.partitions, hasLength(64));
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'probe-manual-v2',
        'disk': '/dev/vda',
      });
    },
  );

  test('a disk without a usable GPT comes back in the other form', () async {
    final data = {
      'schemaVersion': 2,
      'partitionTable': 'other',
      'device': v2Snapshot()['device'],
      'logicalSectorBytes': 512,
      'tableFingerprint': 'c' * 64,
      'partitions': <Object>[],
      'reason': 'mbr',
      'kernelPartitions': [
        [1, 1048576, 104857600],
      ],
      'signature': null,
    };
    final snapshot = await client(
      f.FakeHelperProcess(
        f.messages([
          response('probe-manual-v2', {'snapshot': data}),
        ]),
      ),
    ).probeManualV2('/dev/vda');
    expect(snapshot, isA<OtherDiskSnapshot>());
    expect(snapshot.json, data);
  });

  test('other operations keep the 8192-byte line limit', () async {
    await expectLater(
      client(
        f.FakeHelperProcess(
          f.messages([
            response('probe-free-space', {'snapshot': v2Snapshot(extra: 60)}),
          ]),
        ),
      ).probeFreeSpace('/dev/vda'),
      throwsA(f.helperError('OUTPUT_LIMIT')),
    );
  });

  test('v1 snapshots, wrong disks and protocol 1 are refused', () async {
    final v1 =
        (jsonDecode(
                  File(
                    'test/fixtures/manual_installation_plan_v2.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>)['snapshot']
            as Map<String, dynamic>;
    for (final (disk, data) in [
      ('/dev/vda', v1),
      ('/dev/vdb', v2Snapshot()),
      ('/dev/vda', v2Snapshot(extra: 61)),
    ]) {
      await expectLater(
        client(
          f.FakeHelperProcess(
            f.messages([
              response('probe-manual-v2', {'snapshot': data}),
            ]),
          ),
        ).probeManualV2(disk),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
    }
    await expectLater(
      HelperClient(
        protocolVersion: 1,
        start: (_, _) async => throw StateError('must not start'),
      ).probeManualV2('/dev/vda'),
      throwsA(f.helperError('INVALID_REQUEST')),
    );
  });
}
