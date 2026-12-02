import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/services/install_stages/other_systems_menu.dart';

const winGuid = '11111111-2222-3333-4444-555555555555';
const otherGuid = '66666666-7777-8888-9999-aaaaaaaaaaaa';

DetectedSystem system({
  String kind = 'windows',
  String label = 'Windows',
  String disk = '/dev/nvme0n1',
  int partitionNumber = 1,
  String partitionGuid = winGuid,
  String espUuid = 'ABCD-1234',
  String loaderPath = '/EFI/Microsoft/Boot/bootmgfw.efi',
}) => DetectedSystem.fromJson({
  'kind': kind,
  'label': label,
  'disk': disk,
  'partitionNumber': partitionNumber,
  'partitionGuid': partitionGuid,
  'espUuid': espUuid,
  'loaderPath': loaderPath,
});

OtherSystemFields fields({
  String kind = 'windows',
  String label = 'Windows',
  String disk = '/dev/nvme0n1',
  int partitionNumber = 1,
  String partitionGuid = winGuid,
  String espUuid = 'ABCD-1234',
  String loaderPath = '/EFI/Microsoft/Boot/bootmgfw.efi',
}) => (
  kind: kind,
  label: label,
  disk: disk,
  partitionNumber: partitionNumber,
  partitionGuid: partitionGuid,
  espUuid: espUuid,
  loaderPath: loaderPath,
);

const windowsEntry =
    "menuentry 'Windows' --class windows --class os --id ro-os-$winGuid {\n"
    '\tinsmod part_gpt\n'
    '\tinsmod fat\n'
    '\tunset ro_esp\n'
    '\tsearch --no-floppy --fs-uuid --set=ro_esp ABCD-1234\n'
    '\tchainloader (\$ro_esp)/EFI/Microsoft/Boot/bootmgfw.efi\n'
    '}\n';

String cfgWith(String body, {String osProber = ''}) =>
    '### BEGIN /etc/grub.d/10_linux ###\n'
    'insmod blscfg\nblscfg\n'
    '### END /etc/grub.d/10_linux ###\n'
    '### BEGIN /etc/grub.d/30_os-prober ###\n'
    '$osProber'
    '### END /etc/grub.d/30_os-prober ###\n'
    '### BEGIN /etc/grub.d/41_ro_other_systems ###\n'
    '$body'
    '### END /etc/grub.d/41_ro_other_systems ###\n';

void main() {
  group('renderOtherSystemsScript', () {
    test('renders windows entry exactly', () {
      expect(
        renderOtherSystemsScript([system()]),
        '#!/bin/sh\nexec tail -n +3 "\$0"\n$windowsEntry',
      );
    });

    test('linux entry uses gnu-linux class', () {
      final script = renderOtherSystemsScript([
        system(
          kind: 'linux',
          label: 'Ubuntu',
          loaderPath: '/EFI/ubuntu/shimx64.efi',
        ),
      ]);
      expect(
        script,
        contains(
          "menuentry 'Ubuntu' --class gnu-linux --class os --id ro-os-$winGuid {\n",
        ),
      );
      expect(script, contains('\tchainloader (\$ro_esp)/EFI/ubuntu/shimx64.efi\n'));
    });

    test('test_duplicate_labels_get_disk_suffix', () {
      final script = renderOtherSystemsScript([
        system(),
        system(
          disk: '/dev/sda',
          partitionGuid: otherGuid,
          espUuid: 'BEEF-0001',
        ),
      ]);
      expect(script, contains("menuentry 'Windows' --class"));
      expect(script, contains("menuentry 'Windows (sda)' --class"));
      expect(
        menuLabels([
          system(),
          system(
            disk: '/dev/sda',
            partitionGuid: otherGuid,
            espUuid: 'BEEF-0001',
          ),
        ]),
        ['Windows', 'Windows (sda)'],
      );
    });

    test('still colliding labels get partition number suffix', () {
      expect(
        menuLabels([
          system(),
          system(partitionNumber: 4, partitionGuid: otherGuid),
          system(partitionNumber: 7, partitionGuid: otherGuid),
        ]),
        ['Windows', 'Windows (nvme0n1)', 'Windows (nvme0n1) #7'],
      );
    });

    test('same label on the same disk and ESP falls back to list index', () {
      final systems = [
        system(kind: 'linux', label: 'Linux', loaderPath: '/EFI/a/shimx64.efi'),
        system(kind: 'linux', label: 'Linux', loaderPath: '/EFI/b/shimx64.efi'),
        system(kind: 'linux', label: 'Linux', loaderPath: '/EFI/c/shimx64.efi'),
        system(kind: 'linux', label: 'Linux', loaderPath: '/EFI/d/shimx64.efi'),
      ];
      expect(menuLabels(systems), [
        'Linux',
        'Linux (nvme0n1)',
        'Linux (nvme0n1) #1',
        'Linux (nvme0n1) #1 #4',
      ]);
      final script = renderOtherSystemsScript(systems);
      expect(script, contains("menuentry 'Linux (nvme0n1) #1 #4' --class"));
    });

    test('index fallback skips labels that already use it', () {
      expect(
        menuLabels([
          system(label: 'Windows'),
          system(label: 'Windows (nvme0n1)'),
          system(label: 'Windows (nvme0n1) #1'),
          system(label: 'Windows (nvme0n1) #1 #5'),
          system(label: 'Windows'),
        ]),
        [
          'Windows',
          'Windows (nvme0n1)',
          'Windows (nvme0n1) #1',
          'Windows (nvme0n1) #1 #5',
          'Windows (nvme0n1) #1 #10',
        ],
      );
    });

    test('systems sharing one ESP get distinct menu ids', () {
      final systems = [
        system(),
        system(
          kind: 'linux',
          label: 'Ubuntu',
          loaderPath: '/EFI/ubuntu/shimx64.efi',
        ),
      ];
      expect(menuIds(systems), ['ro-os-$winGuid', 'ro-os-$winGuid-2']);
      final script = renderOtherSystemsScript(systems);
      expect(script, contains('--id ro-os-$winGuid {\n'));
      expect(script, contains('--id ro-os-$winGuid-2 {\n'));
    });

    test('script executed by sh prints exactly its entries', () async {
      final dir = Directory.systemTemp.createTempSync('ro-41-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final systems = [
        system(),
        system(
          kind: 'linux',
          label: r'Linux (EFI/a$b"c\d)',
          loaderPath: '/EFI/ubuntu/shimx64.efi',
        ),
      ];
      final script = renderOtherSystemsScript(systems);
      final file = File('${dir.path}/41_ro_other_systems')
        ..writeAsStringSync(script);
      final result = await Process.run('sh', [file.path]);
      expect(result.exitCode, 0);
      expect(result.stdout, script.substring(otherSystemsScriptHeader.length));
    });

    test('empty list renders only the header', () {
      expect(
        renderOtherSystemsScript([]),
        '#!/bin/sh\nexec tail -n +3 "\$0"\n',
      );
    });

    for (final bad in <String, OtherSystemFields>{
      'quote label': fields(label: "Win'dows"),
      'newline label': fields(label: 'Win\ndows'),
      'control label': fields(label: 'Win\u0007dows'),
      'c1 control label': fields(label: 'Win\u0085dows'),
      'empty label': fields(label: ''),
      'loader traversal': fields(loaderPath: '/EFI/../x.efi'),
      'loader not efi': fields(loaderPath: '/EFI/Microsoft/Boot/bootmgfw'),
      'loader space': fields(loaderPath: '/EFI/a b/x.efi'),
      'esp uuid lower': fields(espUuid: 'abcd-1234'),
      'esp uuid injection': fields(espUuid: 'ABCD-1234 }'),
      'guid upper': fields(partitionGuid: otherGuid.toUpperCase()),
      'kind unknown': fields(kind: 'bsd'),
      'disk invalid': fields(disk: '/dev/../sda'),
    }.entries) {
      test('defensively rejects ${bad.key}', () {
        expect(
          () => renderOtherSystemsScriptFromFields([bad.value]),
          throwsArgumentError,
        );
      });
    }
  });

  group('verifyOtherSystemsInGrubCfg', () {
    test('accepts rendered entries', () {
      expect(
        verifyOtherSystemsInGrubCfg(cfgWith(windowsEntry), [system()]),
        [],
      );
    });

    test('verify detects missing entry', () {
      final errors = verifyOtherSystemsInGrubCfg(cfgWith(''), [system()]);
      expect(errors, isNotEmpty);
      expect(errors.join('\n'), contains('ro-os-$winGuid'));
    });

    test('verify detects duplicated entry', () {
      final errors = verifyOtherSystemsInGrubCfg(
        cfgWith(windowsEntry + windowsEntry),
        [system()],
      );
      expect(errors, isNotEmpty);
    });

    test('verify requires the search line inside its own entry', () {
      final systems = [
        system(),
        system(
          kind: 'linux',
          label: 'Ubuntu',
          disk: '/dev/sda',
          partitionGuid: otherGuid,
          espUuid: 'BEEF-0001',
          loaderPath: '/EFI/ubuntu/shimx64.efi',
        ),
      ];
      final body = renderOtherSystemsScript(
        systems,
      ).split('\n').skip(2).join('\n');
      expect(verifyOtherSystemsInGrubCfg(cfgWith(body), systems), []);
      // Swap the search lines: each one now only exists in the other block.
      final swapped = body
          .replaceAll('--set=ro_esp ABCD-1234', '--set=ro_esp TMP')
          .replaceAll('--set=ro_esp BEEF-0001', '--set=ro_esp ABCD-1234')
          .replaceAll('--set=ro_esp TMP', '--set=ro_esp BEEF-0001');
      final errors = verifyOtherSystemsInGrubCfg(cfgWith(swapped), systems);
      expect(errors.length, 2);
      expect(errors.join('\n'), contains('ro-os-$winGuid'));
      expect(errors.join('\n'), contains('ro-os-$otherGuid'));
    });

    test('verify rejects a search line placed after the entry block', () {
      final moved = windowsEntry.replaceFirst(
        '\tsearch --no-floppy --fs-uuid --set=ro_esp ABCD-1234\n',
        '',
      );
      final errors = verifyOtherSystemsInGrubCfg(
        cfgWith('${moved}search --no-floppy --fs-uuid --set=ro_esp ABCD-1234\n'),
        [system()],
      );
      expect(errors, isNotEmpty);
    });

    test('verify requires the chainloader line inside its own entry', () {
      const line =
          '\tchainloader (\$ro_esp)/EFI/Microsoft/Boot/bootmgfw.efi\n';
      for (final body in [
        windowsEntry.replaceFirst(line, ''),
        '${windowsEntry.replaceFirst(line, '')}$line',
        windowsEntry.replaceFirst(r'($ro_esp)', ''),
        windowsEntry.replaceFirst(r'($ro_esp)', r'($root)'),
        windowsEntry.replaceFirst('bootmgfw.efi', 'other.efi'),
      ]) {
        expect(
          verifyOtherSystemsInGrubCfg(cfgWith(body), [system()]).join(),
          contains('chainloader'),
          reason: body,
        );
      }
    });

    test('verify rejects an entry that changes the global root', () {
      const search =
          '\tsearch --no-floppy --fs-uuid --set=ro_esp ABCD-1234\n';
      for (final extra in [
        '\tsearch --no-floppy --fs-uuid --set=root ABCD-1234\n',
        '\tset root=hd0,gpt1\n',
        "\tset root='hd0,gpt1'\n",
      ]) {
        expect(
          verifyOtherSystemsInGrubCfg(
            cfgWith(windowsEntry.replaceFirst(search, '$search$extra')),
            [system()],
          ),
          isNotEmpty,
          reason: extra,
        );
      }
      // The superseded form: global root plus a path without a device.
      final old = windowsEntry
          .replaceAll('--set=ro_esp', '--set=root')
          .replaceAll(r'($ro_esp)', '');
      expect(
        verifyOtherSystemsInGrubCfg(cfgWith(old), [system()]),
        isNotEmpty,
      );
      // Fedora's own entries may keep using root.
      expect(
        verifyOtherSystemsInGrubCfg(
          'search --no-floppy --fs-uuid --set=root x\n${cfgWith(windowsEntry)}',
          [system()],
        ),
        [],
      );
    });

    test('verify rejects a chainloader placed before the search', () {
      const search =
          '\tsearch --no-floppy --fs-uuid --set=ro_esp ABCD-1234\n';
      const chain =
          '\tchainloader (\$ro_esp)/EFI/Microsoft/Boot/bootmgfw.efi\n';
      expect(
        verifyOtherSystemsInGrubCfg(
          cfgWith(windowsEntry.replaceFirst('$search$chain', '$chain$search')),
          [system()],
        ),
        isNotEmpty,
      );
    });

    test('verify requires ro_esp to be cleared before the search', () {
      const unset = '\tunset ro_esp\n';
      const search =
          '\tsearch --no-floppy --fs-uuid --set=ro_esp ABCD-1234\n';
      for (final body in [
        windowsEntry.replaceFirst(unset, ''),
        windowsEntry.replaceFirst('$unset$search', '$search$unset'),
        '$unset${windowsEntry.replaceFirst(unset, '')}',
        windowsEntry.replaceFirst(search, '$search$unset'),
        windowsEntry.replaceFirst(search, '\tset ro_esp=hd0,gpt1\n$search'),
        windowsEntry.replaceFirst(search, '$search\tset ro_esp=hd0,gpt1\n'),
      ]) {
        expect(
          verifyOtherSystemsInGrubCfg(cfgWith(body), [system()]).join(),
          contains('ro_esp'),
          reason: body,
        );
      }
    });

    test('every entry clears ro_esp, so none inherits the previous device', () {
      final script = renderOtherSystemsScript([
        system(),
        system(
          disk: '/dev/sda',
          partitionGuid: otherGuid,
          espUuid: 'BEEF-0001',
        ),
      ]);
      expect(
        RegExp(
          r'\tunset ro_esp\n\tsearch [^\n]*--set=ro_esp ',
        ).allMatches(script).length,
        2,
      );
    });

    test('verify detects missing ESP search line', () {
      final errors = verifyOtherSystemsInGrubCfg(
        cfgWith(windowsEntry.replaceAll('ABCD-1234', 'ABCD-9999')),
        [system()],
      );
      expect(errors.join('\n'), contains('ABCD-1234'));
    });

    test('verify detects os-prober menuentry', () {
      final errors = verifyOtherSystemsInGrubCfg(
        cfgWith(
          windowsEntry,
          osProber: "menuentry 'Windows Boot Manager' {\n}\n",
        ),
        [system()],
      );
      expect(errors.join('\n'), contains('30_os-prober'));
    });

    test('verify detects unterminated os-prober block', () {
      final errors = verifyOtherSystemsInGrubCfg(
        '### BEGIN /etc/grub.d/30_os-prober ###\n',
        [],
      );
      expect(errors, isNotEmpty);
    });

    test('verify detects stale ro-os entry when none expected', () {
      final errors = verifyOtherSystemsInGrubCfg(cfgWith(windowsEntry), []);
      expect(errors, isNotEmpty);
    });

    test('empty systems and clean config pass', () {
      expect(verifyOtherSystemsInGrubCfg(cfgWith(''), []), []);
    });

    test('shared ESP entries are each found once', () {
      final systems = [
        system(),
        system(
          kind: 'linux',
          label: 'Ubuntu',
          loaderPath: '/EFI/ubuntu/shimx64.efi',
        ),
      ];
      final script = renderOtherSystemsScript(systems);
      final body = script.split('\n').skip(2).join('\n');
      expect(verifyOtherSystemsInGrubCfg(cfgWith(body), systems), []);
    });
  });
}
