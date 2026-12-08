import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'real_fonts.dart';

void main() {
  group('real fonts are required in CI', () {
    test('CI or RO_REQUIRE_REAL_FONTS makes a missing font run (and fail)', () {
      expect(realFontsRequiredBy(const {}), isFalse);
      expect(realFontsRequiredBy(const {'CI': 'true'}), isTrue);
      expect(realFontsRequiredBy(const {'CI': 'false'}), isFalse);
      expect(realFontsRequiredBy(const {'RO_REQUIRE_REAL_FONTS': '1'}), isTrue);
      expect(
        realFontsRequiredBy(const {'RO_REQUIRE_REAL_FONTS': '0'}),
        isFalse,
      );
    });

    test('a missing font fails loudly instead of skipping', () async {
      await expectLater(
        loadRealFonts(directory: '/nonexistent/rsms-inter-fonts'),
        throwsA(
          isA<TestFailure>().having(
            (e) => e.message,
            'message',
            contains('nonexistent'),
          ),
        ),
      );
    });
  });

  test('Inter ships with the app: pubspec declares it, the licence is there', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final asset in [
      'Inter-Regular',
      'Inter-Medium',
      'Inter-SemiBold',
      'Inter-Bold',
      'Inter-ExtraBold',
      'InterDisplay-ExtraBold',
    ]) {
      expect(pubspec, contains('assets/fonts/$asset.ttf'));
      expect(File('assets/fonts/$asset.ttf').existsSync(), isTrue);
    }
    expect(pubspec, contains('family: Inter\n'));
    expect(pubspec, contains('family: Inter Display'));
    expect(
      File('assets/fonts/LICENSE.txt').readAsStringSync(),
      contains('SIL Open Font License'),
    );
    expect(realFontsInstalled, isTrue);
  });
}
