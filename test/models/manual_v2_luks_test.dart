import 'package:ro_installer/models/manual_v2_luks.dart';
import 'package:test/test.dart';

/// Phase 2a / F review 1: the console keyboard an encrypted install gets.
void main() {
  String? keymap(String? conf) =>
      ManualV2Luks.liveKeyboard(conf)?.consoleKeymap;
  String conf(String layout, [String? variant]) =>
      'Section "InputClass"\n'
      '        Identifier "system-keyboard"\n'
      '        MatchIsKeyboard "on"\n'
      '        Option "XkbLayout" "$layout"\n'
      '${variant == null ? '' : '        Option "XkbVariant" "$variant"\n'}'
      'EndSection\n';

  test('the live layout maps to the target console keymap', () {
    expect(keymap(null), 'us'); // no localed file: Fedora's default
    expect(keymap(conf('us')), 'us');
    expect(keymap(conf('tr')), 'trq');
    expect(keymap(conf('tr', 'f')), 'trf');
    expect(keymap(conf('gb')), 'uk');
    expect(keymap(conf('de')), 'de');
    expect(keymap(conf('latam')), 'la-latin1');
    expect(keymap(conf('br')), 'br-abnt2');
    expect(keymap(conf('ir')), 'fa');
    expect(keymap(conf('jp')), 'jp106');
    expect(keymap(conf('')), 'us');
  });

  test('ambiguous or unknown layouts are not mapped (encryption refused)', () {
    for (final c in [
      conf('us,tr'),
      conf('cn'),
      conf('de', 'nodeadkeys'),
      conf('tr', 'alt'),
      conf('xx'),
      '${conf('us')}        Option "XkbLayout" "tr"\n',
    ]) {
      expect(keymap(c), isNull, reason: c);
    }
  });

  test('vconsole.conf names the keymap and the X layout', () {
    expect(
      ManualV2Luks.vconsole(ManualV2Luks.consoleKeyboard('tr', 'f')!),
      'KEYMAP=trf\nXKBLAYOUT=tr\nXKBVARIANT=f\n',
    );
    expect(
      ManualV2Luks.vconsole(ManualV2Luks.consoleKeyboard('us', '')!),
      'KEYMAP=us\nXKBLAYOUT=us\n',
    );
  });
}
