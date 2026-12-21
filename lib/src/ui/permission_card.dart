/// Approvals (B6). A permission decision cannot change what executes: the
/// displayed `input` is read-only, answers travel as option indices
/// (`answers: [[i]]`), never a rebuilt tool-input document, and the server
/// reconstructs the input itself. A request answered on the desktop first
/// (`permission_closed` / `stale_request`) dismisses without an error —
/// losing that race is normal.
///
/// Every question ends with a "Type your own answer" row when the server
/// takes one (protocol 1.13 `typed_answers`), as the desktop overlay does:
/// on a single-choice question it replaces the options, on a multi-choice
/// one it joins them. The text travels as `typed_answers`, one per question.
///
/// A plain request offers every answer the desktop overlay does, labelled
/// with its key: `y` Allow, `n` Deny, `a` Allow for session, `A` all tools of
/// the MCP server, `p` Allow all until the next prompt (protocol 1.6
/// `grants`); those keys also work from a hardware keyboard.
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../protocol/protocol.dart';
import '../state/controller.dart';
import 'feedback.dart';
import 'theme.dart';

class PermissionCard extends StatefulWidget {
  final RemoteController controller;
  final PermissionRequest request;

  const PermissionCard({
    super.key,
    required this.controller,
    required this.request,
  });

  @override
  State<PermissionCard> createState() => _PermissionCardState();
}

class _PermissionCardState extends State<PermissionCard>
    with AutomaticKeepAliveClientMixin {
  late List<Set<int>> _selections;

  /// Per question: the "type your own answer" row is chosen, and its text.
  late List<bool> _typedOn;
  List<TextEditingController> _typed = const [];

  // The card is a row of the chat's message list; scrolling up to read the
  // explanation or an earlier question must not drop the picked answers.
  @override
  bool get wantKeepAlive => true;
  bool _sending = false;
  bool _showDenyNote = false;
  final _denyNote = TextEditingController();

  @override
  void didUpdateWidget(PermissionCard old) {
    super.didUpdateWidget(old);
    if (old.request.requestId != widget.request.requestId) {
      _initSelections();
      _sending = false;
      _showDenyNote = false;
      _denyNote.clear();
    }
  }

  void _initSelections() {
    final questions = widget.request.ask?.questions ?? <AskQuestion>[];
    _selections = [for (final _ in questions) <int>{}];
    _typedOn = [for (final _ in questions) false];
    for (final controller in _typed) {
      controller.dispose();
    }
    _typed = [for (final _ in questions) TextEditingController()];
  }

  Ask? get _ask => widget.request.ask;

  bool get _offersTypedAnswers => widget.controller.supportsTypedAnswers;

  /// The typed answer of question [q], when it is chosen and not blank.
  String? _typedAnswer(int q) {
    if (!_offersTypedAnswers || !_typedOn[q]) return null;
    final text = _typed[q].text.trim();
    return text.isEmpty ? null : text;
  }

  /// Every question answered as the desktop requires: exactly one answer on
  /// a single-choice question, at least one on a multi-choice one — a typed
  /// answer counting as one.
  bool get _answersComplete {
    final ask = _ask;
    if (ask == null) return true;
    for (var i = 0; i < ask.questions.length; i++) {
      final count = _selections[i].length + (_typedAnswer(i) == null ? 0 : 1);
      if (ask.questions[i].multiSelect ? count == 0 : count != 1) return false;
    }
    return true;
  }

  void _pickOption(int q, int option) {
    setState(() {
      final selection = _selections[q];
      if (_ask!.questions[q].multiSelect) {
        selection.contains(option)
            ? selection.remove(option)
            : selection.add(option);
      } else {
        selection
          ..clear()
          ..add(option);
        _typedOn[q] = false;
      }
    });
  }

  void _chooseTyped(int q, bool on) {
    setState(() {
      _typedOn[q] = on;
      if (on && !_ask!.questions[q].multiSelect) _selections[q].clear();
    });
  }

  /// `typed_answers` for the wire: one entry per question, or null when no
  /// question has one (the frame then reads as before 1.13).
  List<String>? get _typedAnswersToSend {
    final ask = _ask;
    if (ask == null) return null;
    final typed = [
      for (var i = 0; i < ask.questions.length; i++) _typedAnswer(i) ?? '',
    ];
    return typed.any((text) => text.isNotEmpty) ? typed : null;
  }

  /// Standing answers offered beside Allow / Deny, in the desktop overlay's
  /// order. A 1.6 server lists them per request (`grants`) and the card shows
  /// exactly those; a 1.4/1.5 server only knows `mcp_server_turn`, offered
  /// when the request names its `mcp_server`. Never on a question.
  List<PermissionGrant> get _grants {
    if (_ask != null) return const [];
    final controller = widget.controller;
    if (controller.supportsPermissionGrants) return widget.request.grants;
    if (controller.supportsPermissionTurnGrant &&
        widget.request.mcpServer != null) {
      return const [PermissionGrant.mcpServerTurn];
    }
    return const [];
  }

  /// MCP server named by the server-wide grants: the request's `mcp_server`,
  /// else the `<server>` of an `mcp__<server>__<tool>` name.
  String get _server {
    if (widget.request.mcpServer case final server?) return server;
    final parts = widget.request.toolName.split('__');
    return parts.length >= 3 && parts.first == 'mcp' ? parts[1] : 'MCP';
  }

  /// Hardware keyboard: the desktop overlay's keys (y / n / a / A / p) work
  /// while no text field has focus. Unoffered keys do nothing, as there.
  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || _sending || _ask != null) return false;
    final focused = FocusManager.instance.primaryFocus?.context?.widget;
    if (focused is EditableText) return false;
    final grants = _grants;
    switch (event.character) {
      case 'y' || 'Y':
        _decide(true);
      case 'n' || 'N':
        _decide(false);
      case final key? when _grantFor(key, grants) != null:
        _decide(true, grant: _grantFor(key, grants));
      default:
        return false;
    }
    return true;
  }

  static PermissionGrant? _grantFor(String key, List<PermissionGrant> offered) {
    for (final grant in offered) {
      if (_grantKey(grant) == key) return grant;
    }
    return null;
  }

  /// The desktop key for [grant]; `mcp_server_turn` has none there.
  static String? _grantKey(PermissionGrant grant) => switch (grant) {
        PermissionGrant.toolSession => 'a',
        PermissionGrant.mcpServerSession => 'A',
        PermissionGrant.mcpServerTurn => null,
        PermissionGrant.turnAll => 'p',
      };

  (String, String) _grantText(PermissionGrant grant) => switch (grant) {
        PermissionGrant.toolSession => (
            'Allow for session',
            '${widget.request.toolName} stops asking in this conversation',
          ),
        PermissionGrant.mcpServerSession => (
            'All $_server tools',
            'Every $_server tool stops asking in this conversation',
          ),
        PermissionGrant.mcpServerTurn => (
            'All $_server tools (this prompt)',
            'Every $_server tool, until your next prompt',
          ),
        PermissionGrant.turnAll => (
            'Allow all (this prompt)',
            'Every request until your next prompt — shell commands '
                'included; questions and network asks still ask',
          ),
      };

  @override
  void initState() {
    super.initState();
    _initSelections();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  Future<void> _decide(bool allow, {PermissionGrant? grant}) async {
    setState(() => _sending = true);
    final ask = _ask;
    final outcome = await widget.controller.permissionDecision(
      widget.request.requestId,
      allow: allow,
      answers: allow && ask != null
          ? [for (final s in _selections) (s.toList()..sort())]
          : null,
      typedAnswers: allow ? _typedAnswersToSend : null,
      message: !allow && _denyNote.text.trim().isNotEmpty
          ? _denyNote.text.trim()
          : null,
      grant: grant,
    );
    if (mounted) {
      setState(() => _sending = false);
      // stale_request maps to silence: the desktop answered first and the
      // card is dismissed by the permission_closed already in our state.
      showOutcome(context, outcome);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final request = widget.request;
    final scheme = Theme.of(context).colorScheme;
    // No scroll view of its own: the chat's message list scrolls the card
    // together with the reply that led to it.
    return Material(
      color: scheme.surfaceContainerHighest,
      child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.gpp_maybe_outlined,
                      size: 18, color: scheme.tertiary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      request.toolName,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(request.description),
              if (_ask == null) ...[
                const SizedBox(height: 8),
                _InputPreview(input: request.input),
              ],
              if (_ask != null)
                for (var i = 0; i < _ask!.questions.length; i++)
                  _QuestionCard(
                    question: _ask!.questions[i],
                    selection: _selections[i],
                    onOption: (option) => _pickOption(i, option),
                    typed: _offersTypedAnswers
                        ? _TypedAnswerTile(
                            key: ValueKey('typed-answer-$i'),
                            controller: _typed[i],
                            selected: _typedOn[i],
                            multiSelect: _ask!.questions[i].multiSelect,
                            onChosen: (on) => _chooseTyped(i, on),
                            onEdited: () => setState(() {}),
                          )
                        : null,
                  ),
              if (_showDenyNote)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: TextField(
                    controller: _denyNote,
                    decoration: const InputDecoration(
                      labelText: 'Why not? (sent to the agent)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              // The desktop overlay's standing answers, in its order.
              for (final grant in _grants) ...[
                const SizedBox(height: 8),
                _GrantButton(
                  key: ValueKey('grant-${grant.wire}'),
                  keyLabel: _grantKey(grant),
                  title: _grantText(grant).$1,
                  subtitle: _grantText(grant).$2,
                  onPressed:
                      _sending ? null : () => _decide(true, grant: grant),
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: [
                  TextButton(
                    onPressed: _sending
                        ? null
                        : () {
                            if (_showDenyNote || _ask != null) {
                              _decide(false);
                            } else {
                              setState(() => _showDenyNote = true);
                            }
                          },
                    child: _Keyed(
                      keyLabel: 'n',
                      text: _showDenyNote ? 'Deny' : 'Deny…',
                    ),
                  ),
                  if (_showDenyNote)
                    TextButton(
                      onPressed:
                          _sending ? null : () => _decide(false),
                      child: const Text('Deny without note'),
                    ),
                  const Spacer(),
                  FilledButton(
                    onPressed: _sending || !_answersComplete
                        ? null
                        : () => _decide(true),
                    child: _ask == null
                        ? const _Keyed(keyLabel: 'y', text: 'Allow')
                        : const Text('Answer'),
                  ),
                ],
              ),
            ],
          ),
      ),
    );
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _denyNote.dispose();
    for (final controller in _typed) {
      controller.dispose();
    }
    super.dispose();
  }
}

/// A desktop key shown as a small badge, as the TUI's `[p]` hints.
class _KeyBadge extends StatelessWidget {
  final String label;

  const _KeyBadge(this.label);

  @override
  Widget build(BuildContext context) {
    final color = DefaultTextStyle.of(context).style.color ?? Colors.white70;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: const TextStyle(fontFamily: codeFontFamily, fontSize: 11),
      ),
    );
  }
}

/// Button content: the desktop key badge, then [text].
class _Keyed extends StatelessWidget {
  final String keyLabel;
  final String text;

  const _Keyed({required this.keyLabel, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _KeyBadge(keyLabel),
        const SizedBox(width: 6),
        Text(text),
      ],
    );
  }
}

/// One standing answer: full-width, key badge, title and what it covers.
class _GrantButton extends StatelessWidget {
  final String? keyLabel;
  final String title;
  final String subtitle;
  final VoidCallback? onPressed;

  const _GrantButton({
    super.key,
    required this.keyLabel,
    required this.title,
    required this.subtitle,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
        child: Row(
          children: [
            if (keyLabel case final key?)
              _KeyBadge(key)
            else
              const Icon(Icons.done_all, size: 16),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title),
                  Text(
                    subtitle,
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: Colors.white54),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Display-only view of exactly what would execute. Never editable.
class _InputPreview extends StatelessWidget {
  final Object? input;

  const _InputPreview({required this.input});

  @override
  Widget build(BuildContext context) {
    final pretty = const JsonEncoder.withIndent('  ').convert(input);
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 160),
      decoration: BoxDecoration(
        color: codeBackground,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(10),
        child: Text(
          pretty,
          style: const TextStyle(fontFamily: codeFontFamily, fontSize: 12),
        ),
      ),
    );
  }
}

class _QuestionCard extends StatelessWidget {
  final AskQuestion question;
  final Set<int> selection;
  final ValueChanged<int> onOption;

  /// The "type your own answer" row after the options; null when the server
  /// cannot take one.
  final Widget? typed;

  const _QuestionCard({
    required this.question,
    required this.selection,
    required this.onOption,
    required this.typed,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(question.header,
                    style: Theme.of(context).textTheme.labelSmall),
              ),
              if (question.multiSelect)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text('choose any',
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: Colors.white38)),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(question.question),
          const SizedBox(height: 4),
          for (var i = 0; i < question.options.length; i++)
            _OptionTile(
              option: question.options[i],
              selected: selection.contains(i),
              multiSelect: question.multiSelect,
              onTap: () => onOption(i),
            ),
          ?typed,
        ],
      ),
    );
  }
}

/// The user's own answer, always offered after the agent's options. Typing
/// or tapping the field chooses it; on a single-choice question, choosing an
/// option instead keeps the text but unchooses it. Blank is no answer.
class _TypedAnswerTile extends StatelessWidget {
  final TextEditingController controller;
  final bool selected;
  final bool multiSelect;
  final ValueChanged<bool> onChosen;
  final VoidCallback onEdited;

  const _TypedAnswerTile({
    super.key,
    required this.controller,
    required this.selected,
    required this.multiSelect,
    required this.onChosen,
    required this.onEdited,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 3),
      color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            InkWell(
              onTap: () => onChosen(multiSelect ? !selected : true),
              child: Icon(
                multiSelect
                    ? (selected
                        ? Icons.check_box
                        : Icons.check_box_outline_blank)
                    : (selected
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked),
                size: 18,
                color: selected ? scheme.primary : Colors.white38,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              // One answer line that wraps as it grows; the keyboard's
              // action key is "done", not a line break.
              child: TextField(
                controller: controller,
                minLines: 1,
                maxLines: null,
                keyboardType: TextInputType.text,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration.collapsed(
                  hintText: 'Type your own answer',
                ),
                onTap: () {
                  if (!selected) onChosen(true);
                },
                onChanged: (text) {
                  if (!selected && text.trim().isNotEmpty) onChosen(true);
                  onEdited();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _OptionTile extends StatelessWidget {
  final AskOption option;
  final bool selected;
  final bool multiSelect;
  final VoidCallback onTap;

  const _OptionTile({
    required this.option,
    required this.selected,
    required this.multiSelect,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 3),
      color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(
                multiSelect
                    ? (selected
                        ? Icons.check_box
                        : Icons.check_box_outline_blank)
                    : (selected
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked),
                size: 18,
                color: selected ? scheme.primary : Colors.white38,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(option.label),
                    if (option.description.isNotEmpty)
                      Text(option.description,
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: Colors.white54)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
