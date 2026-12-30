// The colour of each block, from the colours that the app itself gave to what it drew: the screen is never looked at. Few
// colours come out, on purpose. A text only says whether it is grey or of which family of colours, so that its exact tone
// does not tell what is written.

import 'dart:ui' show Offset;

import 'scene.dart';

/// What says nothing of what is in it.
const quiet = 0xffa0a0a0;
const _plain = 0xffffffff;

/// The colours of these [blocks], in ARGB, in the same order.
List<int> coloursOf(List<Block> blocks) {
  final out = <int>[];
  for (final (i, b) in blocks.indexed) {
    int behind() => _behind(blocks, out, i, b.area.center);
    out.add(switch (b.kind) {
      Kind.background => b.colour,
      Kind.ink => ink(behind(), b.colour),
      Kind.image => b.colour == 0 ? quiet : b.colour,
      Kind.unknown => _away(behind(), 0.12),
      Kind.quiet => quiet,
      Kind.mark => ink(behind(), 0),
      Kind.shown => behind(),
    });
  }
  return out;
}

// what is seen at `point` under the block `i`: some of the ones behind let the next ones be seen
int _behind(List<Block> blocks, List<int> colours, int i, Offset point) {
  final over = <int>[];
  var out = _plain;
  for (var j = i - 1; j >= 0; j--) {
    if (!blocks[j].area.contains(point)) continue;
    if (colours[j] >>> 24 == 0xff) {
      out = colours[j];
      break;
    }
    over.add(colours[j]);
  }
  for (final c in over.reversed) {
    out = _mix(out, c, (c >>> 24) / 255);
  }
  return out;
}

bool _isDark(int c) => (c >> 16 & 0xff) * 299 + (c >> 8 & 0xff) * 587 + (c & 0xff) * 114 < 128000;

// moved to white, when it is dark, or to black
int _away(int c, double how) => _mix(c, _isDark(c) ? 0xffffff : 0, how);

int _mix(int a, int b, double how) {
  var out = 0xff;
  for (var shift = 16; shift >= 0; shift -= 8) {
    final from = a >> shift & 0xff;
    out = out << 8 | (from + ((b >> shift & 0xff) - from) * how).round();
  }
  return out;
}

/// What a text of the colour [own] looks like over [behind]: grey, or one of six colours.
int ink(int behind, int own) {
  final channels = [own >> 16 & 0xff, own >> 8 & 0xff, own & 0xff]..sort();
  final plain = _away(behind, 0.45);
  if (own == 0 || channels.last - channels.first < 70) return plain;
  final half = (channels.last + channels.first) ~/ 2;
  // red, yellow, green, cyan, blue and purple, by which channels are above the middle
  var family = 0;
  for (final shift in const [16, 8, 0]) {
    if ((own >> shift & 0xff) > half) family |= 0xff << shift;
  }
  return _mix(plain, family, 0.35);
}
