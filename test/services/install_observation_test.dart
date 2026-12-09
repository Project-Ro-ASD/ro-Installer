import 'package:ro_installer/services/install_preflight.dart';
import 'dart:async';
import 'dart:convert';
import 'package:test/test.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/install_observation.dart';
import 'package:ro_installer/services/install_stages/leftover_cleanup.dart';
import 'package:ro_installer/services/install_stages/selinux_relabel.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/session_report.dart';
import 'package:ro_installer/services/install_stages/bootloader_stage.dart';
import 'install_service_finalization_test.dart'
    show PipelineGraph, state, empty, noMutation;

void main() {
  for (final fault in [
    'success',
    'main',
    'efi',
    'bootloader',
    'exception',
    'cleanup',
    'preflight',
    'partition',
  ]) {
    test(
      'structured pipeline $fault preserves outcome and stage spans',
      () async {
        final graph = PipelineGraph()..fault = fault;
        if (fault == 'partition') {
          graph.addResponseForCommand('wipefs', exitCode: 1);
        }
        if (fault == 'bootloader') {
          graph.addResponse('chroot', [
            '/mnt',
            'sh',
            '-c',
            bootloaderDracutScript,
          ], exitCode: 1);
        }
        if (fault == 'cleanup') graph.busy.add('/mnt/boot/efi');
        if (fault == 'preflight') {
          graph.addResponse(
            'sh',
            InstallPreflight.toolCheckArguments,
            exitCode: 1,
          );
        }
        final events = <Map<String, dynamic>>[];
        final service = InstallService(
          commandRunner: graph,
          sessionFactory: (_) async => graph.session(),
          observationFactory: () => InstallObservation(
            sink: (e) async {
              events.add(e);
            },
          ),
        );
        final result = await service.runInstall(
          state(),
          (_, _) {},
          (_) {},
          isMock: fault != 'preflight',
        );
        expect(result, fault == 'success');
        expect(events.where((e) => e['op'] == 'outcome'), hasLength(1));
        final outcome = events.last['outcome'] as Map<String, dynamic>;
        expect(outcome['terminalStatus'], result ? 'success' : 'failed');
        expect(outcome['primaryError'], service.lastOutcome!.primaryFailure);
        expect(
          outcome['cleanupStatus'],
          service.lastOutcome!.cleanup.success ? 'success' : 'failed',
        );
        final payloads = events
            .where((e) => e['op'] == 'observe')
            .map((e) => e['event'] as Map<String, dynamic>)
            .toList();
        expect(
          payloads.every((e) => validSchema(e, ['object', 'payload'])),
          isTrue,
        );
        final ended = payloads
            .where((e) => e['eventType'] == 'stage.end')
            .toList();
        if (fault == 'success') {
          expect(
            ended.map((e) => e['stageId']),
            List.generate(9, (i) => i + 1),
          );
        }
        if (fault == 'preflight') {
          expect(ended, isEmpty);
          final tools = payloads.where(
            (e) =>
                e['operationId'] == 'preflight.tools' &&
                e['eventType'] == 'span.end',
          );
          expect(tools, hasLength(1));
          expect(tools.single['status'], 'failed');
          expect(
            validSchema(
              {...tools.single, 'operationId': 'preflight.tool.rsync'},
              ['object', 'payload'],
            ),
            true,
          );
          noMutation(graph);
        }
        if (fault == 'partition') expect(outcome['failedStage'], 2);
        if (fault == 'exception') expect(outcome['failedStage'], 4);
        if (fault == 'bootloader') {
          expect(outcome['failedStage'], 7);
          expect(outcome['primaryError'], 'STAGE_7_FAILED');
          expect(ended.last['stageId'], 7);
          expect(ended.last['status'], 'failed');
          expect(outcome['cleanupStatus'], 'success');
        }
        if (!const ['cleanup'].contains(fault)) empty(graph);
        expect(jsonEncode(events), isNot(contains('/dev/vda')));
        expect(
          payloads.every(
            (e) => !e.containsKey('stdout') && !e.containsKey('command'),
          ),
          isTrue,
        );
      },
    );
  }
  for (final failing in [false, true]) {
    test(
      'throwing telemetry sink never changes engine or cleanup fail=$failing',
      () async {
        final graph = PipelineGraph()..fault = failing ? 'main' : 'success';
        final service = InstallService(
          commandRunner: graph,
          sessionFactory: (_) async => graph.session(),
          observationFactory: () => InstallObservation(
            sink: (_) async => throw StateError('SECRET_SENTINEL'),
          ),
        );
        expect(
          await service.runInstall(state(), (_, _) {}, (_) {}, isMock: true),
          !failing,
        );
        empty(graph);
        expect(service.lastOutcome!.cleanup.success, isTrue);
      },
    );
  }
  // VM campaign 1: a failed check (no failing command) left no trace outside
  // the guest. The stage's own error lines now go to the session.
  for (final fault in ['success', 'bootloader']) {
    test('a failed stage reports its own error lines ($fault)', () async {
      final graph = PipelineGraph()..fault = fault;
      if (fault == 'bootloader') {
        graph.addResponse('chroot', [
          '/mnt',
          'sh',
          '-c',
          bootloaderDracutScript,
        ], exitCode: 1);
      }
      final reasons = <Map<String, dynamic>>[];
      final service = InstallService(
        commandRunner: graph,
        sessionFactory: (_) async => graph.session(),
        failureReasonSink: (request) async => reasons.add(request),
      );
      final result = await service.runInstall(
        state(),
        (_, _) {},
        (_) {},
        isMock: true,
      );
      expect(result, fault == 'success');
      expect(reasons, [
        if (fault == 'bootloader')
          {
            'op': 'reason',
            'stage': 7,
            'lines': ['HATA: Dracut initramfs oluşturma başarısız.'],
          },
      ]);
    });
  }
  // VM u3: rsync exit 23 named no cause. rsync's own error lines (redacted)
  // now lead the stage-5 reason, the stage summary and message close it.
  test(
    'a failed copy reports rsync error lines first, within the bound',
    () async {
      final graph = _RsyncErrorGraph();
      final reasons = <Map<String, dynamic>>[];
      final service = InstallService(
        commandRunner: graph,
        sessionFactory: (_) async => graph.session(),
        failureReasonSink: (request) async => reasons.add(request),
      );
      expect(
        await service.runInstall(state(), (_, _) {}, (_) {}, isMock: true),
        isFalse,
      );
      expect(reasons, hasLength(1));
      expect(reasons.single['stage'], 5);
      final lines = reasons.single['lines'] as List<String>;
      expect(lines, hasLength(InstallService.failureReasonLines));
      expect(
        lines.first,
        'HATA: rsync: [receiver] rsync_xal_set: lsetxattr(/mnt/usr/lib/…, security.selinux) failed: Operation not supported (95)',
      );
      expect(lines[7], 'HATA: rsync: 3 hata satırı daha gösterilmedi');
      expect(
        lines[8],
        'HATA: copy.main başarısız; son durum: rsync çıkış kodu 23',
      );
      expect(lines[9], contains('Ana dosya aktarımı başarısız'));
      expect(lines.join('\n'), isNot(contains('secret')));
    },
  );
  test('a throwing reason sink never changes the result', () async {
    final graph = PipelineGraph()..fault = 'bootloader';
    graph.addResponse('chroot', [
      '/mnt',
      'sh',
      '-c',
      bootloaderDracutScript,
    ], exitCode: 1);
    final service = InstallService(
      commandRunner: graph,
      sessionFactory: (_) async => graph.session(),
      failureReasonSink: (_) async => throw StateError('boom'),
    );
    expect(
      await service.runInstall(state(), (_, _) {}, (_) {}, isMock: true),
      false,
    );
    empty(graph);
    expect(service.lastOutcome!.primaryFailure, 'STAGE_7_FAILED');
  });
  test('throwing telemetry construction never changes engine result', () async {
    final graph = PipelineGraph();
    final service = InstallService(
      commandRunner: graph,
      sessionFactory: (_) async => graph.session(),
      observationFactory: () => throw StateError('SECRET_SENTINEL'),
    );
    expect(
      await service.runInstall(state(), (_, _) {}, (_) {}, isMock: true),
      isTrue,
    );
    empty(graph);
  });
  test(
    'telemetry clock exception cannot change successful installation',
    () async {
      final graph = PipelineGraph();
      var ticks = 0;
      final service = InstallService(
        commandRunner: graph,
        sessionFactory: (_) async => graph.session(),
        observationFactory: () => InstallObservation(
          microseconds: () {
            if (++ticks > 3) throw StateError('SECRET_SENTINEL');
            return ticks * 1000;
          },
        ),
      );
      expect(
        await service.runInstall(state(), (_, _) {}, (_) {}, isMock: true),
        isTrue,
      );
      empty(graph);
    },
  );
  test('monotonic partial stage uses injected elapsed clock', () async {
    var micros = 1000;
    final events = <Map<String, dynamic>>[];
    final observer = InstallObservation(
      microseconds: () => micros,
      sink: (e) async => events.add(e),
    );
    await observer.beginStage(5);
    micros += 1234000;
    await observer.endStage(5, false, error: 'STAGE_5_FAILED');
    await observer.finish(
      success: false,
      primary: 'STAGE_5_FAILED',
      cleanup: false,
      remaining: 2,
    );
    final ended = events.singleWhere(
      (e) => e['event']?['eventType'] == 'stage.end',
    )['event'];
    expect(ended['durationMs'], 1234);
    expect(ended['status'], 'failed');
    expect(events.last['outcome']['engineDurationMs'], 1234);
    expect(events.last['outcome']['failedStage'], 5);
    expect(events.last['outcome']['remainingResources'], 2);
  });
  test('finish reports the verified boot menu in the outcome', () async {
    final events = <Map<String, dynamic>>[];
    final observer = InstallObservation(sink: (e) async => events.add(e));
    await observer.finish(
      success: true,
      primary: null,
      cleanup: true,
      remaining: 0,
      boot: const BootReport(
        hidden: false,
        otherSystems: 2,
        selinuxRelabel: SelinuxRelabel.firstBoot,
        leftoverCleanup: LeftoverCleanup.failed,
      ),
    );
    expect(events.last['outcome']['boot'], {
      'menu': 'visible',
      'otherSystems': 2,
      'selinuxRelabel': 'firstBoot',
      'leftoverCleanup': 'failed',
    });
  });
  test('finish without stage 8 reports no boot state', () async {
    final events = <Map<String, dynamic>>[];
    final observer = InstallObservation(sink: (e) async => events.add(e));
    await observer.finish(success: false, primary: null, cleanup: true);
    expect(events.last['outcome']['boot'], isNull);
  });

  group('slow observation channel', () {
    const wait = Duration(milliseconds: 20);
    InstallObservation make(
      ObservationSink sink, {
      Duration hard = const Duration(milliseconds: 400),
    }) => InstallObservation(
      sink: sink,
      callerWait: wait,
      hardTimeout: hard,
      drainWait: const Duration(milliseconds: 300),
    );

    test('a late answer does not poison later events or the outcome', () async {
      final seen = <Map<String, dynamic>>[];
      var inFlight = 0, maxInFlight = 0;
      final observer = make((e) async {
        maxInFlight = ++inFlight > maxInFlight ? inFlight : maxInFlight;
        if (e['event']?['eventType'] == 'stage.end') {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        seen.add(e);
        inFlight--;
      });
      await observer.beginStage(6);
      final slow = Stopwatch()..start();
      await observer.endStage(6, true);
      expect(slow.elapsedMilliseconds, lessThan(70));
      await observer.beginStage(7);
      await observer.endStage(7, true);
      await observer.finish(success: true, primary: null, cleanup: true);
      expect(maxInFlight, 1);
      expect(seen.map((e) => e['event']?['eventType'] ?? e['op']).toList(), [
        'stage.start',
        'stage.end',
        'stage.start',
        'stage.end',
        'span.end',
        'outcome',
      ]);
      expect(observer.available, isTrue);
    });

    test(
      'a hung channel loses events, never blocks, sends no outcome',
      () async {
        final seen = <Map<String, dynamic>>[];
        final hang = Completer<void>();
        final observer = make((e) async {
          seen.add(e);
          await hang.future;
        }, hard: const Duration(milliseconds: 100));
        final watch = Stopwatch()..start();
        await observer.beginStage(1);
        await observer.endStage(1, true);
        await observer.beginStage(2);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await observer.endStage(2, true);
        await observer.finish(success: true, primary: null, cleanup: true);
        expect(watch.elapsedMilliseconds, lessThan(900));
        expect(seen, hasLength(1));
        expect(seen.any((e) => e['op'] == 'outcome'), isFalse);
        expect(observer.available, isFalse);
        hang.complete();
      },
    );

    test('a lost event is never followed by a success outcome', () async {
      var n = 0;
      final seen = <Map<String, dynamic>>[];
      final observer = make((e) async {
        if (++n == 2) throw StateError('transport');
        seen.add(e);
      });
      await observer.beginStage(1);
      await observer.endStage(1, true);
      await observer.beginStage(2);
      await observer.finish(success: true, primary: null, cleanup: true);
      expect(seen.where((e) => e['op'] == 'outcome'), isEmpty);
      expect(seen, hasLength(1));
    });
  });
}

class _RsyncErrorGraph extends PipelineGraph {
  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) {
    if (command == 'rsync' && args.last == '/mnt/') {
      addResponse(
        command,
        args,
        exitCode: 23,
        stderr: [
          'rsync: [receiver] rsync_xal_set: lsetxattr(""/mnt/usr/lib/secret-a/x"","security.selinux") failed: Operation not supported (95)',
          for (var i = 0; i < 8; i++)
            'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/opt/d$i/x","user.$i") failed: Operation not permitted (1)',
          'rsync error: some files/attrs were not transferred (see previous errors) (code 23) at main.c(1394) [sender=3.5.0]',
        ].join('\n'),
      );
    }
    return super.run(
      command,
      args,
      isMock: isMock,
      onLog: onLog,
      timeout: timeout,
      stdinText: stdinText,
    );
  }
}
