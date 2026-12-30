// The rules that need no screen: how wide a line's block is, which colours come out, what a keypad is, and how often a
// picture is taken.

import 'dart:ui';

import 'package:fita_sh_replay/src/averages.dart';
import 'package:fita_sh_replay/src/camera.dart';
import 'package:fita_sh_replay/src/keypads.dart';
import 'package:fita_sh_replay/src/lines.dart';
import 'package:fita_sh_replay/src/pace.dart';
import 'package:fita_sh_replay/src/palette.dart';
import 'package:fita_sh_replay/src/scene.dart';
import 'package:flutter_test/flutter_test.dart';

const screen = Rect.fromLTWH(0, 0, 360, 800);

Rect at(double left, double top, double width, double height) => Rect.fromLTWH(left, top, width, height);

void keypad(Scene s, Label label) {
  for (var row = 0; row < 4; row++) {
    for (var column = 0; column < 3; column++) {
      final area = at(column * 120, 400 + row * 66, 114, 62);
      final from = s.blocks.length;
      s
        ..add(Kind.ink, area.deflate(20))
        ..key(area, label, from);
    }
  }
}

void main() {
  test('a short text does not say its length', () {
    const box = Rect.fromLTWH(0, 100, 360, 20);
    Rect left(double width) => blockOf(at(0, 100, width, 20), box);
    Rect middle(double width) => blockOf(at(180 - width / 2, 100, width, 20), box);
    Rect right(double width) => blockOf(at(360 - width, 100, width, 20), box);
    for (final block in [left, middle, right]) {
      expect(block(8), block(60));
      expect(block(300).width, greaterThanOrEqualTo(300));
      expect(block(300).height, lessThan(20));
    }
    expect([left(8).left, middle(8).center.dx, right(8).right], [0, 180, 360]);
  });

  test('a text is grey or of one of six colours', () {
    final seen = {for (var c = 0; c < 0xffffff; c += 4099) ink(0xffffffff, 0xff000000 | c)};
    expect(seen.length, lessThanOrEqualTo(7));
    expect(ink(0xffffffff, 0), isNot(ink(0xff000000, 0)));
  });

  test('the colour behind is of what is there, also through what lets it be seen', () {
    final colours = coloursOf([
      const Block(Kind.background, screen, 0xff000000),
      Block(Kind.background, at(0, 0, 100, 100), 0x80ffffff),
      Block(Kind.unknown, at(10, 10, 20, 20)),
      Block(Kind.unknown, at(200, 200, 20, 20)),
      Block(Kind.quiet, at(0, 0, 9, 9), 0xffff0000),
      Block(Kind.image, at(0, 0, 9, 9)),
      Block(Kind.image, at(0, 0, 9, 9), 0xff112233),
      Block(Kind.mark, at(300, 300, 9, 9)),
      Block(Kind.shown, at(330, 330, 9, 9)),
    ]);
    expect(colours[2], isNot(colours[3]));
    expect(colours.sublist(4, 7), [quiet, quiet, 0xff112233]);
    expect(colours[7], ink(0xff000000, 0));
    expect(colours[8], 0xff000000);
    expect(coloursOf([const Block(Kind.shown, screen)]).single, 0xffffffff);
  });

  test('the average of an image has few tones', () {
    expect(averageOf([255, 0, 0, 255, 0, 0, 0, 255]), 0xff770000);
    expect(averageOf([250, 250, 250, 255, 9, 9, 9, 0]), 0xffffffff); // nothing is seen of the other
    expect(averageOf([1, 2, 3, 0]), 0);
  });

  test('what a key is', () {
    for (final one in ['1', ' 7 ', '2\nABC', '9 WXYZ', '*']) {
      expect(labelOf(one), Label.one, reason: one);
    }
    for (final more in ['OK', '12', '2 items', 'Pay']) {
      expect(labelOf(more), Label.more, reason: more);
    }
    expect([labelOf(''), labelOf('  ')], everyElement(Label.none));
  });

  test('an option is always the same, and a touch on it is not told', () {
    final s = Scene(screen)
      ..pick(at(30, 30, 20, 10))
      ..pick(at(30, 30, 0, 10)); // out of the screen
    expect(s.blocks.single.kind, Kind.quiet);
    expect([s.mayTell(35, 35), s.mayTell(100, 100)], [false, true]);
  });

  test('with one of a group selected, the ones like it are all the same', () {
    List<Object> drawn(int selected) {
      final s = Scene(screen);
      for (var i = 0; i < 3; i++) {
        final from = s.blocks.length;
        final area = at(0, i * 60, 360, 56);
        s
          ..add(Kind.background, area, i == selected ? 0xff00ff00 : 0xffffffff)
          ..add(Kind.ink, area.deflate(10));
        if (i == selected) {
          s.option(area, from, isSelected: true);
        } else {
          s.key(area, Label.more, from);
        }
      }
      s
        ..add(Kind.ink, at(0, 300, 100, 20))
        ..end();
      return [
        for (final b in s.blocks) (b.kind, b.area, b.colour),
        for (var i = 0; i < 6; i++) s.mayTell(20, i * 60 + 10),
      ];
    }

    expect(drawn(0), drawn(2));
    expect(drawn(0), hasLength(4 + 6));
    // none is selected: it is a list like any other
    final list = Scene(screen)
      ..add(Kind.ink, at(0, 0, 100, 20))
      ..option(at(0, 0, 360, 56), 0, isSelected: false)
      ..end();
    expect([list.blocks.single.kind, list.mayTell(5, 5)], [Kind.ink, true]);
  });

  test('a touch on a keypad is not told, and all its keys look alike', () {
    for (final label in [Label.one, Label.none]) {
      final s = Scene(screen)..add(Kind.ink, at(30, 30, 130, 20));
      keypad(s, label);
      s.end();
      expect([s.mayTell(60, 430), s.mayTell(117, 464), s.mayTell(60, 40)], [false, false, true]);
      expect([
        for (final b in s.blocks)
          if (b.area.top > 300) b.kind,
      ], List.filled(12, Kind.quiet));
    }
  });

  test('the delete key is of the keypad, and a list of products is not one', () {
    final s = Scene(screen);
    keypad(s, Label.one);
    s
      ..key(at(0, 664, 114, 62), Label.more, 0)
      ..end();
    expect(s.mayTell(30, 700), isFalse);

    final list = Scene(screen);
    for (var i = 0; i < 12; i++) {
      list.key(at(i % 3 * 120, i ~/ 3 * 66, 114, 62), Label.more, 0);
    }
    for (var i = 0; i < 9; i++) {
      list.key(at(i * 33, 660, 30, 30), Label.none, 0); // a row of icons
    }
    list.end();
    expect([list.mayTell(30, 30), list.mayTell(50, 670)], [true, true]);
  });

  test('a lone key with one character is not told either', () {
    final s = Scene(screen)
      ..key(at(0, 0, 33, 33), Label.one, 0)
      ..end();
    expect([s.mayTell(16, 16), s.mayTell(170, 170)], [false, true]);
  });

  test('a screen has a limit of blocks, and past it nothing is shown', () {
    final s = Scene(screen)
      ..add(Kind.ink, at(5, 5, 0, 4)) // nothing to draw
      ..add(Kind.shown, at(0, 0, 9, 9));
    for (var i = 0; i < 2000; i++) {
      s.add(Kind.ink, at(0, 0, 9, 9));
    }
    expect([s.blocks.length, s.isFull], [1500, true]);
    s.coverShown();
    expect(s.blocks.first.kind, Kind.quiet);
  });

  test('it slows down with the device, and stops when it is too much', () {
    int ms(Pace p) => p.interval.inMilliseconds;
    void took(Pace p, int times, double main, double work) {
      for (var i = 0; i < times; i++) {
        p.took(main, work);
      }
    }

    final p = Pace();
    expect(ms(p), 1000);
    took(p, 10, 2, 12);
    expect([ms(p), p.isLight], [1000, true]);
    p.device(isCalm: true, isHot: false);
    expect(ms(p), 3000);
    p.device(isCalm: false, isHot: true);
    expect(p.isPaused, isTrue);
    p.device(isCalm: false, isHot: false);
    took(p, 30, 12, 40);
    expect(ms(p), closeTo(3000, 50));
    expect([p.isLight, p.isOver], [false, false]);
    took(p, 30, 40, 40);
    expect([ms(p), p.isOver], [6000, true]);
    final cold = Pace();
    took(cold, 1, 300, 900); // the first one says little
    expect([cold.isOver, cold.isLight, ms(cold)], [false, true, 1000]);
    final hiccup = Pace();
    took(hiccup, 4, 3, 20);
    took(hiccup, 1, 200, 900);
    for (var i = 0; i < 6; i++) {
      expect(hiccup.isOver, isFalse);
      took(hiccup, 1, 3, 20);
    }
    // however long
    took(hiccup, 1, 5000, 9000);
    for (var i = 0; i < 6; i++) {
      expect(hiccup.isOver, isFalse);
      took(hiccup, 1, 3, 20);
    }
    final work = Pace();
    took(work, 9, 1, 300);
    expect(work.isOver, isTrue);
  });

  test('a hiccup does not lose the touches after it', () {
    for (final p in [Pace(), Budget(() => 0)]) {
      void took(int times, double main) {
        for (var i = 0; i < times; i++) {
          p.took(main, 20);
        }
      }

      took(5, 3);
      took(2, 5000);
      expect(p.isLight, isTrue);
      took(1, 50); // three of the last five are no hiccup
      expect(p.isLight, isFalse);
      took(3, 3);
      expect(p.isLight, isTrue);
    }
  });

  test('the touches of the first screen are not lost', () {
    for (final p in [Pace(), Budget(() => 0)]) {
      for (var i = 0; i < 3; i++) {
        p.took(30, 20); // with the code still cold; the first one does not count
      }
      expect(p.isLight, isTrue);
      p.took(30, 20);
      expect(p.isLight, isFalse);
    }
  });

  group('a budget', () {
    late double now;
    late Budget it;
    setUp(() {
      now = 0;
      it = Budget(() => now);
    });
    int owed() => it.owed.inMilliseconds;

    test('is of 40 ms in each second, whatever the thread', () {
      expect([owed(), it.interval.inMilliseconds], [0, 1000]);
      it
        ..spent(onMain: 2, other: 30)
        ..took(3, 45);
      expect(owed(), 2000);
      now += 1500;
      expect(owed(), 500);
      it.spent(other: 20);
      expect(owed(), 1000);
      now += 5000;
      expect(owed(), 0);
    });

    test('has 4 of them for the thread that draws the app', () {
      it.spent(onMain: 10);
      expect(owed(), 2500);
    });

    test('forgives what no phone could pay, and rests when it is warm', () {
      it.spent(other: 90000);
      expect(owed(), 6000);
      now += 12000;
      expect(owed(), 0);
      it.device(isCalm: true, isHot: false);
      expect(it.interval.inMilliseconds, 3000);
    });

    test('is over when it is too much with all that counts, several times in a row', () {
      void round(double work, double besides) {
        now += 6000;
        it
          ..took(1, work)
          ..spent(other: besides);
      }

      for (var i = 0; i < 20; i++) {
        round(200, 0);
      }
      expect([it.isOver, it.isLight], [false, true]);
      round(9000, 0); // one hiccup
      expect(it.isOver, isFalse);
      for (var i = 0; i < 20; i++) {
        round(200, 0);
      }
      expect(it.isOver, isFalse);
      for (var i = 0; i < 20; i++) {
        round(200, 60);
      }
      expect(it.isOver, isTrue);
    });
  });

  test('the picture has the size of the contract', () {
    expect(pictureSize(const Size(360, 800), 3), (width: 480, height: 1066));
    expect(pictureSize(const Size(400, 700), 1), (width: 400, height: 700)); // never more than the screen has
    expect(pictureSize(const Size(1000, 9000), 1).height, lessThanOrEqualTo(2400));
    final square = pictureSize(const Size(2000, 2000), 1);
    expect(square.width * square.height, lessThanOrEqualTo(2600000));
  });
}
