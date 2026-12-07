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
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/state/installer_state.dart';
import 'package:ro_installer/theme/app_theme.dart';
import 'package:ro_installer/ui/controls/morph_button.dart';
import 'real_fonts.dart';
import 'package:ro_installer/ui/steps/disk_step.dart';

const gib = 1024 * 1024 * 1024;

Map<String, dynamic> snapshotJson() =>
    jsonDecode(
          File('test/fixtures/gpt_probe_snapshot_v1.json').readAsStringSync(),
        )
        as Map<String, dynamic>;

DetectedSystems emptySystems() => DetectedSystems.fromJson({
  'systems': [],
  'unreadable': [],
  'systemsFingerprint': 'ab' * 32,
});

DetectedSystems windowsSystems() => DetectedSystems.fromJson({
  'systems': [
    {
      'kind': 'windows',
      'label': 'Windows Boot Manager',
      'disk': '/dev/vda',
      'partitionNumber': 1,
      'partitionGuid': '12345678-1234-1234-1234-123456789abc',
      'espUuid': 'ABCD-1234',
      'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
    },
  ],
  'unreadable': [],
  'systemsFingerprint': 'cd' * 32,
});

class FakeClient extends HelperClient {
  FakeClient() : super(protocolVersion: 2);
  DetectedSystems systemsValue = emptySystems();
  int systemsCalls = 0;
  int freeCalls = 0;
  final freeByDisk = <String, GptDiskSnapshot>{};
  final freePaths = <String>[];
  HelperException? freeError;
  final GptDiskSnapshot freeValue = GptDiskSnapshot.fromJson(snapshotJson());
  final identity = DeviceIdentity(
    path: '/dev/vda',
    majorMinor: '252:0',
    size: 256 * gib,
    diskSequence: 11,
  );

  @override
  Future<DetectedSystems> probeSystems() {
    systemsCalls++;
    return Future.value(systemsValue);
  }

  @override
  Future<DeviceIdentity> probe(String disk) => Future.value(identity);

  @override
  Future<GptDiskSnapshot> probeFreeSpace(String disk) {
    freeCalls++;
    freePaths.add(disk);
    if (freeByDisk[disk] != null) return Future.value(freeByDisk[disk]);
    if (freeError != null) return Future.error(freeError!);
    return Future.value(freeValue);
  }
}

class HeldDiskService extends DiskService {
  HeldDiskService({super.commandRunner});
  Completer<DiskDiscoveryResult>? hold;
  @override
  Future<DiskDiscoveryResult> discoverDisks() =>
      hold?.future ?? super.discoverDisks();
}

FakeCommandRunner twoDisks({bool secondLive = true, bool third = false}) {
  final runner = FakeCommandRunner();
  runner.addResponseForCommand(
    'lsblk',
    stdout: jsonEncode({
      'blockdevices': [
        {
          'name': 'vda',
          'type': 'disk',
          'model': 'Fixture SSD',
          'size': 256 * gib,
          'rm': false,
          'mountpoints': [null],
        },
        {
          'name': secondLive ? 'sdb' : 'vdb',
          'type': 'disk',
          'model': 'Stick',
          'size': secondLive ? 16 * gib : 256 * gib,
          'rm': secondLive,
          'mountpoints': [null],
        },
        if (third)
          {
            'name': 'vdc',
            'type': 'disk',
            'model': 'Second Fixture SSD',
            'size': 512 * gib,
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

  Future<({InstallerState state, FakeClient client, HeldDiskService service})>
  host(
    WidgetTester tester, {
    Size size = const Size(1600, 1000),
    String? locale,
    bool rtl = false,
    FakeClient? client,
    bool secondLive = true,
    bool third = false,
    double chrome = 0,
  }) async {
    final runner = twoDisks(secondLive: secondLive, third: third);
    CommandRunner.setInstance(runner);
    final state = InstallerState(translations: catalog);
    if (locale != null) state.updateLanguage(locale);
    state.nextStep();
    final fake = client ?? FakeClient();
    final service = HeldDiskService(commandRunner: runner);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Directionality(
            textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
            child: Scaffold(
              // `chrome` stands in for the shell's header and progress bar.
              body: Column(
                children: [
                  SizedBox(height: chrome),
                  Expanded(
                    child: DiskStep(diskService: service, helperClient: fake),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (state: state, client: fake, service: service);
  }

  testWidgets('lists disks and refuses the live one', (tester) async {
    final h = await host(tester);
    expect(h.state.selectedDisk, '/dev/vda');
    expect(find.byKey(const ValueKey('disk-/dev/vda')), findsOneWidget);
    expect(find.text(h.state.t('disk_row_live')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('disk-/dev/sdb')));
    await tester.pumpAndSettle();
    expect(h.state.selectedDisk, '/dev/vda');
  });

  testWidgets('ring shows the selected disk layout with a legend', (
    tester,
  ) async {
    final h = await host(tester);
    expect(find.text('256 GB'), findsOneWidget);
    expect(find.text(h.state.t('layout_free')), findsOneWidget);
    expect(find.text('166 GB'), findsOneWidget);
    expect(h.client.freeCalls, 1);
  });

  testWidgets('layout failure is said, not guessed', (tester) async {
    final client = FakeClient()
      ..freeError = const HelperException('probeFailed', 'x');
    final h = await host(tester, client: client);
    expect(find.text(h.state.t('layout_unavailable')), findsOneWidget);
    expect(find.text(h.state.t('layout_free')), findsNothing);
  });

  testWidgets('detected systems appear on the disk row', (tester) async {
    final client = FakeClient()..systemsValue = windowsSystems();
    final h = await host(tester, client: client);
    final expected = h.state.t('disk_row_systems', {
      'systems': 'Windows Boot Manager',
    });
    expect(find.textContaining(expected), findsOneWidget);
  });

  testWidgets('rescan disables Devam until a disk is chosen again', (
    tester,
  ) async {
    final h = await host(tester);
    RoMorphButton primary() => tester.widget<RoMorphButton>(
      find.byKey(const ValueKey('rehber-primary')),
    );
    expect(primary().onPressed, isNotNull);
    final hold = Completer<DiskDiscoveryResult>();
    h.service.hold = hold;
    await tester.tap(find.text(h.state.t('disk_q_refresh')));
    await tester.pump();
    expect(primary().onPressed, isNull);
    h.service.hold = null;
    hold.complete(await DiskService(commandRunner: twoDisks()).discoverDisks());
    await tester.pumpAndSettle();
    expect(primary().onPressed, isNotNull);
    expect(h.state.selectedDisk, '/dev/vda');
  });

  testWidgets('Devam opens the method page and back returns without rescan', (
    tester,
  ) async {
    final h = await host(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('method-full')), findsOneWidget);
    expect(find.byKey(const ValueKey('disk-/dev/vda')), findsNothing);
    expect(h.state.currentStep, 1);
    await tester.tap(find.byKey(const ValueKey('rehber-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('disk-/dev/vda')), findsOneWidget);
    expect(h.client.systemsCalls, 1);
    expect(h.state.confirmedDevice, isNull);
  });

  testWidgets('full-disk confirmation still goes through the old dialog', (
    tester,
  ) async {
    final h = await host(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('method-full')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rehber-primary')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('summary-erase-check')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('summary-action')));
    await tester.pumpAndSettle();
    expect(h.state.confirmedDevice!.json, h.client.identity.json);
    expect(h.state.currentStep, 2);
  });

  testWidgets('answered language row returns to the language step', (
    tester,
  ) async {
    final h = await host(tester);
    await tester.tap(find.byKey(const ValueKey('rehber-answer-0')));
    await tester.pumpAndSettle();
    expect(h.state.currentStep, 0);
  });

  testWidgets('Arabic at 1280x720 does not overflow', (tester) async {
    final h = await host(
      tester,
      size: const Size(1280, 720),
      locale: 'ar',
      rtl: true,
    );
    expect(tester.takeException(), isNull);
    final rect = tester.getRect(find.byKey(const ValueKey('rehber-primary')));
    expect(rect.bottom, lessThanOrEqualTo(720));
    expect(rect.right, lessThanOrEqualTo(1280));
    expect(h.state.selectedDisk, '/dev/vda');
  });

  testWidgets('picking another disk loads and shows its own layout', (
    tester,
  ) async {
    final empty = snapshotJson()
      ..['partitions'] = <dynamic>[]
      ..['device'] = {
        ...(snapshotJson()['device'] as Map<String, dynamic>),
        'path': '/dev/vdb',
      };
    final client = FakeClient();
    client.freeByDisk['/dev/vdb'] = GptDiskSnapshot.fromJson(empty);
    final h = await host(tester, client: client, secondLive: false);
    expect(client.freePaths, ['/dev/vda']);
    expect(find.text('166 GB'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('disk-/dev/vdb')));
    await tester.pumpAndSettle();
    expect(h.state.selectedDisk, '/dev/vdb');
    expect(client.freePaths, ['/dev/vda', '/dev/vdb']);
    expect(find.text('166 GB'), findsNothing);
    expect(find.text(h.state.t('layout_free')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('disk-/dev/vda')));
    await tester.pumpAndSettle();
    expect(client.freePaths, ['/dev/vda', '/dev/vdb']);
    expect(find.text('166 GB'), findsOneWidget);
  });

  testWidgets('three disks with the answer row and warning fit at 1280x720', (
    tester,
  ) async {
    await loadRealFonts();
    final client = FakeClient()..systemsValue = windowsSystems();
    final h = await host(
      tester,
      size: const Size(1280, 720),
      client: client,
      third: true,
      chrome: 120,
    );
    expect(tester.takeException(), isNull);
    expect(h.state.selectedDisk, '/dev/vda');
    expect(find.byKey(const ValueKey('disk-/dev/vdc')), findsOneWidget);
    expect(find.byKey(const ValueKey('rehber-answer-0')), findsOneWidget);
    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: find.byKey(const ValueKey('rehber-left')),
        matching: find.byType(Scrollable),
      ),
    );
    expect(scrollable.position.maxScrollExtent, 0);
    final view = Offset.zero & const Size(1280, 720);
    final primary = tester.getRect(
      find.byKey(const ValueKey('rehber-primary')),
    );
    expect(view.expandToInclude(primary), view);
    final warning = tester.getRect(
      find.text(h.state.t('welcome_warning_body')),
    );
    expect(warning.bottom, lessThanOrEqualTo(720 - 72));
  }, skip: !realFontsInstalled);
}
