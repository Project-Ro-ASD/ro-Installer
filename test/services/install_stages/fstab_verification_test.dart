import 'package:ro_installer/services/install_stages/fstab_verification.dart';
import 'package:test/test.dart';

List<String> digest(String output, {int maxLines = 6}) {
  final d = FindmntVerifyDigest(maxLines: maxLines);
  for (final line in output.split('\n')) {
    d.add(line);
  }
  return d.lines();
}

void main() {
  test('only [E] lines, each under its mount point', () {
    // util-linux 2.42 output for VM fm9b's fstab, verified from the live root.
    expect(
      digest(
        '/data\n'
        '   [E] unreachable on boot required target: No such file or directory\n'
        '   [ ] userspace options: nofail\n'
        '   [E] unreachable on boot required source: '
        'PARTUUID=2a0f0fb9-a7d6-4a06-bbc8-9ab0e527499d\n'
        '/\n'
        '   [ ] target exists\n'
        '   [W] recommended root FS passno is 1 (current is 0)\n'
        '\n'
        '0 parse errors, 2 errors, 1 warning\n',
      ),
      [
        'findmnt: /data: [E] unreachable on boot required target: '
            'No such file or directory',
        'findmnt: /data: [E] unreachable on boot required source: '
            'PARTUUID=2a0f0fb9-a7d6-4a06-bbc8-9ab0e527499d',
      ],
    );
  });

  test('redaction: labels, paths and odd headings never pass', () {
    final lines = digest(
      '/home/geheim name\n'
      '   [E] unreachable on boot required source: LABEL=geheim\n'
      '/srv\n'
      '   [E] unreachable on boot required source: /home/user/geheim.img\n'
      '   [E] parse error: "geheim\$("\n'
      '   [E] \$(geheim)\n'
      '   [E] source: /dev/mapper/luks-0123456789abcdef0123456789abcdef0123\n',
    );
    expect(lines, [
      'findmnt: /…: [E] unreachable on boot required source: LABEL=…',
      'findmnt: /srv: [E] unreachable on boot required source: …',
      'findmnt: /srv: [E] parse error: …',
      'findmnt: /srv: [E] …',
      'findmnt: /srv: [E] source: '
          '/dev/mapper/luks-0123456789abcdef0123456789abcdef0123',
    ]);
    expect(lines.join('\n'), isNot(contains('geheim')));
  });

  test('repeats are counted, the rest is one count line', () {
    final out = StringBuffer();
    for (var i = 0; i < 4; i++) {
      out.writeln('/a$i\n   [E] target specified more than once');
    }
    out.writeln('/a0\n   [E] target specified more than once');
    expect(digest(out.toString(), maxLines: 2), [
      'findmnt: /a0: [E] target specified more than once (×2)',
      'findmnt: /a1: [E] target specified more than once',
      'findmnt: 2 hata satırı daha gösterilmedi',
    ]);
  });

  test('a long line is cut', () {
    final lines = digest(
      '/${'b' * 100}\n   [E] ${'c' * 100}: No such file or directory\n',
    );
    expect(lines.single.length, FindmntVerifyDigest.maxLineLength);
  });
}
