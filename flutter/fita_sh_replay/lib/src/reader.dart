// Reads what the app drew into a Scene, from Flutter's own tree: it looks at where each thing is, at the colours the app
// gave it, and at nothing else. What it does not know becomes one block, and what is typed or picked, always the same one.

import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'averages.dart';
import 'keypads.dart';
import 'lines.dart';
import 'scene.dart';
import 'tabs.dart';
import 'widgets.dart';

const _maxDepth = 400; // Flutter's trees are deep
const _maxLines = 40;
const _icon = 48.0;
const _large = 96.0;
const _keyHeight = 140.0;
const _markHeight = 4.0;

// what the ones above decide for the ones below
class _Held {
  const _Held(
    this.up,
    this.whole,
    this.limit, {
    this.paper,
    this.isShown = false,
    this.isPlain = false,
    this.tab,
    this.isSaid = false,
    this.look = 0,
    this.from = 0,
    this.depth = 0,
  });

  final _Held? up;
  final Rect whole; // of the one above, also what is out of the screen
  final Rect limit; // nothing past it is seen
  final Rect? paper; // the background it is on
  final bool isShown; // inside a piece the app shows
  final bool isPlain; // its colours may say what was picked
  final Rect? tab; // the one it is in
  final bool isSaid; // one above already said whether it is selected
  final int look; // of the one above alone, without what it holds
  final int from; // how many blocks there were before it
  final int depth;
}

// what is being read inside of something that can be touched
class _Touched {
  Label label = Label.none;
  int texts = 0;
  String said = '';
  bool hasKey = false;
  bool hasPick = false;
  int look = 0;
  int ink = 0;

  /// One more thing of its look.
  void looks(int what) => look = Object.hash(look, what);
}

/// Reads the tree.
class Reader {
  /// The colours of the images come from [_averages].
  Reader(this._averages);

  final Averages _averages;

  /// The one that only fills with a colour, which Flutter does not make public, and what gives its colour.
  late final Type _filled = _coloured.runtimeType;
  late final RenderObject _coloured = _newColoured();

  late Scene _scene;
  _Touched? _touched;
  final _tabs = Tabs();
  bool _isCut = false; // something was not read

  static RenderObject _newColoured() {
    // ignore: invalid_use_of_protected_member (only to know its type; it does not use the context)
    return const ColoredBox(color: Color(0xff000000)).createRenderObject(WidgetsBinding.instance.rootElement!);
  }

  /// What [view] has on the screen, now. Only right after a frame, or with none on its way.
  Scene read(RenderView view) {
    final screen = Offset.zero & view.size;
    final scene = _scene = Scene(screen);
    _touched = null;
    _isCut = false;
    _tabs.start();
    final child = view.child;
    if (child != null) _visit(child, Matrix4.identity(), _Held(null, screen, screen));
    // the keyboard is of the system: only where it is, which is what the user sees of the screen
    final keyboard = view.flutterView.viewInsets.bottom / view.flutterView.devicePixelRatio;
    if (keyboard > 0) {
      final area = Rect.fromLTRB(0, screen.bottom - keyboard, screen.right, screen.bottom);
      scene
        ..add(Kind.quiet, area)
        ..close(area);
    }
    // what is typed in a piece that shows may not have been covered
    if (_isCut || scene.isFull) scene.coverShown();
    return scene..end();
  }

  static bool _isStraight(Matrix4 m) {
    final s = m.storage;
    return s[1] == 0 && s[4] == 0 && s[3] == 0 && s[7] == 0 && s[15] == 1 && s[0] > 0 && s[5] > 0;
  }

  static Rect _area(Matrix4 m, Rect r) {
    if (!_isStraight(m)) return MatrixUtils.transformRect(m, r);
    final s = m.storage;
    return Rect.fromLTRB(r.left * s[0] + s[12], r.top * s[5] + s[13], r.right * s[0] + s[12], r.bottom * s[5] + s[13]);
  }

  static Rect _common(Rect a, Rect b) => a.overlaps(b) ? a.intersect(b) : Rect.fromLTWH(a.left, a.top, 0, 0);

  void _visit(RenderObject it, Matrix4 m, _Held held) {
    if (held.depth > _maxDepth || _scene.isFull) {
      _isCut = true;
      return;
    }
    if (it is! RenderBox) {
      // a piece of a list, which has no box of its own; what it says of what is in it still counts
      if (it case SemanticsAnnotationsMixin(:final properties) when _isAnswer(properties)) {
        return _scene.pick(held.limit);
      }
      _children(it, m, held);
      return;
    }
    if (!it.hasSize) return;
    final whole = _area(m, Offset.zero & it.size);
    final seen = _common(whole, held.limit);
    // out of the screen, with all it has: what is in a piece that shows is looked for everywhere
    if (isEmptyArea(seen) && !isEmptyArea(whole) && !held.isShown) return;

    if (it is RenderCover) {
      _scene
        ..add(Kind.quiet, seen)
        ..close(seen);
      return;
    }
    if (it is PlatformViewRenderBox || it is RenderDarwinPlatformView || it is TextureBox) {
      // a web page, a map, a video, the camera
      _scene
        ..add(Kind.quiet, seen)
        ..close(seen);
      return;
    }
    if (it is RenderEditable) {
      _scene.add(Kind.quiet, held.isShown ? seen.inflate(4) : seen);
      return;
    }
    if (it is RenderListWheelViewport) return _pick(seen);

    var isShown = held.isShown;
    if (it is RenderShow && !isShown && _isStraight(m)) {
      _scene.add(Kind.shown, seen, 0, it);
      isShown = true;
    }
    final properties = it is SemanticsAnnotationsMixin ? (it as SemanticsAnnotationsMixin).properties : null;
    // an empty one, beside what is drawn, speaks for what is around it
    final isEmpty = isEmptyArea(whole);
    final around = isEmpty ? _common(held.whole, held.limit) : seen;
    if (properties != null && _isAnswer(properties)) return _pick(around);

    final from = _scene.blocks.length;
    final above = _touched;
    final isKey = it is RenderPointerListener && it.onPointerDown != null && whole.height <= _keyHeight;
    final touched = isKey ? _touched = _Touched() : above;
    if (touched != null && touched.said.isEmpty) touched.said = properties?.label ?? '';

    final isPlain = held.isPlain || _isMenuItem(properties);
    final background = isShown || isPlain ? 0 : _backgroundOf(it);
    final look = isShown ? 0 : _lookOf(it, background);
    if (look != 0) touched?.looks(look);
    if (background >>> 24 > 5) _scene.add(Kind.background, seen, background);
    final next = _Held(
      held,
      whole,
      held.limit,
      paper: background >>> 24 > 5 ? seen : held.paper,
      isShown: isShown,
      isPlain: isPlain,
      tab: held.tab ?? (properties?.role == ui.SemanticsRole.tab ? seen : null),
      isSaid: held.isSaid || properties?.selected != null,
      look: look,
      from: from,
      depth: held.depth + 1,
    );
    if (it is RenderParagraph) {
      _text(it, m, next);
    } else if (!isShown && it is RenderImage) {
      final image = it.image;
      if (image != null) _image(seen, it.color?.toARGB32() ?? _averages.of(image));
    } else if (!isShown && it is RenderDecoratedBox) {
      final image = _imageOf(it.decoration);
      if (image != null) _image(seen, _averages.ofProvider(image.image));
    } else if (!isShown && it is RenderCustomPaint && it.painter != null) {
      // under what it holds, a shade; and with nothing in it, that is all there is
      _scene.add(Kind.unknown, seen);
    }
    final hasChildren = _children(it, m, next);
    if (!hasChildren) _alone(it, seen, isShown: isShown);

    if (properties?.selected case final isSelected? when !held.isSaid) {
      final own = isEmpty ? held : next;
      final tab = next.tab ?? (_tabs.has(it) ? around : null);
      _option(isSelected, around, _outermost(own, null).from, tab);
    }
    if (isKey) {
      _touched = above;
      _key(touched!, above, next, seen);
    }
  }

  // from back to front. Returns whether there was any
  bool _children(RenderObject it, Matrix4 m, _Held held) {
    var any = false;
    void child(RenderObject child) {
      any = true;
      if (!it.paintsChild(child)) return;
      final inside = m.clone();
      it.applyPaintTransform(child, inside);
      final clip = it.describeApproximatePaintClip(child);
      final limit = clip == null ? held.limit : _common(held.limit, _area(m, clip));
      _visit(
        child,
        inside,
        clip == null
            ? held
            : _Held(
                held.up,
                held.whole,
                limit,
                paper: held.paper,
                isShown: held.isShown,
                isPlain: held.isPlain,
                tab: held.tab,
                isSaid: held.isSaid,
                look: held.look,
                from: held.from,
                depth: held.depth,
              ),
      );
    }

    // The pages under another one are in the tree and are not drawn: what a screen reader sees leaves them out, and is in
    // the order of the drawing. An icon is out of it on purpose, and yet it is drawn.
    if (held.isShown || it is RenderExcludeSemantics || it is SemanticsAnnotationsMixin) {
      it.visitChildren(child);
    } else {
      it.visitChildrenForSemantics(child);
    }
    return any;
  }

  // ----- what the user answered -----

  // something whose look says what was answered; what is merely selected may be a tab, and is seen to apart
  static bool _isAnswer(SemanticsProperties p) =>
      p.checked != null ||
      p.toggled != null ||
      p.mixed != null ||
      p.slider == true ||
      p.textField == true ||
      p.obscured == true ||
      p.onIncrease != null ||
      p.onDecrease != null ||
      (p.selected != null && p.inMutuallyExclusiveGroup == true);

  static bool _isMenuItem(SemanticsProperties? p) =>
      p?.role == ui.SemanticsRole.menuItem ||
      p?.role == ui.SemanticsRole.menuItemCheckbox ||
      p?.role == ui.SemanticsRole.menuItemRadio;

  void _pick(Rect seen) {
    _scene.pick(seen);
    _touched?.hasPick = true;
  }

  // only what the app made as a tab: where it is and how wide say nothing, and it may be an answer
  void _option(bool isSelected, Rect seen, int from, Rect? tab) {
    if (tab == null) return _scene.option(seen, from, isSelected: isSelected);
    if (isSelected) _mark(tab);
    _scene.tab(tab);
  }

  void _mark(Rect tab) =>
      _scene.add(Kind.mark, Rect.fromLTRB(tab.left, tab.bottom - _markHeight, tab.right, tab.bottom));

  // ----- what can be touched -----

  // What is around it and has its size is of it too: the colour of a button is often above what listens to the finger.
  // Its look goes to `touched`, when there is one.
  static _Held _outermost(_Held it, _Touched? touched) {
    var out = it;
    for (var up = it.up; up != null && isLike(it.whole, up.whole); up = up.up) {
      out = up;
      if (up.look != 0) touched?.looks(up.look);
    }
    return out;
  }

  void _key(_Touched it, _Touched? above, _Held held, Rect seen) {
    above?.hasKey = true;
    // the place of a touch on the text next to a box is as good as on the box
    if (it.hasPick) _scene.close(seen);
    if (it.hasKey) return;
    final from = _outermost(held, it).from;
    // in a row with several texts, their colours are of what they say: an amount in red, the next one in green
    final look = it.texts == 1 ? Object.hash(it.look, it.ink) : it.look;
    _scene.key(seen, it.texts == 0 ? labelOf(it.said) : it.label, from, look);
  }

  // 0: it has none
  static int _lookOf(RenderBox it, int background) {
    if (it is RenderOpacity) return Object.hash(1, (it.opacity * 20).round());
    if (it is RenderDecoratedBox) {
      final border = switch (it.decoration) {
        BoxDecoration(:final border) => border,
        ShapeDecoration(:final shape) => shape,
        _ => null,
      };
      if (border != null) return Object.hash(background, border);
    }
    return background >>> 24 > 5 ? background : 0;
  }

  // ----- what a thing shows by itself -----

  int _backgroundOf(RenderBox it) => switch (it) {
    RenderPhysicalModel() => it.color.toARGB32(),
    RenderPhysicalShape() => it.color.toARGB32(),
    RenderDecoratedBox(:final decoration) => switch (decoration) {
      BoxDecoration(:final color, :final gradient) ||
      ShapeDecoration(:final color, :final gradient) => _colourOf(gradient) ?? color?.toARGB32() ?? 0,
      _ => 0,
    },
    // ignore: avoid_dynamic_calls (Flutter does not make its type public; this is the same one)
    _ when it.runtimeType == _filled => ((it as dynamic).color as Color).toARGB32(),
    _ => 0,
  };

  static int? _colourOf(Gradient? gradient) {
    if (gradient == null || gradient.colors.isEmpty) return null;
    final n = gradient.colors.length;
    double mean(double Function(Color c) channel) => gradient.colors.fold(0.0, (sum, c) => sum + channel(c)) / n;
    return Color.from(
      alpha: mean((c) => c.a),
      red: mean((c) => c.r),
      green: mean((c) => c.g),
      blue: mean((c) => c.b),
    ).toARGB32();
  }

  static DecorationImage? _imageOf(Decoration decoration) => switch (decoration) {
    BoxDecoration(:final image) || ShapeDecoration(:final image) => image,
    _ => null,
  };

  void _image(Rect seen, int colour) {
    if (seen.width <= _icon && seen.height <= _icon) {
      _scene.add(Kind.ink, seen.deflate(seen.shortestSide / 5), colour);
    } else {
      _scene.add(Kind.image, seen, colour);
    }
  }

  // of Flutter's own, and with nothing to draw when they are empty
  static bool _isEmpty(RenderBox it) =>
      it is RenderObjectWithChildMixin ||
      it is ContainerRenderObjectMixin ||
      it is RenderParagraph ||
      it is RenderImage;

  void _alone(RenderBox it, Rect seen, {required bool isShown}) {
    if (it is RenderParagraph || it is RenderImage || it.runtimeType == RenderConstrainedBox) return;
    final config = SemanticsConfiguration();
    // ignore: invalid_use_of_protected_member (a slider says that it is one only here)
    it.describeSemanticsConfiguration(config);
    final isControl =
        config.onIncrease != null || config.onDecrease != null || config.value.isNotEmpty || config.isSlider;
    if (isControl) return _pick(seen);
    final isDrawing = it is RenderCustomPaint ? it.painter != null || it.foregroundPainter != null : !_isEmpty(it);
    if (!isDrawing) return;
    if (isShown) {
      // a control of several pieces does not say what it is
      if (config.explicitChildNodes) _pick(seen);
      return;
    }
    if (it is! RenderCustomPaint || it.painter == null) _scene.add(Kind.unknown, seen);
    // a game, a keypad in a drawing, a slider of the app's own
    if (seen.width >= _large || seen.height >= _large) _scene.close(seen);
  }

  void _text(RenderParagraph it, Matrix4 m, _Held held) {
    final text = it.text.toPlainText(includeSemanticsLabels: false, includePlaceholders: false);
    if (text.trim().isEmpty) return;
    final colour = held.isPlain ? 0 : (it.text.style?.color?.toARGB32() ?? 0) | 0xff000000;
    final seen = _common(held.whole, held.limit);
    if (_isIcon(text)) {
      if (!held.isShown) _image(seen, colour);
      _touched?.looks(1); // that there is one: a check that appears
      return;
    }
    _label(labelOf(text), seen);
    _touched?.ink = Object.hash(colour, it.text.style?.fontWeight);
    if (held.isShown) return;
    final clipped = it.overflow == TextOverflow.visible ? held.limit : seen;
    var lines = 0;
    Rect? line;
    void add() {
      final l = line;
      if (l == null || lines++ >= _maxLines) return;
      final area = _area(m, l);
      if (isEmptyArea(_common(area, clipped))) return;
      final block = blockOf(area, _boxOf(area, held));
      final paper = held.paper;
      final limit = paper != null && paper.width > area.width ? _common(held.limit, paper) : held.limit;
      _scene.add(Kind.ink, _common(block, limit), colour);
    }

    final all = TextSelection(baseOffset: 0, extentOffset: it.text.toPlainText(includeSemanticsLabels: false).length);
    for (final box in it.getBoxesForSelection(all, boxHeightStyle: ui.BoxHeightStyle.max)) {
      final now = box.toRect();
      final last = line;
      if (last != null && now.top < last.center.dy && now.bottom > last.center.dy) {
        line = last.expandToInclude(now);
        continue;
      }
      add();
      line = now;
    }
    add();
  }

  // the first one around the text that is wider than it: next to its side, or in the middle, is where the text begins
  static Rect _boxOf(Rect line, _Held held) {
    for (_Held? each = held; each != null; each = each.up) {
      if (each.whole.width > line.width + 2) return each.whole;
    }
    return line;
  }

  void _label(Label label, Rect seen) {
    final touched = _touched;
    if (touched != null) {
      touched.label = touched.texts++ == 0 ? label : Label.more;
    } else if (label == Label.one) {
      // the app may see the touch somewhere else
      _scene.key(seen, label, _scene.blocks.length);
    }
  }

  // of a font of drawings, which take the characters nobody uses
  static bool _isIcon(String text) {
    final runes = text.runes;
    if (runes.length != 1) return false;
    final c = runes.first;
    return (c >= 0xe000 && c <= 0xf8ff) || c >= 0xf0000;
  }
}
