import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/installer_translation_catalog.dart';
import 'package:ro_installer/state/installer_state.dart';

void main() {
  test('the installer language is the given one, else English', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final catalog = await InstallerTranslationCatalog.loadBundled();
    expect(InstallerState(translations: catalog).selectedLanguage, 'en');
    expect(
      InstallerState(
        translations: catalog,
        initialLanguage: 'tr',
      ).selectedLanguage,
      'tr',
    );
  });
}
