// VM run 1208141, stage 8: `done < <(find …)` ended with -125. Bash does not
// wait for a process substitution, so it may still be exiting when the
// command returns and the session supervisor counts it as a leaked child.
// The scripts the install runs read the list from a command substitution
// (waited for) instead; this file pins that and that nothing else changed.
import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/services/install_stages/post_install_validation_stage.dart';
import 'package:ro_installer/services/install_stages/target_finalization_stage.dart';

/// `<(` or `>(` as a shell word start; Dart record generics (`<(int, int)>`)
/// never sit inside the triple-quoted script literals scanned here.
final _processSubstitution = RegExp(r'(^|[\s;&|(])[<>]\(', multiLine: true);

/// The list loop as it was before the fix, rebuilt from the new text.
const _oldFind = r'''
  find \
    /etc/xdg \
    /etc/skel \
    /home \
    /root \
    -path '*/.config/plasma-org.kde.plasma.desktop-appletsrc' \
    -type f 2>/dev/null || true
''';
const _newPrelude =
    'launcher_files="\$(\n'
    '$_oldFind'
    ')"\n'
    'if [ -n "\$launcher_files" ]; then\n';
const _newFooter = '  done <<< "\$launcher_files"\nfi\n';
const _oldFooter = 'done < <(\n$_oldFind)\n';

String _replaceOnce(String text, String from, String to) {
  expect(from.allMatches(text).length, 1, reason: from);
  return text.replaceFirst(from, to);
}

String _asBefore(String script) => _replaceOnce(
  _replaceOnce(script, _newPrelude, ''),
  _newFooter,
  _oldFooter,
);

void main() {
  final scripts = <String, String>{
    'stage 6 cleanup v1': plasmaLauncherCleanupScript,
    'stage 6 cleanup v2': plasmaLauncherCleanupScriptV2,
    'stage 8 check v1': postInstallPlasmaLauncherValidationScript,
    'stage 8 check v2': postInstallPlasmaLauncherValidationScriptV2,
  };

  group('no process substitution', () {
    for (final MapEntry(:key, :value) in scripts.entries) {
      test(key, () {
        expect(_processSubstitution.hasMatch(value), isFalse);
        expect(value, contains(_newPrelude));
        expect(value, contains(_newFooter));
      });
    }

    test('in any script literal under lib/', () {
      final literal = RegExp(r"r?('''|\x22\x22\x22)([\s\S]*?)\1");
      final hits = <String>[];
      for (final file in Directory('lib').listSync(recursive: true)) {
        if (file is! File || !file.path.endsWith('.dart')) continue;
        for (final m in literal.allMatches(file.readAsStringSync())) {
          if (_processSubstitution.hasMatch(m.group(2)!)) hits.add(file.path);
        }
      }
      expect(hits, isEmpty);
    });

    test('in the shell scripts under linux/', () {
      final hits = <String>[];
      for (final file in Directory('linux').listSync()) {
        if (file is! File) continue;
        final text = file.readAsStringSync();
        final shell =
            file.path.endsWith('.sh') ||
            RegExp(r'^#!.*\b(ba)?sh\b').hasMatch(text);
        if (shell && _processSubstitution.hasMatch(text)) hits.add(file.path);
      }
      expect(hits, isEmpty);
    });
  });

  group('same behaviour as the process substitution (real bash)', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('ro-procsub'));
    tearDown(() => dir.deleteSync(recursive: true));

    final fixed = RegExp(
      r'/(etc/xdg|etc/skel|home|root|usr/share/applications|'
      r'usr/local/share/applications|'
      r'var/lib/flatpak/exports/share/applications)\b',
    );
    String local(String script) =>
        script.replaceAllMapped(fixed, (m) => '${dir.path}${m[0]}');

    const config = '.config/plasma-org.kde.plasma.desktop-appletsrc';
    void write(String path, String text) => File('${dir.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);

    final roots = <String, void Function()>{
      'nothing exists': () {},
      'no launcher files': () {
        for (final d in ['etc/xdg', 'etc/skel', 'home/a', 'root']) {
          Directory('${dir.path}/$d').createSync(recursive: true);
        }
      },
      'mixed launchers': () {
        write('usr/share/applications/good.desktop', '');
        write('var/lib/flatpak/exports/share/applications/flat.desktop', '');
        write(
          'root/$config',
          '[x]\nlaunchers=applications:good.desktop,'
              'applications:gone.desktop,preferred://browser\nother=1\n',
        );
        write('home/a b/$config', 'launchers=applications:flat.desktop\n');
        write('home/old/$config', 'launchers=applications:stale.desktop');
        write('etc/skel/$config', 'launchers=,applications:x.desktop,\n');
        write('etc/xdg/$config', '[General]\n');
        write('home/old/.cache/icon-cache.kcache', '');
        write('home/old/.cache/ksycoca6_x', '');
      },
    };

    Map<String, String> snapshot() => {
      for (final f in dir.listSync(recursive: true))
        if (f is File)
          f.path.substring(dir.path.length): f.readAsStringSync(),
    };

    Future<(int, String, String, Map<String, String>)> run(
      String script,
      List<String> args,
      void Function() build,
    ) async {
      for (final e in dir.listSync()) {
        e.deleteSync(recursive: true);
      }
      build();
      final r = await Process.run('bash', [
        '-c',
        local(script),
        'ro-installer-launchers',
        ...args,
      ]);
      final lines = (r.stderr as String).split('\n')..sort();
      return (r.exitCode, r.stdout as String, lines.join('\n'), snapshot());
    }

    for (final MapEntry(key: name, value: script) in scripts.entries) {
      for (final MapEntry(key: rootName, value: build) in roots.entries) {
        for (final kept in [false, true]) {
          if (kept && !name.endsWith('v2')) continue;
          test('$name, $rootName${kept ? ', kept /home' : ''}', () async {
            final args = [if (kept) '${dir.path}/home'];
            final before = await run(_asBefore(script), args, build);
            final after = await run(script, args, build);
            expect(after.$1, before.$1, reason: 'exit status');
            expect(after.$2, before.$2, reason: 'stdout');
            expect(after.$3, before.$3, reason: 'stderr');
            expect(after.$4, before.$4, reason: 'files');
          });
        }
      }
    }

    test('the expected results, not only equal ones', () async {
      final empty = roots['nothing exists']!;
      final mixed = roots['mixed launchers']!;
      for (final check in [
        postInstallPlasmaLauncherValidationScript,
        postInstallPlasmaLauncherValidationScriptV2,
      ]) {
        final none = await run(check, const [], empty);
        expect((none.$1, none.$3), (0, ''));
        final bad = await run(check, const [], mixed);
        expect(bad.$1, 1);
        expect(
          bad.$3.split('\n').where((l) => l.isNotEmpty),
          unorderedEquals([
            'Missing launcher desktop id in ${dir.path}/root/$config: '
                'gone.desktop',
            'Missing launcher desktop id in ${dir.path}/home/old/$config: '
                'stale.desktop',
            'Missing launcher desktop id in ${dir.path}/etc/skel/$config: '
                'x.desktop',
          ]),
        );
      }
      final cleaned = await run(plasmaLauncherCleanupScript, const [], mixed);
      expect(cleaned.$1, 0);
      expect(
        cleaned.$4['/root/$config'],
        '[x]\nlaunchers=applications:good.desktop,preferred://browser\n'
        'other=1\n',
      );
      expect(cleaned.$4['/home/old/$config'], 'launchers=\n');
      expect(
        cleaned.$4['/home/a b/$config'],
        'launchers=applications:flat.desktop\n',
      );
      expect(cleaned.$4.keys.where((k) => k.contains('.cache')), isEmpty);
      final kept = await run(plasmaLauncherCleanupScriptV2, [
        '${dir.path}/home',
      ], mixed);
      expect(kept.$1, 0);
      expect(
        kept.$4['/home/old/$config'],
        'launchers=applications:stale.desktop',
      );
      expect(kept.$4.keys.where((k) => k.contains('.cache')), hasLength(2));
    });
  });
}
