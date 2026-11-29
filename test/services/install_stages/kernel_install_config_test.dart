import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/services/install_stages/kernel_install_config.dart';

/// Production scripts against a temporary tree; only paths are redirected.
/// chown and stat are stubbed because the tests are not root.
class Tree {
  final root = Directory.systemTemp.createTempSync('ro-kconf-').path;
  Tree() {
    for (final dir in [
      'etc/kernel',
      'usr/lib/kernel',
      'usr/local/lib/kernel',
      'usr/lib/modules/6.1-x',
      'boot/loader',
      'bin',
    ]) {
      Directory('$root/$dir').createSync(recursive: true);
    }
    File('$root/boot/vmlinuz-6.1-x').writeAsStringSync('kernel');
    // Another system's marker: alone it would select the BLS layout.
    File('$root/boot/loader/entries.srel').writeAsStringSync('type1\n');
    tool('chown', 'printf "%s\\n" "\$*" >> $root/chown-log');
    tool('stat', 'printf "%s\\n" "\${OWNER:-0:0:644}"');
  }
  String get conf => '$root/etc/kernel/install.conf';
  void tool(String name, String body) {
    File('$root/bin/$name').writeAsStringSync('#!/bin/sh\n$body\n');
    Process.runSync('chmod', ['+x', '$root/bin/$name']);
  }

  void write(String path, String text) => File('$root/$path')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);

  ProcessResult run(
    String script, {
    Map<String, String> env = const {},
  }) => Process.runSync(
    'sh',
    [
      '-c',
      'umask 077\n${script.replaceAllMapped(RegExp(r'/etc/kernel|/usr/lib/|/usr/local/lib/|/lib/modules|/boot(?![a-z])'), (m) => '$root${m[0]}')}',
    ],
    environment: {'PATH': '$root/bin:${Platform.environment['PATH']}', ...env},
  );
  ProcessResult write_() => run(kernelInstallConfigScript);
  ProcessResult check({Map<String, String> env = const {}}) =>
      run(postInstallKernelInstallConfigValidationScript, env: env);
  List<String> get leftovers => Directory('$root/etc/kernel')
      .listSync(followLinks: false)
      .map((e) => e.path.split('/').last)
      .where((name) => name != 'install.conf')
      .toList();
  void dispose() => Directory(root).deleteSync(recursive: true);
}

void main() {
  late Tree t;
  setUp(() => t = Tree());
  tearDown(() => t.dispose());
  String expected(String kept) =>
      '${kept}BOOT_ROOT=${t.root}/boot\nlayout=other\n';

  group('write', () {
    test('no shipped file: just the two keys, 0644, owner set', () {
      expect(t.write_().exitCode, 0);
      expect(File(t.conf).readAsStringSync(), expected(''));
      expect(File(t.conf).statSync().modeString(), 'rw-r--r--');
      expect(
        File('${t.root}/chown-log').readAsStringSync(),
        startsWith('0:0 '),
      );
      expect(t.leftovers, isEmpty);
    });
    for (final place in ['etc', 'usr/local/lib', 'usr/lib']) {
      test('the effective file is the first one found: $place', () {
        const order = ['etc', 'usr/local/lib', 'usr/lib'];
        for (final other in order.skip(order.indexOf(place) + 1)) {
          t.write('$other/kernel/install.conf', 'uki_generator=wrong\n');
        }
        t.write(
          '$place/kernel/install.conf',
          '# vendor\n\ninitrd_generator=dracut\n layout = "bls"\n'
              'BOOT_ROOT=/efi\nlayout=uki\nMACHINE_ID=\'abc\'\n'
              'entry_name_format="%e %v"\nBOOT_ROOT_X=1',
        );
        expect(t.write_().exitCode, 0);
        expect(
          File(t.conf).readAsStringSync(),
          expected(
            '# vendor\n\ninitrd_generator=dracut\nMACHINE_ID=\'abc\'\n'
            'entry_name_format="%e %v"\nBOOT_ROOT_X=1\n',
          ),
        );
      });
    }
    test('writing twice changes nothing', () {
      t.write('usr/lib/kernel/install.conf', 'initrd_generator=dracut\n');
      expect(t.write_().exitCode, 0);
      final once = File(t.conf).readAsStringSync();
      expect(t.write_().exitCode, 0);
      expect(File(t.conf).readAsStringSync(), once);
    });
    test('a link is replaced, its target is neither changed nor followed', () {
      t.write('usr/lib/kernel/vendor.conf', 'initrd_generator=dracut\n');
      Link(t.conf).createSync('${t.root}/usr/lib/kernel/vendor.conf');
      expect(t.write_().exitCode, 0);
      expect(FileSystemEntity.isLinkSync(t.conf), false);
      expect(
        File(t.conf).readAsStringSync(),
        expected('initrd_generator=dracut\n'),
      );
      expect(
        File('${t.root}/usr/lib/kernel/vendor.conf').readAsStringSync(),
        'initrd_generator=dracut\n',
      );
    });
    test('a masked file means no settings, a dangling link the next file', () {
      t.write('usr/lib/kernel/install.conf', 'uki_generator=ukify\n');
      Link(t.conf).createSync('/dev/null');
      expect(t.write_().exitCode, 0);
      expect(File(t.conf).readAsStringSync(), expected(''));
      File(t.conf).deleteSync();
      Link(t.conf).createSync('/nonexistent/x');
      expect(t.write_().exitCode, 0);
      expect(
        File(t.conf).readAsStringSync(),
        expected('uki_generator=ukify\n'),
      );
    });
    for (final text in [
      'initrd_generator=dra\\\ncut\n',
      '# comment \\\nlayout=bls\n',
      'uki_generator="open\nlayout=bls"\n',
      'uki_generator=a"b"\n',
      'not an assignment\n',
      'A=1 \$(x) "y\n',
      '${'#' * 70000}\n',
    ]) {
      test('unclear content is refused, the old file stays: '
          '${text.substring(0, 12).trim()}', () {
        t.write('etc/kernel/install.conf', text);
        expect(t.write_().exitCode, isNot(0));
        expect(File(t.conf).readAsStringSync(), text);
        expect(t.leftovers, isEmpty);
      });
    }
    test('a directory in the way, or a linked /etc/kernel, is refused', () {
      Directory(t.conf).createSync();
      expect(t.write_().exitCode, isNot(0));
      Directory('${t.root}/etc/kernel').deleteSync(recursive: true);
      Directory('${t.root}/elsewhere').createSync();
      Link('${t.root}/etc/kernel').createSync('${t.root}/elsewhere');
      expect(t.write_().exitCode, isNot(0));
      expect(Directory('${t.root}/elsewhere').listSync(), isEmpty);
    });
  });

  group('validate', () {
    /// Stub with the real option names; reports what it was given.
    void inspecting({
      String? bootRoot,
      String layout = 'other',
      String help = '  [inspect [[[KERNEL-VERSION]  Print details',
      int status = 0,
    }) => t.tool('kernel-install', '''
if [ "\$1" = --help ]; then printf '%s\\n' 'Commands:' '$help'; exit 0; fi
[ "\$1" = inspect ] || exit 9
printf '%s|%s|%s\\n' "\${BOOT_ROOT-unset}" "\${KERNEL_INSTALL_CONF_ROOT-unset}" "\$*" > ${t.root}/inspect-log
printf '        Machine ID: x\\n            Layout: $layout\\n         Boot Root: ${bootRoot ?? '${t.root}/boot'}\\n Plugin Arguments: add|remove\\n'
exit $status''');

    setUp(() {
      expect(t.write_().exitCode, 0);
      inspecting();
    });
    test('passes, and inspect runs without the variable', () {
      final result = t.check(
        env: {'BOOT_ROOT': '/boot/efi', 'KERNEL_INSTALL_CONF_ROOT': '/x'},
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        File('${t.root}/inspect-log').readAsStringSync().trim(),
        'unset|unset|inspect 6.1-x ${t.root}/boot/vmlinuz-6.1-x',
      );
    });
    test('without inspect the file checks alone decide', () {
      inspecting(help: '  list  List installed kernels');
      expect(t.check().exitCode, 0);
      expect(File('${t.root}/inspect-log').existsSync(), false);
      File(t.conf).deleteSync();
      expect(t.check().exitCode, isNot(0));
    });
    test('what kernel-install reports must match', () {
      for (final prepare in [
        () => inspecting(bootRoot: '/boot/efi'),
        () => inspecting(bootRoot: '${t.root}/boot x'),
        () => inspecting(layout: 'bls'),
        () => inspecting(layout: 'other\\n Layout: other'),
        () => inspecting(status: 1),
        () => t.tool('kernel-install', '[ "\$1" != --help ]'),
        () => t.tool(
          'kernel-install',
          '[ "\$1" = --help ] && echo "  inspect x"; exit 0',
        ),
      ]) {
        prepare();
        expect(t.check().exitCode, isNot(0));
      }
    });
    test('the file must be regular, root 0644, with exactly these keys', () {
      expect(t.check(env: {'OWNER': '0:0:600'}).exitCode, isNot(0));
      expect(t.check(env: {'OWNER': '1000:0:644'}).exitCode, isNot(0));
      final good = File(t.conf).readAsStringSync();
      for (final bad in [
        '',
        'layout=other\n',
        '${good}layout=bls\n',
        '$good layout = bls\n',
        '${good}BOOT_ROOT=/efi\n',
        good.replaceFirst('layout=other', 'layout="other"'),
      ]) {
        File(t.conf).writeAsStringSync(bad);
        expect(t.check().exitCode, isNot(0), reason: bad);
      }
      File(t.conf).deleteSync();
      t.write('real.conf', good);
      Link(t.conf).createSync('${t.root}/real.conf');
      expect(t.check().exitCode, isNot(0));
    });
    for (final place in ['etc', 'usr/local/lib', 'usr/lib']) {
      test('a drop-in in $place must not outrank it', () {
        t.write('$place/kernel/install.conf.d/50.conf', 'uki_generator=x\n');
        expect(t.check().exitCode, 0);
        t.write('$place/kernel/install.conf.d/60.conf', ' layout = uki\n');
        expect(t.check().exitCode, isNot(0));
      });
    }
  });

  group('real kernel-install inspect', () {
    ProcessResult inspect() => Process.runSync(
      'sh',
      [
        '-c',
        'unset BOOT_ROOT; kernel-install inspect 6.1-x ${t.root}/boot/vmlinuz-6.1-x',
      ],
      environment: {
        'KERNEL_INSTALL_CONF_ROOT': '${t.root}/etc/kernel',
        'LC_ALL': 'C',
      },
    );
    final available =
        Process.runSync('sh', [
              '-c',
              'kernel-install --help 2>/dev/null | grep -q inspect',
            ]).exitCode ==
            0
        ? null
        : 'no kernel-install inspect on this host';
    test('the written file beats entries.srel=type1 in the boot root', () {
      t.write(
        'etc/kernel/install.conf',
        'BOOT_ROOT=${t.root}/boot\ninitrd_generator=dracut\n',
      );
      expect(inspect().stdout, contains('Layout: bls')); // the danger
      expect(t.write_().exitCode, 0);
      final result = inspect();
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('Layout: other'));
      expect(result.stdout, contains('Boot Root: ${t.root}/boot\n'));
      expect(result.stdout, contains('Initrd Generator: dracut'));
    }, skip: available);
    test('stage 8 accepts the real report and refuses the BLS one', () {
      // The stub only redirects the configuration directory.
      final real = Process.runSync('sh', [
        '-c',
        'command -v kernel-install',
      ]).stdout.toString().trim();
      t.tool(
        'kernel-install',
        'export KERNEL_INSTALL_CONF_ROOT=${t.root}/etc/kernel; exec $real "\$@"',
      );
      expect(t.write_().exitCode, 0);
      final ok = t.check();
      expect(ok.exitCode, 0, reason: '${ok.stderr}');
      // A drop-in from a place the file check does not know.
      t.tool(
        'kernel-install',
        'export KERNEL_INSTALL_CONF_ROOT=${t.root}/other; exec $real "\$@"',
      );
      t.write('other/install.conf', 'BOOT_ROOT=${t.root}/boot\n');
      expect(t.check().exitCode, isNot(0));
    }, skip: available);
  });
}
