import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../models/gpt_disk_snapshot.dart';
import '../../services/helper_client.dart';
import '../../state/installer_state.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/manual_v2_draft.dart';
import '../flow/manual_v2_errors.dart';
import '../flow/manual_v2_flow.dart';
import '../flow/manual_v2_lines.dart';
import '../format.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';
import 'manual_v2_panel.dart';

/// The widest a confirmation dialog of this screen is drawn.
const double manualV2DialogMaxWidth = 560;

/// The smallest share of the ring a slice is drawn with, so a 16 MB partition
/// stays visible beside a 250 GB one, and the share of the selected slice.
const double manualV2RingMinShare = .022;
const double manualV2RingMinSelectedShare = .04;

/// The ring's slice values for [bytes]: real proportions, except that every
/// slice has at least [manualV2RingMinShare] of the ring ([selected]: at
/// least [manualV2RingMinSelectedShare]); the big slices give up the room.
List<double> manualV2RingShares(List<int> bytes, int selected) {
  final total = bytes.fold<int>(0, (a, b) => a + b);
  if (total <= 0) return [for (final _ in bytes) 1.0];
  final shares = [for (final b in bytes) b / total];
  double floor(int i) =>
      i == selected ? manualV2RingMinSelectedShare : manualV2RingMinShare;
  var smallSum = 0.0, bigSum = 0.0;
  for (var i = 0; i < shares.length; i++) {
    if (shares[i] < floor(i)) {
      smallSum += floor(i);
    } else {
      bigSum += shares[i];
    }
  }
  // Too many slivers to give each a minimum: keep the real proportions.
  if (smallSum == 0 || smallSum > .5 || bigSum <= 0) return shares;
  final scale = (1 - smallSum) / bigSum;
  return [
    for (var i = 0; i < shares.length; i++)
      shares[i] < floor(i) ? floor(i) : shares[i] * scale,
  ];
}

/// The colour a partition has on the ring and in the list, by its role.
Color manualV2Color(DraftPart p) {
  final fs = p.finalFs;
  return switch (p.mount) {
    '/' => RoColors.accent,
    '/home' => const Color(0xFF6EE7B7),
    '/boot' => RoColors.warn,
    'swap' => const Color(0xFFFF6FB1),
    '/boot/efi' => RoColors.accent2,
    final String _ => const Color(0xFF7AA2FF),
    null =>
      fs == 'swap'
          ? const Color(0xFFFF6FB1)
          : p.isEsp
          ? RoColors.accent2
          : fs == 'ntfs'
          ? RoColors.windows
          : fs == null || fs == 'none'
          ? const Color(0xFF6A6880)
          : const Color(0xFFC9C7D6),
  };
}

/// "Bölümleri sen seç" (v2): the partition list, the requirement box and the
/// ring. Prototype v3 is the design. The disk is read when the question opens
/// (the caller starts [ManualV2Flow.scan]); the edit sheet is
/// [showManualV2Panel].
class ManualV2QuestionView extends StatefulWidget {
  const ManualV2QuestionView({
    super.key,
    required this.flow,
    required this.state,
    required this.answers,
    required this.onContinue,
    required this.onBack,
    required this.busy,
    required this.error,
  });

  final DiskFlowController flow;
  final InstallerState state;
  final List<RehberAnswer> answers;

  /// Null while Devam is not possible.
  final VoidCallback? onContinue;
  final VoidCallback? onBack;
  final bool busy;

  /// The helper error of the scan or of the admission, if it failed.
  final HelperException? error;

  @override
  State<ManualV2QuestionView> createState() => _ManualV2QuestionViewState();
}

class _ManualV2QuestionViewState extends State<ManualV2QuestionView> {
  Object? _sel;
  String? _note;
  bool _homeShown = false;

  /// Phase 2a / F: the LUKS passphrase, typed twice. Their text goes only to
  /// the flow (requirements and the selection's zeroable buffer).
  final _pass = TextEditingController(), _pass2 = TextEditingController();
  bool _passShown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _manual.passphraseShown();
    });
  }

  @override
  void dispose() {
    _manual.forgetPassphraseText();
    _pass
      ..clear()
      ..dispose();
    _pass2
      ..clear()
      ..dispose();
    super.dispose();
  }

  /// The build context of each list row and of the disk header (to scroll
  /// them clear of the pinned toolbar).
  final _rowContexts = <Object, BuildContext>{};
  BuildContext? _headerContext;

  /// After this frame: scrolls the left region so the object of [context]
  /// is below the pinned toolbar and above the bottom edge. Flutter's own
  /// "scroll into view" (focus traversal) knows nothing of the toolbar.
  void _revealLater(BuildContext? Function() context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final c = context();
      if (c == null || !c.mounted) return;
      final ro = c.findRenderObject();
      final viewport = ro is RenderBox && ro.attached
          ? RenderAbstractViewport.maybeOf(ro)
          : null;
      final scrollable = Scrollable.maybeOf(c);
      if (viewport == null || scrollable == null) return;
      final position = scrollable.position;
      final top = viewport.getOffsetToReveal(ro!, 0).offset;
      final bottom = viewport.getOffsetToReveal(ro, 1).offset;
      final lo = (top - rehberPinnedBarHeight).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      final hi = bottom.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      var target = position.pixels;
      if (position.pixels > lo) {
        target = lo;
      } else if (position.pixels < hi) {
        target = hi > lo ? lo : hi;
      }
      if ((target - position.pixels).abs() > .5) {
        position.animateTo(
          target,
          duration: const Duration(milliseconds: 200),
          curve: RoMotion.out,
        );
      }
    });
  }

  ManualV2Flow get _manual => widget.flow.manualV2Flow;
  InstallerState get _s => widget.state;
  String _t(String key, [Map<String, String> params = const {}]) =>
      _s.t(key, params);
  bool get _rtl => Directionality.of(context) == TextDirection.rtl;

  /// Technical Latin text (paths, sizes, file systems) keeps its order in a
  /// right-to-left paragraph.
  String _ltr(String text) => isolateLtr(text, rtl: _rtl);

  /// A whole technical line (no words of the UI language) as one isolate.
  String _iso(String text) => _rtl ? '\u2066$text\u2069' : text;
  bool get _enabled =>
      !widget.flow.isConfirming && !widget.busy && !_manual.validating;

  Object _keyOf(DraftRow r) =>
      r.isFree ? 'free:${r.gap!.startSector}' : r.part!.id;

  DraftRow? _selected(List<DraftRow> rows) {
    for (final r in rows) {
      if (_keyOf(r) == _sel) return r;
    }
    return rows.isEmpty ? null : rows.first;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _maybeAskHome();
  }

  @override
  void didUpdateWidget(ManualV2QuestionView old) {
    super.didUpdateWidget(old);
    _maybeAskHome();
  }

  /// The old /home question, once per scan, after the frame that shows the
  /// list (never from build itself).
  void _maybeAskHome() {
    final offer = _manual.homeOffer;
    if (offer == null || _homeShown) return;
    _homeShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final current = _manual.homeOffer;
      final draft = _manual.draft;
      if (current == null || draft == null) {
        _homeShown = false;
        return;
      }
      final use = await _confirm(
        title: _t('m2_home_title'),
        body: _t('m2_home_body', {
          'part': manualV2PartName(_s.selectedDisk, current.number!),
          'fs': manualV2FsText(current.existingFs ?? ''),
          'size': manualV2SizeText(draft.bytesOf(current)),
        }),
        yes: _t('m2_home_yes'),
        no: _t('m2_home_no'),
        keyPrefix: 'm2-home',
      );
      if (!mounted) return;
      _manual.answerHome(use: use == true);
      if (use == true) _sel = current.id;
      _homeShown = false;
      setState(() => _note = use == true ? _t('m2_home_done') : null);
    });
  }

  Future<bool?> _confirm({
    required String title,
    required String body,
    required String yes,
    required String no,
    required String keyPrefix,
    bool danger = false,
  }) => showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      key: ValueKey('$keyPrefix-dialog'),
      constraints: const BoxConstraints(maxWidth: manualV2DialogMaxWidth),
      title: Text(title),
      content: SingleChildScrollView(child: Text(body)),
      actions: [
        TextButton(
          key: ValueKey('$keyPrefix-no'),
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(no),
        ),
        FilledButton(
          key: ValueKey('$keyPrefix-yes'),
          style: danger
              ? FilledButton.styleFrom(backgroundColor: RoColors.danger)
              : null,
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(yes),
        ),
      ],
    ),
  );

  Future<void> _rescan() async {
    setState(() => _note = null);
    await _manual.scan();
  }

  // ---- actions ----

  Future<void> _openPanel({FreeGap? gap, DraftPart? part}) async {
    final draft = _manual.draft;
    if (draft == null || !_enabled) return;
    final adding = gap != null;
    final scratch = adding ? draft.scratchNew(gap) : draft.scratchOf(part!);
    final disk = _s.selectedDisk;
    final saved = await showManualV2Panel(
      context,
      state: _s,
      draft: draft,
      scratch: scratch,
      adding: adding,
      title: _t(adding ? 'm2_panel_add' : 'm2_panel_edit'),
      subtitle: adding
          ? _t('m2_panel_in_free', {
              'size': manualV2SizeText(gap.sizeBytes(draft.sector)),
            })
          : '${part!.isNew ? _t('m2_row_new') : manualV2PartName(disk, part.number!)} · ${manualV2SizeText(draft.bytesOf(part))}',
    );
    if (!mounted || saved == null || _manual.draft != draft) return;
    final made = draft.commit(saved);
    _manual.edited();
    setState(() {
      _note = null;
      if (made != null) _sel = made.id;
    });
  }

  void _delete(DraftPart p) {
    final draft = _manual.draft;
    if (draft == null || !_enabled) return;
    final wasNew = p.isNew;
    final index = draft.rows.indexWhere((r) => r.part == p);
    if (!draft.delete(p)) return;
    _manual.edited();
    final rows = draft.rows;
    setState(() {
      // The space it frees becomes the selection.
      final freed = rows.where((r) => r.isFree).toList();
      _sel = freed.isEmpty
          ? null
          : _keyOf(
              freed.firstWhere(
                (r) => wasNew
                    ? r.gap!.startSector <= p.startSector &&
                          r.gap!.endSector >= p.endSector
                    : r.gap!.deleted.contains(p),
                orElse: () => rows[index.clamp(0, rows.length - 1)],
              ),
            );
      _note = _t(wasNew ? 'm2_note_removed' : 'm2_note_marked');
    });
  }

  void _undo(DraftPart p) {
    final draft = _manual.draft;
    if (draft == null || !_enabled) return;
    draft.undoDelete(p);
    _manual.edited();
    setState(() {
      _sel = p.id;
      _note = null;
    });
  }

  Future<void> _reset() async {
    if (!_enabled || _manual.draft == null) return;
    final yes = await _confirm(
      title: _t('m2_reset_title'),
      body: _t('m2_reset_body'),
      yes: _t('m2_reset_yes'),
      no: _t('m2_cancel'),
      keyPrefix: 'm2-reset',
    );
    if (!mounted || yes != true) return;
    _manual.resetDraft();
    setState(() {
      _sel = null;
      _note = _t('m2_note_reset');
    });
  }

  Future<void> _wipe() async {
    final draft = _manual.draft;
    if (!_enabled || draft == null) return;
    final yes = await _confirm(
      title: _t('m2_wipe_title'),
      body: _t('m2_wipe_body', {'disk': _s.selectedDisk}),
      yes: _t('m2_wipe_yes'),
      no: _t('m2_cancel'),
      keyPrefix: 'm2-wipe',
      danger: true,
    );
    if (!mounted || yes != true) return;
    _manual.wipe();
    setState(() {
      _sel = null;
      _note = _t('m2_note_wiped');
    });
  }

  void _fill() {
    if (!_enabled || _manual.draft == null) return;
    final result = _manual.fill();
    setState(() {
      _sel = null;
      _note = result == FillResult.filled
          ? _t(_manual.espTooFull ? 'm2_note_filled_new_esp' : 'm2_note_filled')
          : _t('m2_note_nospace');
    });
  }

  // ---- drawing ----

  String _sizeOf(ManualV2Draft d, DraftPart p) =>
      manualV2SizeText(d.bytesOf(p));

  String _nameOf(ManualV2Draft d, DraftPart p) =>
      p.isNew ? _t('m2_row_new') : manualV2PartName(_s.selectedDisk, p.number!);

  /// The state badge of a partition and whether it is a risky one.
  (String, Color)? _badge(ManualV2Draft d, DraftPart p) {
    if (p.isNew) return (_t('m2_badge_new'), RoColors.accent2);
    if (p.format) return (_t('m2_badge_format'), RoColors.danger);
    if (d.isShrunk(p)) {
      return (
        _t('m2_badge_shrink', {
          'from': manualV2SizeText(
            (p.endSector - p.startSector + 1) * d.sector,
          ),
          'to': manualV2SizeText(d.bytesOf(p)),
        }),
        RoColors.danger,
      );
    }
    if (d.isGrown(p)) {
      return (
        _t('m2_badge_grow', {
          'from': manualV2SizeText(
            (p.endSector - p.startSector + 1) * d.sector,
          ),
          'to': manualV2SizeText(d.bytesOf(p)),
        }),
        RoColors.warn,
      );
    }
    if (p.mount != null) return (_t('m2_badge_keep'), RoColors.ok);
    if (p.protected) return (_t('m2_badge_locked'), RoColors.muted);
    return (_t('m2_badge_asis'), RoColors.muted);
  }

  Widget _chip(String text, {Color color = RoColors.muted, Key? key}) =>
      Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .14),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          _ltr(text),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      );

  Widget _row(ManualV2Draft d, DraftRow row, bool selected) {
    final Color swatch;
    final List<Widget> top;
    final List<Widget> bottom;
    final Key key;
    if (row.isFree) {
      final gap = row.gap!;
      key = ValueKey('m2-free-${gap.startSector}');
      swatch = const Color(0xFF2B2A37);
      top = [
        Expanded(
          child: Text(
            _t('m2_row_free'),
            style: const TextStyle(
              fontSize: 14,
              fontStyle: FontStyle.italic,
              color: RoColors.muted,
            ),
          ),
        ),
        Text(
          _ltr(manualV2SizeText(gap.sizeBytes(d.sector))),
          style: const TextStyle(fontSize: 13.5, color: RoColors.muted),
        ),
      ];
      bottom = [
        for (final p in gap.deleted)
          Row(
            children: [
              Expanded(
                child: Text(
                  _ltr(
                    _t('m2_row_will_delete', {
                      'part': _nameOf(d, p),
                      'name': sanitizeDiskText(p.name),
                      'size': manualV2SizeText(
                        (p.endSector - p.startSector + 1) * d.sector,
                      ),
                    }),
                  ),
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: RoColors.danger,
                  ),
                ),
              ),
              TextButton(
                key: ValueKey('m2-undo-${p.id}'),
                onPressed: _enabled ? () => _undo(p) : null,
                child: Text(_t('m2_undo')),
              ),
            ],
          ),
        if (gap.deleted.isEmpty)
          Text(
            _t('m2_row_unused'),
            style: const TextStyle(fontSize: 12.5, color: RoColors.disabled),
          ),
      ];
    } else {
      final p = row.part!;
      key = ValueKey('m2-row-${p.id}');
      swatch = manualV2Color(p);
      final label = sanitizeDiskText(p.name);
      final badge = _badge(d, p);
      top = [
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: p.isNew ? _nameOf(d, p) : _iso(_nameOf(d, p)),
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: RoColors.text,
                  ),
                ),
                if (label.isNotEmpty)
                  TextSpan(
                    text: '  “\u2068$label\u2069”',
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: RoColors.disabled,
                    ),
                  ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (badge != null) _chip(badge.$1, color: badge.$2),
      ];
      final fs = p.finalFs;
      final parts = [
        p.mount == null ? '—' : (p.mount == 'swap' ? 'swap' : p.mount!),
        fs == null || fs == 'none' ? '—' : manualV2FsText(fs),
        if (p.format && !p.isNew && p.existingFs != null)
          '← ${manualV2FsText(p.existingFs!)}',
        _sizeOf(d, p),
        if (p.flags.isNotEmpty && p.formatted) p.flags.join(' '),
      ];
      bottom = [
        Text(
          _iso(parts.join(' · ')),
          style: const TextStyle(fontSize: 12.5, color: RoColors.muted),
        ),
        if (p.lockKey != null)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              _t(p.lockKey!),
              key: ValueKey('m2-lock-${p.id}'),
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: RoColors.muted,
              ),
            ),
          ),
      ];
    }
    final rowKey = _keyOf(row);
    return Semantics(
      container: true,
      selected: selected,
      button: true,
      child: Focus(
        onKeyEvent: (_, event) => _rowKey(event),
        onFocusChange: (has) {
          if (has) _revealLater(() => _rowContexts[rowKey]);
        },
        child: Builder(
          builder: (context) {
            _rowContexts[rowKey] = context;
            return GestureDetector(
              key: key,
              behavior: HitTestBehavior.opaque,
              onTap: () {
                Focus.of(context).requestFocus();
                setState(() => _sel = rowKey);
              },
              child: Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
                decoration: BoxDecoration(
                  color: selected ? RoColors.raised : RoColors.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: selected ? RoColors.accent : Colors.transparent,
                    width: 1.5,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      margin: const EdgeInsets.only(top: 3),
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        color: row.isFree && row.gap!.deleted.isNotEmpty
                            ? RoColors.danger.withValues(alpha: .5)
                            : swatch,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              ...top.map(
                                (w) => w is Expanded
                                    ? w
                                    : Padding(
                                        padding:
                                            const EdgeInsetsDirectional.only(
                                              start: 8,
                                            ),
                                        child: w,
                                      ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          ...bottom,
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// Keys on a focused row (prototype): arrows move, Enter edits, Delete
  /// marks for deletion.
  KeyEventResult _rowKey(KeyEvent event) {
    final d = _manual.draft;
    if (event is! KeyDownEvent || d == null || !_enabled) {
      return KeyEventResult.ignored;
    }
    final rows = d.rows;
    final sel = _selected(rows);
    if (sel == null) return KeyEventResult.ignored;
    final i = rows.indexOf(sel);
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowDown && i < rows.length - 1) {
      final next = _keyOf(rows[i + 1]);
      setState(() => _sel = next);
      _revealLater(() => _rowContexts[next]);
    } else if (k == LogicalKeyboardKey.arrowUp && i > 0) {
      final next = _keyOf(rows[i - 1]);
      setState(() => _sel = next);
      _revealLater(() => _rowContexts[next]);
    } else if (k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter) {
      if (sel.isFree) {
        _openPanel(gap: sel.gap);
      } else {
        _openPanel(part: sel.part);
      }
    } else if (k == LogicalKeyboardKey.delete ||
        k == LogicalKeyboardKey.backspace) {
      final part = sel.part;
      if (part != null && (part.isNew || !part.protected)) _delete(part);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget _toolbar(ManualV2Draft d, DraftRow? sel) {
    final part = sel?.part;
    final canAdd =
        _enabled && sel != null && sel.isFree && d.gapMiB(sel.gap!).$2 >= 1;
    final canEdit = _enabled && part != null;
    final canDelete =
        _enabled && part != null && (part.isNew || !part.protected);
    Widget button(String k, IconData icon, String label, VoidCallback? on) =>
        OutlinedButton.icon(
          key: ValueKey(k),
          onPressed: on,
          icon: Icon(icon, size: 17),
          label: Text(label),
          style: OutlinedButton.styleFrom(
            foregroundColor: RoColors.text,
            disabledForegroundColor: RoColors.disabled,
            side: BorderSide.none,
            backgroundColor: RoColors.surface,
            visualDensity: VisualDensity.compact,
          ),
        );
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        button(
          'm2-add',
          Icons.add_box_outlined,
          _t('m2_add'),
          canAdd ? () => _openPanel(gap: sel.gap) : null,
        ),
        button(
          'm2-edit',
          Icons.edit_outlined,
          _t('m2_edit'),
          canEdit ? () => _openPanel(part: part) : null,
        ),
        button(
          'm2-delete',
          Icons.delete_outline_rounded,
          _t('m2_delete'),
          canDelete ? () => _delete(part) : null,
        ),
        button(
          'm2-reset',
          Icons.undo_rounded,
          _t('m2_reset'),
          _enabled && d.dirty ? _reset : null,
        ),
        button(
          'm2-fill',
          Icons.auto_fix_high_rounded,
          _t('m2_fill'),
          _enabled ? _fill : null,
        ),
      ],
    );
  }

  Widget _diskHeader(ManualV2Draft d) {
    final snap = d.snapshot;
    final table = snap is GptDiskSnapshot ? 'GPT' : _t('m2_no_table');
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: RoColors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          const Icon(Icons.storage_rounded, color: RoColors.accentSoft),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _iso('${_s.selectedDisk} · ${formatGb(d.diskBytes)} · $table'),
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          ),
          if (!d.tableForced)
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: (has) {
                if (has) _revealLater(() => _headerContext);
              },
              child: Builder(
                builder: (context) {
                  _headerContext = context;
                  return OutlinedButton(
                    key: const ValueKey('m2-wipe'),
                    onPressed: _enabled ? _wipe : null,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: RoColors.text,
                      disabledForegroundColor: RoColors.disabled,
                      side: BorderSide.none,
                      backgroundColor: RoColors.raised,
                      visualDensity: VisualDensity.compact,
                    ),
                    child: Text(_t('m2_wipe')),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _banner(String text, {required Color color, required Key key}) =>
      Container(
        key: key,
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .1),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          _ltr(text),
          style: TextStyle(fontSize: 13.5, height: 1.4, color: color),
        ),
      );

  String _reqText(Req r, {bool detail = false}) {
    final params = <String, String>{...r.params};
    final bytes = int.tryParse(r.params['bytes'] ?? '');
    if (bytes != null) params['size'] = manualV2SizeText(bytes);
    if (params['fs'] != null) params['fs'] = manualV2FsText(params['fs']!);
    if (r.key == 'm2_req_build_err') {
      final group = switch (params['code']) {
        'mount_point' || 'mount_fs' => 'mount',
        'label' || 'gpt_name' => 'label',
        'mount_options' => 'options',
        _ => 'generic',
      };
      return detail ? _t('m2_build_$group') : _t(r.key);
    }
    return _t(detail ? '${r.key}_d' : r.key, params);
  }

  Widget _requirements(List<Req> items) {
    final errs = items.where((r) => r.level == ReqLevel.err).length;
    final warns = items.where((r) => r.level == ReqLevel.warn).length;
    const marks = {
      ReqLevel.ok: ('✓', RoColors.ok),
      ReqLevel.warn: ('⚠', RoColors.warn),
      ReqLevel.err: ('✕', RoColors.danger),
      ReqLevel.idle: ('·', RoColors.disabled),
    };
    return Container(
      key: const ValueKey('m2-requirements'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      decoration: BoxDecoration(
        color: RoColors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                _t('m2_req_title'),
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (errs > 0)
                _chip(
                  _t('m2_req_errs', {'n': '$errs'}),
                  color: RoColors.danger,
                  key: const ValueKey('m2-req-errs'),
                ),
              if (warns > 0)
                _chip(
                  _t('m2_req_warns', {'n': '$warns'}),
                  color: RoColors.warn,
                  key: const ValueKey('m2-req-warns'),
                ),
              if (errs == 0 && warns == 0)
                _chip(_t('m2_req_allok'), color: RoColors.ok),
            ],
          ),
          const SizedBox(height: 6),
          for (final r in items)
            Padding(
              key: ValueKey('m2-req-${r.key}'),
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 22,
                    height: 22,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: marks[r.level]!.$2.withValues(alpha: .16),
                      shape: BoxShape.circle,
                    ),
                    child: Text(
                      marks[r.level]!.$1,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: marks[r.level]!.$2,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _ltr(_reqText(r)),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: r.level == ReqLevel.idle
                                ? FontWeight.w500
                                : FontWeight.w600,
                            height: 1.35,
                            color: r.level == ReqLevel.idle
                                ? RoColors.disabled
                                : RoColors.text,
                          ),
                        ),
                        if (r.level == ReqLevel.err || r.level == ReqLevel.warn)
                          Text(
                            _ltr(_reqText(r, detail: true)),
                            style: TextStyle(
                              fontSize: 13,
                              height: 1.4,
                              color: r.level == ReqLevel.err
                                  ? const Color(0xFFFFB2A8)
                                  : const Color(0xFFF0CFAE),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// What the left region shows under the list: the scan's progress, or the
  /// way to scan again. (What stops Devam is in the action bar: [_statusBar].)
  Widget _status() {
    if (_manual.loading) {
      return Row(
        children: [
          const SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              _t('disk_free_space_loading'),
              style: const TextStyle(fontSize: 14, color: RoColors.muted),
            ),
          ),
        ],
      );
    }
    if (_manual.draft != null) return const SizedBox.shrink();
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        key: const ValueKey('m2-rescan'),
        onPressed: _enabled ? _rescan : null,
        icon: const Icon(Icons.refresh_rounded, size: 18),
        label: Text(_t('disk_free_space_probe')),
        style: TextButton.styleFrom(
          foregroundColor: RoColors.accentSoft,
          visualDensity: VisualDensity.compact,
        ),
      ),
    );
  }

  /// The reason Devam is not (or no longer) possible, pinned in the action
  /// bar next to Devam: the admission's refusal, or the first blocking
  /// requirement with its explanation. A live region, so it is announced as
  /// it appears. Null when nothing stops Devam.
  Widget? _statusBar() {
    if (_manual.loading) return null;
    final error = widget.error;
    Widget? child;
    if (_manual.validating) {
      child = Text(
        _t('m2_validating'),
        key: const ValueKey('m2-validating'),
        style: const TextStyle(fontSize: 14, color: RoColors.accentSoft),
      );
    } else if (error != null) {
      child = Text(
        _ltr(
          manualV2ErrorText(
            _s,
            error,
            kept: _manual.draft?.keptMountedNumbers ?? const {},
          ),
        ),
        key: const ValueKey('m2-error'),
        maxLines: 4,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          fontSize: 13.5,
          height: 1.3,
          color: RoColors.danger,
        ),
      );
    } else if (_manual.draft != null) {
      final blocking = [
        for (final r in _manual.requirements)
          if (r.level == ReqLevel.err) r,
      ];
      if (blocking.isNotEmpty) {
        final first = blocking.first;
        final more = blocking.length > 1
            ? '  (${_ltr(_t('m2_req_errs', {'n': '${blocking.length}'}))})'
            : '';
        child = Row(
          key: const ValueKey('m2-block-reason'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 20,
              height: 20,
              margin: const EdgeInsetsDirectional.only(end: 8, top: 1),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: RoColors.danger.withValues(alpha: .16),
                shape: BoxShape.circle,
              ),
              child: const Text(
                '✕',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: RoColors.danger,
                ),
              ),
            ),
            Flexible(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: _ltr(_reqText(first)),
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: RoColors.text,
                      ),
                    ),
                    if (more.isNotEmpty)
                      TextSpan(
                        text: more,
                        style: const TextStyle(color: RoColors.danger),
                      ),
                    TextSpan(
                      text: '\n${_ltr(_reqText(first, detail: true))}',
                      style: const TextStyle(color: Color(0xFFFFB2A8)),
                    ),
                  ],
                ),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, height: 1.25),
              ),
            ),
          ],
        );
      }
    }
    if (child == null) return null;
    return Semantics(
      container: true,
      liveRegion: true,
      child: KeyedSubtree(key: const ValueKey('m2-status'), child: child),
    );
  }

  /// Everything above the toolbar: the storage banner, the disk and its
  /// banners (or, with no table read, the scan's progress).
  Widget _bodyTop(ManualV2Draft? d) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_s.unsupportedStorageBlockers.isNotEmpty)
          _banner(
            _t('m2_storage_warn'),
            color: RoColors.warn,
            key: const ValueKey('m2-storage-warn'),
          ),
        if (d != null) ...[
          _diskHeader(d),
          if (d.wiped)
            _banner(
              _t('m2_wiped_banner'),
              color: RoColors.danger,
              key: const ValueKey('m2-wiped-banner'),
            ),
          if (d.tableForced)
            _banner(
              _t(
                (d.snapshot is OtherDiskSnapshot &&
                        (d.snapshot as OtherDiskSnapshot).blank)
                    ? 'm2_forced_blank'
                    : 'm2_forced_other',
              ),
              color: RoColors.warn,
              key: const ValueKey('m2-forced-banner'),
            ),
          const SizedBox(height: 4),
        ] else
          _status(),
      ],
    );
  }

  /// The note, the partition list and the requirement box.
  Widget _bodyAfter(ManualV2Draft d, DraftRow? sel, List<DraftRow> rows) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_note != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _note!,
              key: const ValueKey('m2-note'),
              style: const TextStyle(fontSize: 13, color: RoColors.accentSoft),
            ),
          ),
        for (final row in rows) _row(d, row, identical(row, sel)),
        const SizedBox(height: 6),
        _requirements(_manual.requirements),
        if (d.encryptedMounts.isNotEmpty) _passphrase(),
        const SizedBox(height: 10),
        _status(),
      ],
    );
  }

  /// Phase 2a / F: one passphrase for every encrypted partition, asked at
  /// every start. Never logged, never in the plan or the Summary.
  Widget _passphrase() {
    InputDecoration field(String label) => InputDecoration(
      labelText: _t(label),
      isDense: true,
      border: const OutlineInputBorder(),
    );
    void changed(String _) => _manual.setPassphrase(_pass.text, _pass2.text);
    return Container(
      key: const ValueKey('m2-luks'),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: RoColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: RoColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _t('m2_luks_title'),
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('m2-luks-pass'),
            controller: _pass,
            obscureText: !_passShown,
            autocorrect: false,
            enableSuggestions: false,
            enabled: _enabled,
            decoration: field('m2_luks_pass'),
            onChanged: changed,
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('m2-luks-pass2'),
            controller: _pass2,
            obscureText: !_passShown,
            autocorrect: false,
            enableSuggestions: false,
            enabled: _enabled,
            decoration: field('m2_luks_pass2'),
            onChanged: changed,
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const ValueKey('m2-luks-show'),
              onPressed: () => setState(() => _passShown = !_passShown),
              child: Text(_t(_passShown ? 'm2_luks_hide' : 'm2_luks_show')),
            ),
          ),
          Text(
            _t('m2_luks_layout'),
            key: const ValueKey('m2-luks-layout'),
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: RoColors.warn,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _t('m2_luks_note'),
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: RoColors.muted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _ring(ManualV2Draft? d, List<DraftRow> rows, DraftRow? sel) {
    if (d == null || rows.isEmpty) {
      return const RoRing(
        diameter: 420,
        segments: [RingSegment(1, RoColors.surface)],
      );
    }
    final shares = manualV2RingShares([
      for (final row in rows)
        row.isFree ? row.gap!.sizeBytes(d.sector) : d.bytesOf(row.part!),
    ], rows.indexWhere((r) => identical(r, sel)));
    final segments = <RingSegment>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final selected = identical(row, sel);
      final color = row.isFree
          ? (row.gap!.deleted.isNotEmpty
                ? RoColors.danger.withValues(alpha: .5)
                : const Color(0xFF2B2A37))
          : manualV2Color(row.part!);
      segments.add(
        RingSegment(
          shares[i],
          color,
          emphasized: selected,
          hatched: row.isFree && row.gap!.deleted.isNotEmpty,
        ),
      );
    }
    String name = '', caption = '';
    int bytes = 0;
    if (sel != null) {
      if (sel.isFree) {
        name = _t('m2_row_free');
        bytes = sel.gap!.sizeBytes(d.sector);
        caption = sel.gap!.deleted.isNotEmpty
            ? _t('m2_ring_deleted')
            : _t('m2_row_unused');
      } else {
        final p = sel.part!;
        name = p.mount == '/'
            ? _t('m2_mount_root')
            : (p.mount ?? _nameOf(d, p));
        bytes = d.bytesOf(p);
        caption = _badge(d, p)?.$1 ?? '';
      }
    }
    return RoRing(
      diameter: 420,
      segments: segments,
      onSegmentTap: (i) {
        if (i < 0 || i >= rows.length) return;
        final next = _keyOf(rows[i]);
        setState(() => _sel = next);
        _revealLater(() => _rowContexts[next]);
      },
      center: ringCenter(
        _ltr(manualV2SizeText(bytes)),
        '${_ltr(name)}\n${_ltr(caption)}',
        // "Shrinks: 100 GB → 80.0 GB" may need a second line.
        captionLines: 3,
      ),
    );
  }

  Widget _under(ManualV2Draft? d) {
    final risks = <String>[];
    if (d != null) {
      final dels = d.parts.where((p) => !p.isNew && p.deleted).length;
      final fmts = d.parts
          .where((p) => !p.isNew && !p.deleted && p.format)
          .length;
      final shr = d.parts.where(d.isShrunk).length;
      final grw = d.parts.where(d.isGrown).length;
      if (d.wiped) risks.add(_t('m2_risk_wipe'));
      if (dels > 0) risks.add(_t('m2_risk_delete', {'n': '$dels'}));
      if (fmts > 0) risks.add(_t('m2_risk_format', {'n': '$fmts'}));
      if (shr > 0) risks.add(_t('m2_risk_shrink', {'n': '$shr'}));
      if (grw > 0) risks.add(_t('m2_risk_grow', {'n': '$grw'}));
    }
    return underRingBlock(
      width: 440,
      children: [
        if (risks.isNotEmpty)
          Container(
            key: const ValueKey('m2-risk'),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFFFF9A5C).withValues(alpha: .1),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              '${_t('m2_risk_title')} ${risks.join(', ')}. ${_t('m2_risk_tail')}',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13,
                height: 1.4,
                color: Color(0xFFFFB98A),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            _t('ring_hint_tap'),
            key: const ValueKey('ring-hint'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 13,
              height: 1.35,
              color: RoColors.muted,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final d = _manual.draft;
    final rows = d?.rows ?? const <DraftRow>[];
    final sel = _selected(rows);
    return RehberScaffold(
      answers: widget.answers,
      title: _t('manual_q_title'),
      body: _bodyTop(d),
      pinned: d == null ? null : _toolbar(d, sel),
      afterPinned: d == null ? null : _bodyAfter(d, sel, rows),
      status: _statusBar(),
      ring: _ring(d, rows, sel),
      underRing: _under(d),
      underRingHeight: 200,
      underRingWidth: 440,
      compactBelow: 700,
      backLabel: _t('rehber_back'),
      onBack: widget.onBack,
      primaryLabel: _t('rehber_continue'),
      onPrimary: widget.flow.canContinue && !_manual.validating
          ? widget.onContinue
          : null,
      primaryBusy: widget.busy || _manual.validating,
    );
  }
}
