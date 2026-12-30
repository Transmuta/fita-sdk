package sh.fita.android.replay;

/**
 * One flat piece of the picture. The picture is made only of these, drawn one over the other: nothing on the screen is
 * copied into it, except a {@link #SHOWN} piece, which the app chose.
 */
final class Block {
    /** The background of something: the colour most of it has. */
    static final int BACKGROUND = 0;
    /** A line of text or an icon: a colour that stands out from what is behind. */
    static final int INK = 1;
    /** An image: its colours, all together. */
    static final int IMAGE = 2;
    /** What draws itself, and nobody knows what: a shade of what most of it has. */
    static final int UNKNOWN = 3;
    /** A field, a key, a switch, a web page, a video: always the same grey, which says nothing of what is in it. */
    static final int QUIET = 4;
    /** What darkens everything behind a dialog. */
    static final int SHADE = 5;
    /** A window that is protected from screenshots. */
    static final int SECRET = 6;
    /** The mark under the selected tab. */
    static final int MARK = 7;
    /** What the app chose to show, as it is on the screen. */
    static final int SHOWN = 8;

    final int kind;
    final Area area;
    /** The window it is in. */
    final int window;
    /** The colour, when it is known without looking at the screen; 0 when not. */
    final int colour;

    Block(int kind, Area area, int window, int colour) {
        this.kind = kind;
        this.area = area;
        this.window = window;
        this.colour = colour;
    }
}
