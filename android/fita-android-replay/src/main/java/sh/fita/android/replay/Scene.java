package sh.fita.android.replay;

import java.util.ArrayList;
import java.util.List;

/**
 * What was on the screen at one moment, as flat blocks, from back to front. No text is here, nor how long one is: only
 * where each thing was.
 */
final class Scene {
    /** Past this, what comes is not drawn, and so not seen. */
    private static final int MAX_BLOCKS = 1500;

    /** The whole screen of the app, in pixels. */
    final Area screen;
    final float density;
    final long at;
    /** How many drawings there had been ({@link Windows#drawn}). */
    final long drawn;
    /** The windows, in the order they are drawn. */
    final List<Area> windows = new ArrayList<>();
    final List<Keypads.Key> keys = new ArrayList<>();
    /** What draws itself and is big enough to be a keypad. */
    private final List<Area> closed = new ArrayList<>();
    private List<Block> blocks = new ArrayList<>();
    private List<Area> pads = new ArrayList<>();

    Scene(Area screen, float density, long at, long drawn) {
        this.screen = screen;
        this.density = density;
        this.at = at;
        this.drawn = drawn;
    }

    int dp(float pixels) {
        return Math.round(pixels / density);
    }

    int pixels(float dp) {
        return Math.round(dp * density);
    }

    List<Block> blocks() {
        return blocks;
    }

    /** {@code false}: there is no room for more. */
    boolean add(int kind, Area area, int colour) {
        if (area.isEmpty()) return true;
        if (blocks.size() >= MAX_BLOCKS) return false;
        blocks.add(new Block(kind, area, windows.size() - 1, colour));
        return true;
    }

    boolean isFull() {
        return blocks.size() >= MAX_BLOCKS;
    }

    /** Where nobody knows what is touched: a web page, a game, a keypad in a drawing. */
    void close(Area area) {
        if (area.width() >= pixels(96) && area.height() >= pixels(96)) closed.add(area);
    }

    /** Something to pick, and where a touch would say which one was. */
    void pick(Area area) {
        if (area.isEmpty()) return;
        add(Block.QUIET, area, 0);
        hush(area);
    }

    /** A touch there would say what the user answered. */
    void hush(Area area) {
        if (!area.isEmpty()) closed.add(area);
    }

    /** After all of it is here: the keypads lose what is in them, and get their keys, all alike. */
    void end() {
        pads = Keypads.find(keys);
        if (pads.isEmpty()) return;
        List<Block> kept = new ArrayList<>();
        for (Block b : blocks) if (b.kind == Block.SHADE || !isIn(pads, b.area)) kept.add(b);
        blocks = kept;
        int window = windows.size() - 1;
        for (Keypads.Key k : keys) if (isIn(pads, k.area)) blocks.add(new Block(Block.QUIET, k.area.wider(-pixels(4)), window, 0));
    }

    private static boolean isIn(List<Area> areas, Area a) {
        for (Area each : areas) {
            if (a.left >= each.left && a.top >= each.top && a.right <= each.right && a.bottom <= each.bottom) return true;
        }
        return false;
    }

    /** May where the finger went down be told? {@code x} and {@code y} in pixels. */
    boolean mayTell(int x, int y) {
        for (Area pad : pads) if (pad.wider(pixels(8)).has(x, y)) return false;
        for (Area each : closed) if (each.has(x, y)) return false;
        return true;
    }

    /** What the app chose to show is covered after all: a block like any other. */
    void coverShown() {
        List<Block> out = new ArrayList<>();
        for (Block b : blocks) out.add(b.kind == Block.SHOWN ? new Block(Block.UNKNOWN, b.area, b.window, 0) : b);
        blocks = out;
    }

    /** Is {@code area} over a piece that shows? */
    boolean isOverShown(Area area) {
        for (Block b : blocks) if (b.kind == Block.SHOWN && b.window == windows.size() - 1 && b.area.touches(area)) return true;
        return false;
    }

    boolean hasShown() {
        for (Block b : blocks) if (b.kind == Block.SHOWN) return true;
        return false;
    }
}
