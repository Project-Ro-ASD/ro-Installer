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
            contains('rsms-inter-fonts'),
          ),
        ),
      );
    });
  });
}
