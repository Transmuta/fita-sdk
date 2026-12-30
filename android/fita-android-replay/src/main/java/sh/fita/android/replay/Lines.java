package sh.fita.android.replay;

/**
 * How wide the block of a line of text is. The real width would tell how many characters a short secret has (a code, the
 * end of a card), so it grows in steps of several characters: from one character to seven or so, the block is the same.
 */
final class Lines {
    /** The step, in heights of the line. A digit takes a little under half of one. */
    private static final float STEP = 3.5f;
    /** How much of the line's height the block takes. */
    private static final float FILL = 0.62f;

    private Lines() {}

    /**
     * The block of the line that goes from {@code left} to {@code right}, inside {@code limit}. The side that stays is the
     * one the text starts at: {@code align} is -1 for the left, 1 for the right and 0 for the middle.
     */
    static Area block(int left, int top, int right, int bottom, int align, Area limit) {
        int height = bottom - top;
        int step = Math.max(1, Math.round(height * STEP));
        int width = (Math.max(right - left, 1) + step - 1) / step * step;
        int from = align < 0 ? left : align > 0 ? right - width : (left + right - width) / 2;
        int cut = Math.round(height * (1 - FILL) / 2);
        return new Area(from, top + cut, from + width, bottom - cut).in(limit);
    }
}
