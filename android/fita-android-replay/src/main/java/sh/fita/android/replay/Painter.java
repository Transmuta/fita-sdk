package sh.fita.android.replay;

import android.annotation.SuppressLint;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Rect;
import android.graphics.RectF;
import android.os.Build;
import android.util.Base64;
import java.io.ByteArrayOutputStream;
import java.util.List;
import java.util.Map;

/** Draws the blocks of a {@link Scene} and nothing else, and makes a WebP of them. On the recording's own thread. */
final class Painter {
    // image_rules in contract/device_replay.json
    private static final int WIDTH = 480;
    private static final int MAX_SIDE = 2400;
    private static final int MAX_PIXELS = 2_600_000;
    private static final int MAX_BYTES = 160 * 1024;
    private static final int QUALITY = 30;
    private static final int LOW_QUALITY = 5;

    private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
    private final RectF corners = new RectF();
    private final ByteArrayOutputStream bytes = new ByteArrayOutputStream(32 * 1024);
    private Bitmap picture;
    private long last;

    /** How many pixels of the picture one of the screen is. */
    static float scale(Area screen) {
        float scale = Math.min(1, (float) WIDTH / screen.width());
        scale = Math.min(scale, (float) MAX_SIDE / Math.max(screen.width(), screen.height()));
        return (float) Math.min(scale, Math.sqrt((double) MAX_PIXELS / ((double) screen.width() * screen.height())));
    }

    /**
     * The picture, as a {@code data:} address; {@code null} when it is like the last one and {@code always} is false, or
     * when it does not fit. {@code shown}: the pixels of each piece the app shows.
     */
    String paint(Scene scene, List<Palette> palettes, Map<Block, Bitmap> shown, boolean always) {
        List<Block> blocks = scene.blocks();
        int[] colours = new int[blocks.size()];
        long now = scene.screen.width() * 31L + scene.screen.height();
        for (int i = 0; i < colours.length; i++) {
            Block b = blocks.get(i);
            colours[i] = palettes.get(b.window).of(b);
            now = ((((now * 31 + colours[i]) * 31 + b.area.left) * 31 + b.area.top) * 31 + b.area.right) * 31 + b.area.bottom;
            Bitmap piece = shown.get(b);
            if (piece != null) now = now * 31 + sum(piece);
        }
        if (now == last && !always) return null;
        last = now;
        float scale = scale(scene.screen);
        Canvas canvas = canvas(Math.max(1, (int) (scene.screen.width() * scale)), Math.max(1, (int) (scene.screen.height() * scale)));
        for (int i = 0; i < colours.length; i++) draw(canvas, blocks.get(i), colours[i], shown.get(blocks.get(i)), scene.screen, scale);
        String out = webp(QUALITY);
        return out != null ? out : webp(LOW_QUALITY);
    }

    private static long sum(Bitmap piece) {
        int[] row = new int[piece.getWidth()];
        long sum = 0;
        for (int y = 0; y < piece.getHeight(); y += 2) {
            piece.getPixels(row, 0, row.length, 0, y, row.length, 1);
            for (int c : row) sum = sum * 31 + c;
        }
        return sum;
    }

    private Canvas canvas(int width, int height) {
        if (picture == null || picture.getWidth() != width || picture.getHeight() != height) {
            if (picture != null) picture.recycle();
            picture = Bitmap.createBitmap(width, height, Bitmap.Config.RGB_565); // half the memory, and no colour here needs more
        }
        Canvas canvas = new Canvas(picture);
        canvas.drawColor(0xffffffff);
        return canvas;
    }

    private void draw(Canvas canvas, Block b, int colour, Bitmap piece, Area screen, float scale) {
        corners.set((b.area.left - screen.left) * scale, (b.area.top - screen.top) * scale, (b.area.right - screen.left) * scale, (b.area.bottom - screen.top) * scale);
        paint.setColor(colour);
        if (piece != null) {
            canvas.drawBitmap(piece, new Rect(0, 0, piece.getWidth(), piece.getHeight()), corners, paint);
        } else if (b.kind == Block.INK || b.kind == Block.QUIET) {
            // what is behind a covered one, at its corners, could be of the user's
            float round = b.kind == Block.QUIET ? 0 : Math.min(6, corners.height() / 4);
            canvas.drawRoundRect(corners, round, round, paint);
        } else {
            canvas.drawRect(corners, paint);
        }
    }

    @SuppressLint("WrongConstant")
    @SuppressWarnings("deprecation") // WEBP, before Android 11
    private String webp(int quality) {
        bytes.reset();
        Bitmap.CompressFormat format = Build.VERSION.SDK_INT >= 30 ? Bitmap.CompressFormat.WEBP_LOSSY : Bitmap.CompressFormat.WEBP;
        if (!picture.compress(format, quality, bytes) || bytes.size() > MAX_BYTES) return null;
        return "data:image/webp;base64," + Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP);
    }

    void close() {
        if (picture != null) picture.recycle();
        picture = null;
    }
}
