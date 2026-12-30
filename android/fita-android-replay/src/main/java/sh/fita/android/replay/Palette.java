package sh.fita.android.replay;

/**
 * The colour of each block, from a small copy of the window: one point every few dp, so a letter is a point or none. It
 * lives in one buffer, used again for each picture and never written anywhere.
 *
 * <p>Few colours come out, on purpose. A text only says whether it is grey or of which family of colours, so that neither
 * how much ink it has nor its exact tone tells what is written.
 */
final class Palette {
    static final int QUIET = 0xffa0a0a0;
    static final int SECRET = 0xff303030;
    private static final int PLAIN = 0xffffffff;
    private static final int MANY = 400; // points looked at for one block

    private final int[] points;
    private final int width;
    private final int height;
    private final float perPixelX;
    private final float perPixelY;
    private final int left;
    private final int top;
    private static final int[] VOTES = new int[32 * 32 * 32]; // only the recording's thread is here

    /** {@code points}: {@code null} when the window could not be looked at. {@code window}: where it is on the screen. */
    Palette(int[] points, int width, int height, Area window) {
        this.points = points;
        this.width = width;
        this.height = height;
        left = window.left;
        top = window.top;
        perPixelX = window.width() == 0 ? 0 : (float) width / window.width();
        perPixelY = window.height() == 0 ? 0 : (float) height / window.height();
    }

    int of(Block b) {
        switch (b.kind) {
            case Block.QUIET:
                return QUIET;
            case Block.SECRET:
                return SECRET;
            case Block.SHADE:
                return b.colour;
            case Block.IMAGE:
                return points == null ? QUIET : average(b.area);
            case Block.UNKNOWN:
                return away(behind(b), 0.12f);
            case Block.INK:
                return ink(behind(b), b.colour != 0 ? b.colour : farthest(b.area, behind(b)));
            case Block.MARK:
                return ink(behind(b), 0);
            case Block.SHOWN:
                return behind(b);
            default:
                return most(b);
        }
    }

    // the point of the copy where a pixel of the screen is, kept inside it
    private int x(int pixel) {
        return Math.max(0, Math.min(width - 1, (int) ((pixel - left) * perPixelX)));
    }

    private int y(int pixel) {
        return Math.max(0, Math.min(height - 1, (int) ((pixel - top) * perPixelY)));
    }

    private interface Look {
        void at(int colour);
    }

    private void look(Area a, Look look) {
        int x0 = x(a.left);
        int x1 = x(a.right - 1);
        int y0 = y(a.top);
        int y1 = y(a.bottom - 1);
        int step = 1;
        while ((long) ((x1 - x0) / step + 1) * ((y1 - y0) / step + 1) > MANY) step++;
        for (int y = y0; y <= y1; y += step) for (int x = x0; x <= x1; x += step) look.at(points[y * width + x]);
    }

    private int behind(Block b) {
        int most = most(b);
        return most == 0 ? PLAIN : most;
    }

    /** The colour most of the block has; 0 when there is nothing to see in it, as around a dialog. In one of 32 tones for each channel. */
    private int most(Block b) {
        if (points == null) return b.kind == Block.BACKGROUND && b.colour != 0 ? whole(id(b.colour)) : PLAIN;
        int[] best = new int[2]; // which, and how many votes
        int[] seen = new int[MANY];
        int[] n = new int[1];
        look(b.area, c -> {
            if (c >>> 24 < 128) return;
            int id = id(c);
            if (n[0] < MANY) seen[n[0]++] = id;
            if (++VOTES[id] > best[1]) {
                best[0] = id;
                best[1] = VOTES[id];
            }
        });
        for (int i = 0; i < n[0]; i++) VOTES[seen[i]] = 0;
        return best[1] == 0 ? 0 : whole(best[0]);
    }

    private static int id(int c) {
        return (c >> 9 & 0x7c00) | (c >> 6 & 0x3e0) | (c >> 3 & 0x1f);
    }

    private static int whole(int id) {
        return 0xff000000 | tone(id >> 10) << 16 | tone(id >> 5) << 8 | tone(id);
    }

    private static int tone(int five) {
        return (five & 0x1f) * 255 / 31;
    }

    private int average(Area a) {
        long[] sum = new long[4];
        look(a, c -> {
            sum[0] += c >> 16 & 0xff;
            sum[1] += c >> 8 & 0xff;
            sum[2] += c & 0xff;
            sum[3]++;
        });
        // 16 tones: what is in the middle of the image hardly moves it
        return 0xff000000 | (coarse(sum[0] / sum[3]) << 16) | (coarse(sum[1] / sum[3]) << 8) | coarse(sum[2] / sum[3]);
    }

    private static int coarse(long channel) {
        return (int) channel / 16 * 17;
    }

    private int farthest(Area a, int from) {
        if (points == null) return 0;
        int[] best = {0, -1};
        look(a, c -> {
            int far = Math.abs((c >> 16 & 0xff) - (from >> 16 & 0xff)) + Math.abs((c >> 8 & 0xff) - (from >> 8 & 0xff)) + Math.abs((c & 0xff) - (from & 0xff));
            if (far > best[1]) {
                best[0] = c;
                best[1] = far;
            }
        });
        return best[0];
    }

    private static boolean isDark(int c) {
        return (c >> 16 & 0xff) * 299 + (c >> 8 & 0xff) * 587 + (c & 0xff) * 114 < 128_000;
    }

    /** {@code c} moved to white, when it is dark, or to black. */
    private static int away(int c, float how) {
        return mix(c, isDark(c) ? 0xffffff : 0, how);
    }

    private static int mix(int a, int b, float how) {
        int out = 0xff;
        for (int shift = 16; shift >= 0; shift -= 8) {
            int from = a >> shift & 0xff;
            out = out << 8 | Math.round(from + ((b >> shift & 0xff) - from) * how);
        }
        return out;
    }

    /** What a text of the colour {@code seen} looks like over {@code behind}: grey, or one of six colours. */
    static int ink(int behind, int seen) {
        int r = seen >> 16 & 0xff;
        int g = seen >> 8 & 0xff;
        int b = seen & 0xff;
        int max = Math.max(r, Math.max(g, b));
        int min = Math.min(r, Math.min(g, b));
        if (max - min < 70) return away(behind, 0.45f);
        int half = (max + min) / 2;
        // red, yellow, green, cyan, blue and purple, by which channels are above the middle
        int family = (r > half ? 0xff0000 : 0) | (g > half ? 0xff00 : 0) | (b > half ? 0xff : 0);
        return mix(away(behind, 0.45f), family, 0.35f);
    }
}
