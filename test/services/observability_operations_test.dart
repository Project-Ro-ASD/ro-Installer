import 'dart:io';

import 'package:ro_installer/services/observability_schema.g.dart';
import 'package:ro_installer/services/session_report.dart';
import 'package:test/test.dart';

/// VM campaign 1: `preflight.filesystem` and `preflight.mount-size` were not in
/// the schema; the first one turned the observation off for good and every
/// later stage record was lost. Every operation id written in lib/ must be in
/// the catalogue (and so in the packaged JSON the session validates against).
void main() {
  final families = [
    'preflight',
    'bootloader',
    'cleanup',
    'partition',
    'copy',
    'stage',
    'session',
    'namespace',
    'engine',
    'diagnostics',
  ].join('|');
  final literal = RegExp("['\"]((?:$families)\\.[A-Za-z0-9_.-]+)['\"]");
  final operations = (observabilitySchema['operations'] as List).toSet();
  final eventTypes =
      ((observabilitySchema['objects'] as Map)['payload'] as Map)['eventType']
          as List;
  final events = (eventTypes[1] as List).toSet();

  test('every operation id used under lib/ is in the schema', () {
    final missing = <String>{};
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File ||
          !file.path.endsWith('.dart') ||
          file.path.endsWith('.g.dart')) {
        continue;
      }
      for (final m in literal.allMatches(file.readAsStringSync())) {
        final id = m.group(1)!;
        if (events.contains(id)) continue; // event types, not operations
        if (!operations.contains(id)) missing.add('${file.path}: $id');
      }
    }
    expect(missing, isEmpty);
  });

  test('a payload with each manual v2 preflight operation is valid', () {
    for (final id in ['preflight.filesystem', 'preflight.mount-size']) {
      expect(
        validSchema(
          {
            'eventType': 'span.start',
            'stageId': null,
            'operationId': id,
            'status': 'running',
            'durationMs': 0,
            'exitCode': null,
            'errorCode': null,
          },
          ['object', 'payload'],
        ),
        true,
        reason: id,
      );
    }
  });
}
