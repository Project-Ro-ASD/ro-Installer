import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/disk_service.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/ring/ring.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';
import 'package:ro_installer/ui/tokens.dart';

const gib = 1024 * 1024 * 1024;

class FakeClient extends HelperClient {
  FakeClient() : super(protocolVersion: 2);
  Completer<GptDiskSnapshot>? freeAnswer;
  HelperException? freeError;

  @override
  Future<DetectedSystems> probeSystems() => Future.value(
    DetectedSystems.fromJson({
      'systems': [],
      'unreadable': [],
      'systemsFingerprint': 'ab' * 32,
    }),
  );

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) {
    if (freeError != null) return Future.error(freeError!);
    return freeAnswer?.future ??
        Future.value(
          GptDiskSnapshot.fromJson(
            jsonDecode(
                  File(
                    'test/fixtures/gpt_probe_snapshot_v1.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>,
          ),
        );
  }
}

FakeCommandRunner twoDisks() {
  final runner = FakeCommandRunner();
  runner.addResponseForCommand(
    'lsblk',
    stdout: jsonEncode({
      'blockdevices': [
        for (final name in ['vda', 'vdb'])
          {
            'name': name,
            'type': 'disk',
            'model': 'Fixture $name',
            'size': 256 * gib,
            'rm': false,
            'mountpoints': [null],
          },
      ],
    }),
  );
  return runner;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late InstallerTranslationCatalog catalog;
  setUpAll(() async {
    catalog = await InstallerTranslationCatalog.loadBundled();
  });
  tearDown(CommandRunner.resetInstance);

  Future<InstallerState> host(WidgetTester tester, FakeClient client) async {
    final runner = twoDisks();
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog)..nextStep();
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: DiskStep(
              diskService: DiskService(commandRunner: runner),
              helperClient: client,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return state;
  }

  List<RingSegment> segments(WidgetTester tester) =>
      tester.widget<RoRing>(find.byType(RoRing)).segments;

  group('M2: no layout yet is not an empty disk', () {
    testWidgets('loading draws the bare track', (tester) async {
      final client = FakeClient()..freeAnswer = Completer();
      await host(tester, client);
      expect(segments(tester).single.color, RoColors.surface);
      client.freeAnswer!.complete(
        GptDiskSnapshot.fromJson(
          jsonDecode(
                File(
                  'test/fixtures/gpt_probe_snapshot_v1.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>,
        ),
      );
      await tester.pumpAndSettle();
      expect(segments(tester).length, greaterThan(1));
    });

    testWidgets('unavailable draws the bare track', (tester) async {
      final client = FakeClient()..freeError = const HelperException('NOT_GPT');
      await host(tester, client);
      expect(segments(tester).single.color, RoColors.surface);
    });
  });

  testWidgets('M3: the leaving question takes no taps', (tester) async {
    final state = await host(tester, FakeClient());
    expect(state.selectedDisk, '/dev/vda');
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    // The disk question is still fading out, and ignores the pointer.
    expect(find.byKey(const ValueKey('disk-/dev/vdb')), findsOneWidget);
    bool ignored(Finder f) => find
        .ancestor(of: f, matching: find.byType(IgnorePointer))
        .evaluate()
        .any((e) => (e.widget as IgnorePointer).ignoring);
    expect(ignored(find.byKey(const ValueKey('disk-question'))), isTrue);
    expect(ignored(find.byKey(const ValueKey('disk-method'))), isFalse);
    await tester.tap(
      find.byKey(const ValueKey('disk-/dev/vdb')),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(state.selectedDisk, '/dev/vda');
  });

  test('M6: an empty model falls back to the device name', () {
    expect(diskTitle({'name': '/dev/vda', 'model': ''}), '/dev/vda');
    expect(diskTitle({'name': '/dev/vda', 'model': '  '}), '/dev/vda');
    expect(diskTitle({'name': '/dev/vda'}), '/dev/vda');
    expect(diskTitle({'name': '/dev/vda', 'model': 'Fixture'}), 'Fixture');
  });
}
