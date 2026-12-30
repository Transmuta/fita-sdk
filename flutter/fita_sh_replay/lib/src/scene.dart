// What was on the screen at one moment, as flat blocks, from back to front. No text is here, nor how long one is: only
// where each thing was, in points.

import 'dart:math';
import 'dart:ui' show Rect;

import 'keypads.dart';
import 'widgets.dart' show RenderShow;

/// What a block stands for.
enum Kind {
  /// The background of something, in its own colour, which may let what is behind be seen (what darkens a page behind a
  /// dialog).
  background,

  /// A line of text or an icon: a colour that stands out from what is behind.
  ink,

  /// An image: its colours, all together.
  image,

  /// What draws itself, and nobody knows what: a shade of what is behind.
  unknown,

  /// A field, a key, a switch, a web page, a video: always the same grey, which says nothing of what is in it.
  quiet,

  /// The mark under the selected tab.
  mark,

  /// What the app chose to show, as it is on the screen.
  shown,
}

/// One flat piece of the picture. The picture is made only of these, one over the other: nothing on the screen is copied
/// into it, except a [Kind.shown], which the app chose.
class Block {
  /// A piece, with its [colour] in ARGB, or 0 when it is not known.
  const Block(this.kind, this.area, [this.colour = 0, this.piece]);

  /// What it stands for.
  final Kind kind;

  /// Where it is.
  final Rect area;

  /// Its colour.
  final int colour;

  /// Of a [Kind.shown], who has its pixels.
  final RenderShow? piece;
}

// something that may turn out to be an answer, with the blocks it drew
typedef _Option = ({Rect area, int from, int to});
// the look of what can be touched, besides what is written in it; `null`: it says nothing
typedef _Touchable = ({_Option drawn, int? look});

const _nothing = Block(Kind.quiet, Rect.zero);

// past this, what comes is not drawn, and so not seen
const _maxBlocks = 1500;

/// A line that is not cut by a pixel of rounding.
bool isEmptyArea(Rect area) => area.width < 0.5 || area.height < 0.5;

/// What was on the screen.
class Scene {
  /// Empty, for a [screen] of this size.
  Scene(this.screen);

  /// The whole screen of the app.
  final Rect screen;

  /// What can be touched, and may be a key.
  final List<Key> keys = [];
  final List<_Touchable> _keyBlocks = [];
  final List<Rect> _tabs = [];
  final List<int> _picks = []; // which of the blocks
  // where nobody knows what is touched, or where the place would say what was picked
  final List<Rect> _closed = [];
  final List<_Option> _selected = [];
  final List<_Option> _notSelected = [];
  List<Block> _blocks = [];
  List<Rect> _pads = const [];

  /// The blocks, from back to front.
  List<Block> get blocks => _blocks;

  /// Whether there is no room for more.
  bool get isFull => _blocks.length >= _maxBlocks;

  /// One more, over the others.
  void add(Kind kind, Rect area, [int colour = 0, RenderShow? piece]) {
    if (!isFull && !isEmptyArea(area)) _blocks.add(Block(kind, area, colour, piece));
  }

  /// Nothing is shown after all.
  void coverShown() => _blocks = [for (final b in _blocks) b.kind == Kind.shown ? Block(Kind.quiet, b.area) : b];

  /// Nothing touched in [area] is told.
  void close(Rect area) {
    if (!isEmptyArea(area)) _closed.add(area);
  }

  /// Something to pick, and where a touch would say which one was.
  void pick(Rect area) {
    if (!isFull && !isEmptyArea(area)) _picks.add(_blocks.length);
    add(Kind.quiet, area);
    close(area);
  }

  /// Something that can be touched, which drew the blocks since [from] and has this [look].
  void key(Rect area, Label label, int from, [int? look]) {
    // a row from side to side is no key of a keypad
    if (area.width * 2 <= screen.width) keys.add(Key(area, label));
    _keyBlocks.add((drawn: (area: area, from: from, to: _blocks.length), look: look));
  }

  /// One of a row of tabs: which one is in front is no answer.
  void tab(Rect area) => _tabs.add(area);

  /// One of a group in which one is selected, or none is, which drew the blocks since [from].
  void option(Rect area, int from, {required bool isSelected}) =>
      (isSelected ? _selected : _notSelected).add((area: area, from: from, to: _blocks.length));

  /// After all of it is here: what was answered and the keypads lose what is in them, and all their pieces are alike.
  void end() {
    _joinPicks();
    _coverAnswers();
    _blocks.removeWhere((b) => isEmptyArea(b.area));
    _pads = findKeypads(keys);
    if (_pads.isEmpty) return;
    _blocks = [
      for (final b in _blocks)
        if (!_isIn(_pads, b.area)) b,
      for (final k in keys)
        if (_isIn(_pads, k.area)) Block(Kind.quiet, k.area.deflate(4)),
    ];
  }

  // The options of a row are one block, with what is between them: a control may only draw the line between two of them
  // when neither is the one selected. The blocks stay as many as they were, for the ones that count them.
  void _joinPicks() {
    for (var i = 0; i < _picks.length;) {
      final first = _picks[i];
      var whole = _blocks[first].area;
      for (i++; i < _picks.length; i++) {
        final next = _blocks[_picks[i]].area;
        final isNext = (next.top - whole.top).abs() < 2 && (next.height - whole.height).abs() < 2;
        if (!isNext || next.left - whole.right > 4 || whole.left - next.right > 4) break;
        whole = whole.expandToInclude(next);
      }
      final last = _picks[i - 1];
      if (last == first) continue;
      _blocks[first] = Block(Kind.quiet, whole);
      close(whole);
      for (var j = first + 1; j <= last; j++) {
        if (_isIn([whole.inflate(1)], _blocks[j].area)) _blocks[j] = _nothing;
      }
    }
  }

  // With one of a group selected, the ones like it all look the same: which one is what the user answered. The ones like
  // it are those that say they are not, and what can be touched and has its size.
  void _coverAnswers() {
    final alike = [
      ..._selected,
      for (final o in _notSelected.followedBy(_keyBlocks.map((k) => k.drawn)))
        if (_selected.any((s) => isLike(s.area, o.area))) o,
      ..._oddOnes(),
    ];
    if (alike.isEmpty) return;
    final gone = List.filled(_blocks.length, false);
    for (final o in alike) {
      gone.fillRange(o.from, o.to, true);
    }
    final first = <int, List<Rect>>{};
    for (final o in alike) {
      final here = first[o.from] ??= [];
      if (!here.contains(o.area)) here.add(o.area);
      close(o.area);
    }
    for (final here in first.values) {
      here.sort((a, b) => a.top != b.top ? a.top.compareTo(b.top) : a.left.compareTo(b.left));
    }
    // each one where it was, so that a dialog in front stays in front
    _blocks = [
      for (var i = 0; i <= gone.length; i++) ...[
        for (final area in first[i] ?? const <Rect>[]) Block(Kind.quiet, area),
        if (i < gone.length && !gone[i]) _blocks[i],
      ],
    ];
  }

  // Things to touch side by side that do not all look the same: nothing says so, and the look of one may be the answer.
  Iterable<_Option> _oddOnes() sync* {
    final left = [
      for (final k in _keyBlocks)
        if (k.look != null && !_tabs.any((tab) => tab.overlaps(k.drawn.area))) k,
    ];
    while (left.isNotEmpty) {
      final group = [left.removeLast()];
      for (var i = 0; i < group.length; i++) {
        final one = group[i].drawn.area;
        left.removeWhere((k) {
          final isNext = _isBeside(one, k.drawn.area);
          if (isNext) group.add(k);
          return isNext;
        });
      }
      if (group.any((k) => k.look != group.first.look)) yield* group.map((k) => k.drawn);
    }
  }

  // in the same row or the same column, of the same height, with less than one of them between the two
  static bool _isBeside(Rect a, Rect b) {
    if ((a.height - b.height).abs() * 6 > a.height) return false;
    final across = max(a.left, b.left) - min(a.right, b.right);
    final down = max(a.top, b.top) - min(a.bottom, b.bottom);
    return ((a.top - b.top).abs() < 2 && across < a.height) || ((a.left - b.left).abs() < 2 && down < a.height);
  }

  static bool _isIn(List<Rect> areas, Rect a) =>
      areas.any((each) => a.left >= each.left && a.top >= each.top && a.right <= each.right && a.bottom <= each.bottom);

  /// Whether where the finger went down may be told.
  bool mayTell(double x, double y) {
    bool has(Rect r) => x >= r.left && x < r.right && y >= r.top && y < r.bottom;
    return !_pads.any((pad) => has(pad.inflate(8))) && !_closed.any(has);
  }
}
