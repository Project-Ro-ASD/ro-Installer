import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/l10n/system_locale.dart';

void main() {
  const codes = [
    'tr', 'en', 'es', 'de', 'fr', 'pt_BR', 'it', 'ru', 'ar', 'fa', 'zh_CN',
    'ja', //
  ];
  String detect(Map<String, String> env, {String? conf}) =>
      detectInstallerLanguage(env, codes, localeConf: conf);

  test('maps the usual locale strings to the installer languages', () {
    expect(detect({'LANG': 'tr_TR.UTF-8'}), 'tr');
    expect(detect({'LANG': 'pt_BR.UTF-8'}), 'pt_BR');
    expect(detect({'LANG': 'zh_CN.UTF-8'}), 'zh_CN');
    expect(detect({'LANG': 'de_AT.UTF-8'}), 'de');
    expect(detect({'LANG': 'ar_EG@something'}), 'ar');
    expect(detect({'LANG': 'ja'}), 'ja');
  });

  test('a language with only one variant takes any region of it', () {
    expect(detect({'LANG': 'pt_PT.UTF-8'}), 'pt_BR');
    expect(detect({'LANG': 'zh_TW.UTF-8'}), 'zh_CN');
  });

  test('C, POSIX, unknown and empty fall back to English', () {
    expect(detect({'LANG': 'C'}), 'en');
    expect(detect({'LANG': 'C.UTF-8'}), 'en');
    expect(detect({'LANG': 'POSIX'}), 'en');
    expect(detect({'LANG': 'xx_YY.UTF-8'}), 'en');
    expect(detect({}), 'en');
    expect(detect({'LANG': ''}), 'en');
  });

  test('LC_ALL beats LC_MESSAGES beats LANG; empty values are skipped', () {
    expect(
      detect({'LC_ALL': 'de_DE', 'LC_MESSAGES': 'fr_FR', 'LANG': 'tr_TR'}),
      'de',
    );
    expect(detect({'LC_ALL': '', 'LC_MESSAGES': 'fr_FR', 'LANG': 'tr'}), 'fr');
    expect(detect({'LC_MESSAGES': '', 'LANG': 'it_IT'}), 'it');
    // LC_ALL=C is a real choice: it overrides LANG.
    expect(detect({'LC_ALL': 'C', 'LANG': 'tr_TR'}), 'en');
  });

  test('/etc/locale.conf is used when the environment says nothing', () {
    expect(detect({}, conf: 'LANG=es_ES.UTF-8\n'), 'es');
    expect(
      detect({}, conf: '# c\nLANG="ru_RU.UTF-8"\nLC_MESSAGES=fa_IR\n'),
      'fa',
    );
    expect(detect({'LANG': 'tr_TR'}, conf: 'LANG=es_ES'), 'tr');
    expect(detect({}, conf: 'KEYMAP=us\n'), 'en');
  });
}
