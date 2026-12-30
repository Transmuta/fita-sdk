package sh.fita.android.replay;

/** A rectangle of the screen, in pixels, with the sides straight: of what is turned, the box around it. */
final class Area {
    final int left;
    final int top;
    final int right;
    final int bottom;

    Area(int left, int top, int right, int bottom) {
        this.left = left;
        this.top = top;
        this.right = right;
        this.bottom = bottom;
    }

    int width() {
        return right - left;
    }

    int height() {
        return bottom - top;
    }

    boolean isEmpty() {
        return right <= left || bottom <= top;
    }

    boolean has(int x, int y) {
        return x >= left && x < right && y >= top && y < bottom;
    }

    boolean touches(Area other) {
        return left < other.right && other.left < right && top < other.bottom && other.top < bottom;
    }

    /** What the two have in common; empty when nothing. */
    Area in(Area other) {
        return new Area(Math.max(left, other.left), Math.max(top, other.top), Math.min(right, other.right), Math.min(bottom, other.bottom));
    }

    /** The smallest one with the two inside. */
    Area with(Area other) {
        return new Area(Math.min(left, other.left), Math.min(top, other.top), Math.max(right, other.right), Math.max(bottom, other.bottom));
    }

    Area wider(int by) {
        return new Area(left - by, top - by, right + by, bottom + by);
    }
}
