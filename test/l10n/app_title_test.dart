import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/services/window_title.dart';

// Application naming v1 (Project-Ro-ASD/.github docs/application-naming-v1-tr.md):
// the user-visible name is "Install Ro-ASD" / "Ro-ASD'yi Kur" in launcher,
// search, task bar and window title; the old name stays searchable.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final codes =
      (jsonDecode(File('assets/i18n/locales.json').readAsStringSync())
              as List<dynamic>)
          .map((locale) => (locale as Map<String, dynamic>)['code'] as String)
          .toList();

  String appTitle(String code) =>
      (jsonDecode(File('assets/i18n/$code.json').readAsStringSync())
              as Map<String, dynamic>)['app_title']
          as String;

  Map<String, String> desktopEntries() {
    final entries = <String, String>{};
    for (final line in File('linux/ro-installer.desktop').readAsLinesSync()) {
      final index = line.indexOf('=');
      if (line.startsWith('#') || index < 0) continue;
      entries[line.substring(0, index)] = line.substring(index + 1);
    }
    return entries;
  }

  test('app_title follows the naming table in Turkish and English', () {
    expect(appTitle('tr'), "Ro-ASD'yi Kur");
    expect(appTitle('en'), 'Install Ro-ASD');
  });

  test('every locale has a translated app_title that keeps the brand', () {
    for (final code in codes) {
      expect(appTitle(code), contains('Ro-ASD'), reason: code);
      if (code != 'en') {
        expect(appTitle(code), isNot(appTitle('en')), reason: code);
      }
    }
  });

  test('desktop entry names match app_title for every locale', () {
    final entries = desktopEntries();
    expect(entries['Name'], appTitle('en'));
    for (final code in codes.where((code) => code != 'en')) {
      expect(entries['Name[$code]'], appTitle(code), reason: code);
    }
    expect(
      entries.keys.where((key) => key.startsWith('Name[')).length,
      codes.length - 1,
    );
  });

  test('old names stay searchable and the identity is unchanged', () {
    final entries = desktopEntries();
    for (final key in ['Keywords', 'Keywords[tr]']) {
      final words = entries[key]!.split(';');
      expect(
        words,
        containsAll(['ro-Installer', 'Yükleyici', 'Installer']),
        reason: key,
      );
    }
    expect(entries['Exec'], '/usr/libexec/ro-installer-launcher.sh');
    expect(entries['Icon'], 'ro-installer');
    expect(entries['StartupWMClass'], 'ro_installer');
  });

  test('GTK runner uses the same channel and the English fallback title', () {
    final runner = File('linux/runner/my_application.cc').readAsStringSync();
    expect(runner, contains('"${WindowTitle.channelName}"'));
    expect(runner, contains('"${appTitle('en')}"'));
    expect(runner, isNot(contains('"Ro-Installer"')));
  });

  group('WindowTitle', () {
    const channel = MethodChannel('test/window_title');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('sends setTitle once per distinct title', () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      final windowTitle = WindowTitle(channel: channel);

      await windowTitle.update("Ro-ASD'yi Kur");
      await windowTitle.update("Ro-ASD'yi Kur");
      await windowTitle.update('Install Ro-ASD');
      await windowTitle.update('');

      expect(calls.map((call) => call.method), ['setTitle', 'setTitle']);
      expect(calls.map((call) => call.arguments), [
        "Ro-ASD'yi Kur",
        'Install Ro-ASD',
      ]);
    });

    test('ignores a missing runner channel', () async {
      final windowTitle = WindowTitle(channel: channel);
      await expectLater(windowTitle.update('Install Ro-ASD'), completes);
    });
  });
}
