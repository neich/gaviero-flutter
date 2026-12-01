/// Find in page for the file viewer: every match of a query in the text a
/// subtree has laid out, painted over that subtree, one of them current.
///
/// It searches what is on screen, not the source: a Markdown preview is
/// searched as rendered (no `**`, link targets or fence markers) and a raw
/// or code view as written. The preview is many paragraphs whose text the
/// renderer owns, so matches are found and painted from the laid-out text
/// rather than by re-styling spans.
library;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// One occurrence of the query in the text of [source].
final class TextMatch {
  /// The paragraph or editable text holding the match.
  final RenderBox source;

  /// The match, in [source]'s plain text (an inline widget counts as one
  /// character).
  final TextSelection selection;

  /// Top-left of the match in the searched subtree when it was found; the
  /// matches are in reading order of it.
  final Offset position;

  const TextMatch(this.source, this.selection, this.position);
}

/// Every non-overlapping occurrence of [query] in [text], ignoring case.
/// None for an empty query.
List<TextRange> findAll(String text, String query) {
  if (query.isEmpty) return const [];
  final pattern = RegExp(
    RegExp.escape(query),
    caseSensitive: false,
    unicode: true,
  );
  return [
    for (final m in pattern.allMatches(text))
      if (m.end > m.start) TextRange(start: m.start, end: m.end),
  ];
}

/// The laid-out text of [node], or null when it is not a text render object.
String? _plainText(RenderObject node) {
  final InlineSpan? text = switch (node) {
    RenderParagraph p => p.text,
    RenderEditable e => e.text,
    _ => null,
  };
  // Offsets count an inline widget as one character, and never a semantics
  // label in place of the text it labels — the same text the layout used.
  return text?.toPlainText(includeSemanticsLabels: false);
}

List<TextBox> _boxes(RenderBox source, TextSelection selection) =>
    switch (source) {
      RenderParagraph p => p.getBoxesForSelection(selection),
      RenderEditable e => e.getBoxesForSelection(selection),
      _ => const [],
    };

/// Every match of [query] in the text laid out under [root], top to bottom
/// and then left to right. Call it after layout.
List<TextMatch> collectMatches(RenderBox root, String query) {
  final matches = <TextMatch>[];
  if (query.isEmpty) return matches;

  void visit(RenderObject node) {
    final text = node is RenderBox && node.hasSize ? _plainText(node) : null;
    if (text != null) {
      final source = node as RenderBox;
      final transform = source.getTransformTo(root);
      for (final range in findAll(text, query)) {
        final selection = TextSelection(
          baseOffset: range.start,
          extentOffset: range.end,
        );
        final boxes = _boxes(source, selection);
        if (boxes.isEmpty) continue;
        final first = MatrixUtils.transformRect(transform, boxes.first.toRect());
        matches.add(TextMatch(source, selection, first.topLeft));
      }
    }
    // A paragraph's children are its inline widgets, which can hold text
    // of their own (a code block inside a list item).
    node.visitChildren(visit);
  }

  root.visitChildren(visit);
  matches.sort((a, b) {
    final byTop = a.position.dy.compareTo(b.position.dy);
    return byTop != 0 ? byTop : a.position.dx.compareTo(b.position.dx);
  });
  return matches;
}

/// Whether [a] and [b] are the same matches in the same render objects.
bool sameMatches(List<TextMatch> a, List<TextMatch> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i].source, b[i].source) ||
        a[i].selection != b[i].selection) {
      return false;
    }
  }
  return true;
}

/// Index of the first match at or below the top of the scroll view [root]
/// sits in — where a new search starts, so it does not jump back to the top
/// of the file. 0 when every match is above it.
int firstVisibleMatch(List<TextMatch> matches, RenderBox root) {
  final RenderObject? viewport = RenderAbstractViewport.maybeOf(root);
  if (matches.isEmpty || viewport is! RenderBox) return 0;
  final top = root.globalToLocal(viewport.localToGlobal(Offset.zero)).dy;
  final index = matches.indexWhere((m) => m.position.dy >= top);
  return index < 0 ? 0 : index;
}

/// Scrolls every scroll view above [match] — the page, a wide table — so
/// the match shows with some context around it.
void revealMatch(TextMatch match) {
  final source = match.source;
  if (!source.attached) return;
  final boxes = _boxes(source, match.selection);
  if (boxes.isEmpty) return;
  final rect = boxes
      .map((b) => b.toRect())
      .reduce((a, b) => a.expandToInclude(b));
  const context = 48.0;
  source.showOnScreen(
    rect: Rect.fromLTRB(
      rect.left,
      rect.top - context,
      rect.right,
      rect.bottom + context,
    ),
  );
}

/// Paints [matches] over its child: each one in [color], the [current] one
/// in [currentColor] with an outline. A match that sits under a scroll view
/// (a wide table) is clipped to it.
class MatchHighlights extends SingleChildRenderObjectWidget {
  final List<TextMatch> matches;
  final int? current;
  final Color color;
  final Color currentColor;

  const MatchHighlights({
    super.key,
    required this.matches,
    required this.current,
    required this.color,
    required this.currentColor,
    super.child,
  });

  @override
  RenderMatchHighlights createRenderObject(BuildContext context) =>
      RenderMatchHighlights(
        matches: matches,
        current: current,
        color: color,
        currentColor: currentColor,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderMatchHighlights renderObject,
  ) {
    renderObject
      ..matches = matches
      ..current = current
      ..color = color
      ..currentColor = currentColor;
  }
}

class RenderMatchHighlights extends RenderProxyBox {
  RenderMatchHighlights({
    required this._matches,
    required this._current,
    required this._color,
    required this._currentColor,
  });

  List<TextMatch> _matches;
  List<TextMatch> get matches => _matches;
  set matches(List<TextMatch> value) {
    if (identical(value, _matches)) return;
    _matches = value;
    markNeedsPaint();
  }

  int? _current;
  set current(int? value) {
    if (value == _current) return;
    _current = value;
    markNeedsPaint();
  }

  Color _color;
  set color(Color value) {
    if (value == _color) return;
    _color = value;
    markNeedsPaint();
  }

  Color _currentColor;
  set currentColor(Color value) {
    if (value == _currentColor) return;
    _currentColor = value;
    markNeedsPaint();
  }

  /// [match]'s boxes in this box's coordinates, clipped to the scroll views
  /// between them; null once [match]'s text is no longer below this box.
  List<Rect>? _rects(TextMatch match) {
    final source = match.source;
    if (!source.attached) return null;
    Rect? clip;
    RenderObject node = source;
    while (!identical(node, this)) {
      final parent = node.parent;
      if (parent == null) return null;
      if (parent is RenderBox && parent is RenderAbstractViewport) {
        final bounds = MatrixUtils.transformRect(
          parent.getTransformTo(this),
          Offset.zero & parent.size,
        );
        clip = clip == null ? bounds : clip.intersect(bounds);
      }
      node = parent;
    }
    final transform = source.getTransformTo(this);
    return [
      for (final box in _boxes(source, match.selection))
        if (MatrixUtils.transformRect(transform, box.toRect()) case final r
            when clip == null || r.overlaps(clip))
          clip == null ? r : r.intersect(clip),
    ];
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (_matches.isEmpty) return;
    final canvas = context.canvas;
    final fill = Paint()..color = _color;
    final currentFill = Paint()..color = _currentColor;
    final outline = Paint()
      ..color = _currentColor.withValues(alpha: 1)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final (i, match) in _matches.indexed) {
      final rects = _rects(match);
      if (rects == null) continue;
      final isCurrent = i == _current;
      for (final rect in rects) {
        final box = RRect.fromRectAndRadius(
          rect.shift(offset),
          const Radius.circular(2),
        );
        canvas.drawRRect(box, isCurrent ? currentFill : fill);
        if (isCurrent) canvas.drawRRect(box, outline);
      }
    }
  }
}
