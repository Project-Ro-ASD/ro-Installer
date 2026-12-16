import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../services/command_runner.dart';
import '../../services/helper_client.dart';
import '../../services/install_log_export_service.dart';
import '../../state/installer_state.dart';
import '../flow/install_run_controller.dart';
import '../format.dart';
import '../install/install_lines.dart';
import '../methods/layout_ring.dart';
import '../motion_policy.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../shell/stage_progress.dart';
import '../tokens.dart';
import 'done_step.dart';

/// The run of each [InstallerState]: it outlives the screen, so a rebuilt or
/// remounted [InstallStep] shows the installation that is already running (or
/// finished) instead of starting a second one.
///
/// A run lives as long as its state: it is disposed when the state is (see
/// [InstallerState.addDisposeCallback]) or when a finished run is replaced.
final Expando<InstallRunController> _runs = Expando('install runs');

/// The run [_runs] holds for [state], for tests.
@visibleForTesting
InstallRunController? debugInstallRunOf(InstallerState state) => _runs[state];

/// How many of the failing tool's last lines the screen shows; "copy all"
/// takes every one the helper sent.
const int _tailShown = 8;

/// "Kurulum": the installation as the Halka + Rehber screen. No back button
/// (the install cannot be cancelled); the window cannot be closed while a
/// shrink is writing a file system. Terminal states are minimal on purpose:
/// the finish screen replaces them.
class InstallStep extends StatefulWidget {
  const InstallStep({super.key, this.helperClient, this.exportSession});
  final HelperClient? helperClient;
  final SessionExporter? exportSession;

  @override
  State<InstallStep> createState() => _InstallStepState();
}

class _InstallStepState extends State<InstallStep> {
  late final InstallerState _state;
  late final InstallRunController _run;
  late final AppLifecycleListener _exitGuard;
  StageWithin? _rail;
  bool _rebooting = false;
  bool _copied = false;
  String? _exportMessage;

  @override
  void initState() {
    super.initState();
    _state = Provider.of<InstallerState>(context, listen: false);
    final known = _runs[_state];
    // A run that is going, or that finished while the install is still the
    // state's (not given up by a rescan), is the one to show.
    if (known != null &&
        (_state.installationActive ||
            known.terminal == InstallationTerminalState.running)) {
      _run = known;
    } else {
      // A finished run that is no longer the state's is done with.
      known?.dispose();
      final run = _run = _runs[_state] = InstallRunController(
        state: _state,
        helperClient: widget.helperClient,
        exportSession: widget.exportSession,
      );
      _state.addDisposeCallback(run.dispose);
      if (!_state.installationActive) _run.start();
    }
    _exitGuard = AppLifecycleListener(
      onExitRequested: () async =>
          _run.shrinkRunning ? AppExitResponse.cancel : AppExitResponse.exit,
    );
    _run.addListener(_onRun);
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  @override
  void dispose() {
    _exitGuard.dispose();
    _run.removeListener(_onRun);
    final rail = _rail;
    if (rail != null && rail.stageOverride != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => rail.stageOverride = null,
      );
    }
    super.dispose();
  }

  void _onRun() {
    if (!mounted) return;
    setState(() {});
    _report();
  }

  void _report() {
    if (!mounted) return;
    final rail = _rail = StageWithinScope.read(context);
    rail?.report('Install', _run.progress);
    // The rail reaches "Tamam" with the finish screen; a failure stays at
    // "Kurulum".
    rail?.stageOverride = _success ? 4 : 3;
  }

  bool get _finished => _run.terminal != InstallationTerminalState.running;
  bool get _success => _run.terminal == InstallationTerminalState.succeeded;
  bool get _rtl => Directionality.of(context) == TextDirection.rtl;
  String _ltr(String text) => isolateLtr(text, rtl: _rtl);
  bool get _shrink => _state.partitionMethod == 'shrink';
  bool get _linuxShrink => _state.confirmedShrinkPlan?.shrunk.isNtfs == false;

  Future<void> _reboot() async {
    if (_rebooting || _run.exporting) return;
    setState(() => _rebooting = true);
    _run.showStatus('install_rebooting_status');
    _run.pushLog('[REBOOT] systemctl reboot çağrılıyor...');

    final result = await CommandRunner.instance.run('systemctl', ['reboot']);
    if (!mounted) return;

    if (!result.started) {
      _run.pushLog('[REBOOT] systemctl reboot başlatılamadı: ${result.stderr}');
      setState(() => _rebooting = false);
      _run.showStatus('install_reboot_start_failed');
      return;
    }
    if (result.exitCode != 0) {
      final detail = result.stderr.isNotEmpty ? result.stderr : result.stdout;
      _run.pushLog('[REBOOT] systemctl reboot başarısız: $detail');
      setState(() => _rebooting = false);
      _run.showStatus('install_reboot_failed');
      return;
    }
    _run.pushLog('[REBOOT] Yeniden başlatma komutu başarıyla gönderildi.');
  }

  void _showLogs() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: RoColors.surface,
        insetPadding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920, maxHeight: 640),
          child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _state.t('install_logs_title'),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: RoColors.text,
                  ),
                ),
                const SizedBox(height: 14),
                // Live while the installation runs: new lines appear as the
                // helper reports them, and the view follows the tail unless
                // the user scrolled up to read.
                Expanded(
                  child: _LiveLog(
                    run: _run,
                    empty: _state.t('install_logs_empty'),
                    style: _mono(12),
                  ),
                ),
                const SizedBox(height: 14),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(_state.t('close')),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Every tail line plus the tool and the stage, for a bug report.
  Future<void> _copyAll() async {
    final failure = _run.failure;
    if (failure == null) return;
    // The same stage as the red row of the list: where the progress stopped.
    final stage = _run.stage;
    final text = [
      if (failure.tool != null)
        _state.t('install_failed_tool', {'tool': failure.tool!}),
      _state.t('install_failed_at', {'stage': _stageName(stage)}),
      ...failure.lines,
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => _copied = true);
  }

  /// Writes the session record again, on request (it is also written once
  /// when the run ends), and says where it went.
  Future<void> _exportLogs() async {
    final result = await _run.exportLogs();
    if (!mounted || result == null) return;
    setState(
      () => _exportMessage = result.success
          ? _state.t('install_export_done', {
              'path': _ltr(result.logPath ?? ''),
            })
          : _state.t('install_export_failed'),
    );
  }

  static TextStyle _mono(double size) => TextStyle(
    fontFamily: 'monospace',
    fontFamilyFallback: const ['DejaVu Sans Mono', 'Liberation Mono'],
    fontSize: size,
    height: 1.3,
    color: RoColors.text,
  );

  String _stageName(int engine) =>
      _state.t(userStageKey(userStageOf(engine), shrink: _shrink));

  Widget _stageRow(BuildContext context, int index) {
    final current = userStageOf(_run.stage);
    final failedHere = _finished && !_success && index == current;
    final done = index == 0 || _success || index < current;
    final running = !_finished && index == current && index != 0;
    final color = failedHere
        ? RoColors.danger
        : done
        ? RoColors.ok
        : running
        ? RoColors.text
        : RoColors.faint;
    final compact = RehberDensity.compactOf(context);
    return Padding(
      padding: EdgeInsets.only(top: compact ? 3 : 6),
      child: Row(
        children: [
          SizedBox(
            width: 18,
            child: failedHere
                ? const Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: RoColors.danger,
                  )
                : done
                ? const Icon(Icons.check_rounded, size: 15, color: RoColors.ok)
                : Container(
                    width: running ? 9 : 6,
                    height: running ? 9 : 6,
                    margin: const EdgeInsetsDirectional.only(start: 3),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: running ? RoColors.accentSoft : RoColors.faint,
                    ),
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _ltr(_state.t(userStageKey(index, shrink: _shrink))),
              style: TextStyle(
                fontSize: 14,
                height: 1.3,
                fontWeight: running ? FontWeight.w700 : FontWeight.w500,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _runningBody(BuildContext context) {
    // The stage list and the ring's percentage say where the installation is;
    // the log is one click away for whoever wants the detail.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < installUserStages; i++) _stageRow(context, i),
        SizedBox(height: RehberDensity.compactOf(context) ? 8 : 14),
        if (!_finished)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const ValueKey('install-live-logs'),
              onPressed: _showLogs,
              icon: const Icon(Icons.terminal_rounded, size: 16),
              label: Text(_state.t('install_inspect_logs')),
            ),
          ),
      ],
    );
  }

  Widget _failedBody(BuildContext context) {
    final failure = _run.failure;
    final compact = RehberDensity.compactOf(context);
    final tail = failure == null
        ? const <String>[]
        : failure.lines.length <= _tailShown
        ? failure.lines
        : failure.lines.sublist(failure.lines.length - _tailShown);
    // The same stage as the red row of the list: where the progress stopped.
    final stage = _run.stage;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _ltr(_state.t('install_failed_at', {'stage': _stageName(stage)})),
          key: const ValueKey('install-failed-at'),
          style: const TextStyle(
            fontSize: 15,
            height: 1.3,
            fontWeight: FontWeight.w700,
            color: RoColors.danger,
          ),
        ),
        if (failure?.tool != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              _ltr(_state.t('install_failed_tool', {'tool': failure!.tool!})),
              style: const TextStyle(
                fontSize: 13,
                height: 1.3,
                color: RoColors.muted,
              ),
            ),
          ),
        if (_run.systemsChanged)
          Padding(
            padding: EdgeInsets.only(top: compact ? 6 : 10),
            child: Text(
              _state.t('systems_changed'),
              key: const ValueKey('install-systems-changed'),
              style: const TextStyle(
                fontSize: 14,
                height: 1.4,
                color: RoColors.text,
              ),
            ),
          ),
        if (tail.isEmpty)
          Padding(
            padding: EdgeInsets.only(top: compact ? 6 : 10),
            child: Text(
              _state.t('install_failed_hint'),
              key: const ValueKey('install-failed-hint'),
              style: const TextStyle(
                fontSize: 14,
                height: 1.4,
                color: RoColors.muted,
              ),
            ),
          )
        else
          Container(
            key: const ValueKey('install-tail'),
            margin: EdgeInsets.only(top: compact ? 6 : 10),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: RoColors.base,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: RoColors.faint),
            ),
            child: SelectionArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final line in tail)
                    Text(
                      '\u2066$line\u2069',
                      textDirection: TextDirection.ltr,
                      // "Copy all" and the exported record keep the whole line.
                      maxLines: compact ? 2 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: _mono(11),
                    ),
                ],
              ),
            ),
          ),
        // "Disks changed" says what to do (rescan) and so does the shrink
        // note (what happened to the volume); neither gets a second, maybe
        // contradicting, line.
        if (!_run.systemsChanged && !_shrinkFailure)
          Padding(
            padding: EdgeInsets.only(top: compact ? 6 : 10),
            child: Text(
              _state.t(
                failure == null
                    ? 'install_failed_next_unknown'
                    : failure.untouched
                    ? 'install_failed_next_untouched'
                    : 'install_failed_next_touched',
              ),
              key: const ValueKey('install-failed-next'),
              style: TextStyle(
                fontSize: 14,
                height: 1.4,
                fontWeight: FontWeight.w600,
                color: failure == null
                    ? RoColors.muted
                    : failure.untouched
                    ? RoColors.ok
                    : RoColors.warn,
              ),
            ),
          ),
        SizedBox(height: compact ? 4 : 8),
        Wrap(
          spacing: 8,
          children: [
            TextButton.icon(
              key: const ValueKey('install-export'),
              onPressed: _run.exporting ? null : _exportLogs,
              icon: const Icon(Icons.save_alt_rounded, size: 16),
              label: Text(_state.t('install_export_logs')),
            ),
            if (failure != null)
              TextButton.icon(
                key: const ValueKey('install-copy-all'),
                onPressed: _copyAll,
                icon: Icon(
                  _copied ? Icons.check_rounded : Icons.copy_rounded,
                  size: 16,
                ),
                label: Text(_state.t('install_copy_all')),
              ),
            if (_run.systemsChanged)
              TextButton.icon(
                key: const ValueKey('install-inspect'),
                onPressed: _showLogs,
                icon: const Icon(Icons.terminal_rounded, size: 16),
                label: Text(_state.t('install_inspect_logs')),
              ),
          ],
        ),
        if (_exportMessage != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              _exportMessage!,
              key: const ValueKey('install-export-result'),
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.3,
                color: RoColors.muted,
              ),
            ),
          ),
      ],
    );
  }

  /// The helper named a shrink failure: [_terminalNote] says what happened to
  /// the volume.
  bool get _shrinkFailure =>
      '${_run.report?.json['primaryError']}'.startsWith('SHRINK_');

  /// What a finished or failed install must still tell the user.
  String? _terminalNote() {
    final report = _run.report;
    if (_success) {
      if (report?.json['boot']?['leftoverCleanup'] == 'failed') {
        return _state.t('install_leftover_cleanup_failed');
      }
      if (_state.partitionMethod == 'shrink' && !_linuxShrink) {
        return _state.t('shrink_chkdsk_note');
      }
      return null;
    }
    return switch (report?.json['primaryError']) {
      'SHRINK_REFUSED' => _state.t(
        _linuxShrink
            ? 'shrink_refused_linux_unchanged'
            : 'shrink_refused_windows_unchanged',
      ),
      'SHRINK_INCOMPLETE' => _state.t(
        _linuxShrink
            ? 'shrink_incomplete_linux_table_unchanged'
            : 'shrink_incomplete_table_unchanged',
      ),
      'SHRINK_TABLE_FAILED' => _state.t(
        _linuxShrink
            ? 'shrink_incomplete_linux_table_entry'
            : 'shrink_incomplete_table_entry',
      ),
      _ => null,
    };
  }

  Widget _underRing() {
    const small = TextStyle(
      fontSize: 13.5,
      height: 1.35,
      color: RoColors.muted,
    );
    final note = _terminalNote();
    return underRingBlock(
      width: 440,
      children: [
        if (!_finished)
          Text(
            _run.shrinkRunning
                ? _state.t(
                    _linuxShrink
                        ? 'shrink_do_not_power_off_linux'
                        : 'shrink_do_not_power_off',
                  )
                : _state.t('install_do_not_power_off'),
            key: const ValueKey('install-no-power-off'),
            textAlign: TextAlign.center,
            style: _run.shrinkRunning
                ? const TextStyle(
                    fontSize: 14,
                    height: 1.35,
                    fontWeight: FontWeight.w700,
                    color: RoColors.warn,
                  )
                : small,
          ),
        if (_finished && !_success && _run.failure?.untouched == true)
          Text(
            _state.t('install_untouched'),
            key: const ValueKey('install-untouched'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 14,
              height: 1.35,
              fontWeight: FontWeight.w600,
              color: RoColors.ok,
            ),
          ),
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              note,
              key: const ValueKey('install-note'),
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13.5,
                height: 1.35,
                color: RoColors.warn,
              ),
            ),
          ),
      ],
    );
  }

  Widget _done() {
    final status = _run.statusKey == 'install_ready_reboot_status'
        ? null
        : _run.statusText;
    return DoneView(
      key: const ValueKey('install-done'),
      title: _state.t('done_title'),
      body: _state.t('done_body'),
      note: _terminalNote(),
      restartLabel: _state.t(
        _rebooting ? 'install_rebooting' : 'install_restart',
      ),
      onRestart: _run.exporting ? null : _reboot,
      restarting: _rebooting,
      status: status == null || status.isEmpty ? null : _ltr(status),
      exportLabel: _state.t('install_export_logs'),
      onExport: _run.exporting || _rebooting ? null : _exportLogs,
      exportResult: _exportMessage,
      logsLabel: _state.t('install_inspect_logs'),
      onLogs: _showLogs,
    );
  }

  @override
  Widget build(BuildContext context) {
    // The ring fades out and the finish screen takes its place; the
    // installation view keeps its key so a rebuild never restarts it.
    return AnimatedSwitcher(
      duration: MotionScope.durationOf(
        context,
        const Duration(milliseconds: 300),
      ),
      layoutBuilder: (current, previous) =>
          Stack(fit: StackFit.expand, children: [...previous, ?current]),
      transitionBuilder: (child, animation) => IgnoreWhileLeaving(
        animation: animation,
        child: FadeTransition(opacity: animation, child: child),
      ),
      child: _success
          ? _done()
          : KeyedSubtree(
              key: const ValueKey('install-run'),
              child: _scaffold(context),
            ),
    );
  }

  Widget _scaffold(BuildContext context) {
    final progress = _run.progress.clamp(0.0, 1.0);
    final percent = (progress * 100).floor();
    // A successful run is the finish screen (see build); this is the running
    // and the failed installation.
    final color = !_finished ? RoColors.accent : RoColors.danger;
    final failed = _finished;
    final caption = !_finished
        ? _stageName(_run.stage)
        : _state.t('install_ring_failed');
    final inspect = _showLogs;
    final rescan = _run.systemsChanged && failed;
    final VoidCallback? onPrimary = !_finished
        ? null
        : rescan
        ? _state.returnToDiskSelection
        : inspect;
    final primaryLabel = !_finished
        ? _state.t('installing')
        : _state.t(rescan ? 'systems_rescan' : 'install_inspect_logs');
    return RehberScaffold(
      answers: const [],
      title: _state.t(
        !_finished ? 'install_step_title' : 'install_failed_title',
      ),
      body: Builder(
        builder: (context) =>
            failed ? _failedBody(context) : _runningBody(context),
      ),
      ring: RoRing(
        diameter: 420,
        segments: [
          RingSegment(progress <= 0 ? 0.0001 : progress, color),
          if (progress < 1) RingSegment(1 - progress, RoColors.surface),
        ],
        center: ringCenter('%$percent', caption),
      ),
      underRing: _underRing(),
      underRingHeight: 110,
      underRingWidth: 440,
      compactBelow: 700,
      onBack: null,
      primaryLabel: primaryLabel,
      primaryKey: const ValueKey('install-action'),
      primaryIcon: Icons.arrow_forward_rounded,
      primaryDanger: false,
      onPrimary: onPrimary,
      // The spinner never stops turning: with reduced motion the running
      // button is just disabled.
      primaryBusy: !_finished && !MotionScope.reducedOf(context),
    );
  }
}

/// The technical log of [run], redrawn whenever a line arrives. It keeps to
/// the newest line while the user is at the bottom and stays put after they
/// scroll up.
class _LiveLog extends StatefulWidget {
  const _LiveLog({required this.run, required this.empty, required this.style});

  final InstallRunController run;
  final String empty;
  final TextStyle style;

  @override
  State<_LiveLog> createState() => _LiveLogState();
}

class _LiveLogState extends State<_LiveLog> {
  final ScrollController _scroll = ScrollController();
  late int _revision;
  bool _follow = true;

  @override
  void initState() {
    super.initState();
    _revision = widget.run.logRevision;
    widget.run.addListener(_changed);
    _scroll.addListener(_scrolled);
    WidgetsBinding.instance.addPostFrameCallback((_) => _toEnd());
  }

  @override
  void dispose() {
    widget.run.removeListener(_changed);
    _scroll.dispose();
    super.dispose();
  }

  void _scrolled() {
    final position = _scroll.position;
    _follow = position.pixels >= position.maxScrollExtent - 24;
  }

  void _changed() {
    if (!mounted || widget.run.logRevision == _revision) return;
    setState(() => _revision = widget.run.logRevision);
    if (_follow) WidgetsBinding.instance.addPostFrameCallback((_) => _toEnd());
  }

  void _toEnd() {
    if (mounted && _scroll.hasClients) {
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    }
  }

  @override
  Widget build(BuildContext context) {
    final logs = widget.run.technicalLogs;
    if (logs.isEmpty) {
      return Text(widget.empty, style: const TextStyle(color: RoColors.muted));
    }
    return Scrollbar(
      controller: _scroll,
      child: SingleChildScrollView(
        key: const ValueKey('install-live-log'),
        controller: _scroll,
        child: SelectableText(
          logs.join('\n'),
          textDirection: TextDirection.ltr,
          style: widget.style,
        ),
      ),
    );
  }
}
