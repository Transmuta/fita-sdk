package sh.fita.flutter.replay;

import android.annotation.SuppressLint;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.RectF;
import android.os.Build;
import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.List;
import java.util.Map;

/** Draws the blocks that Dart read, and nothing else, and makes a WebP of them. Never on the thread of the app's screen. */
final class Painter {
    // image_rules in contract/device_replay.json
    private static final int MAX_BYTES = 160 * 1024;
    private static final int QUALITY = 30;
    private static final int LOW_QUALITY = 5;
    /** Of a window protected from screenshots. */
    private static final int SECRET = 0xff303030;
    /** For each block: the four sides, the colour, and whether its corners are round. */
    private static final int EACH = 6;

    private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
    private final RectF sides = new RectF();
    private final ByteArrayOutputStream bytes = new ByteArrayOutputStream(32 * 1024);
    private Bitmap picture;
    private long last;

    /**
     * The file of the picture; {@code null} when it is like the last one and {@code always} is false, or when it does not
     * fit. {@code pieces}: what the app shows, in pixels, each over one of the blocks. When {@code isSecret}, it is one
     * dark block.
     */
    byte[] paint(int width, int height, int[] blocks, List<Map<String, Object>> pieces, boolean isSecret, boolean always) {
        long now = sum(width, height, blocks, pieces, isSecret);
        if (now == last && !always) return null;
        last = now;
        Canvas canvas = canvas(width, height);
        if (isSecret) {
            canvas.drawColor(SECRET);
        } else {
            for (int i = 0; i + EACH <= blocks.length; i += EACH) draw(canvas, blocks, i, pieces);
        }
        byte[] out = webp(QUALITY);
        return out != null ? out : webp(LOW_QUALITY);
    }

    private static long sum(int width, int height, int[] blocks, List<Map<String, Object>> pieces, boolean isSecret) {
        long sum = width * 31L + height;
        if (isSecret) return -sum;
        for (int each : blocks) sum = sum * 31 + each;
        for (Map<String, Object> piece : pieces) sum = sum * 31 + Arrays.hashCode((byte[]) piece.get("pixels"));
        return sum;
    }

    private Canvas canvas(int width, int height) {
        if (picture == null || picture.getWidth() != width || picture.getHeight() != height) {
            close();
            picture = Bitmap.createBitmap(width, height, Bitmap.Config.RGB_565); // half the memory, and no colour here needs more
        }
        Canvas canvas = new Canvas(picture);
        canvas.drawColor(0xffffffff);
        return canvas;
    }

    private void draw(Canvas canvas, int[] blocks, int at, List<Map<String, Object>> pieces) {
        sides.set(blocks[at], blocks[at + 1], blocks[at + 2], blocks[at + 3]);
        paint.setColor(blocks[at + 4]);
        if (blocks[at + 5] == 1) {
            float round = Math.min(6, sides.height() / 4);
            canvas.drawRoundRect(sides, round, round, paint);
        } else {
            canvas.drawRect(sides, paint);
        }
        for (Map<String, Object> piece : pieces) {
            if ((int) piece.get("index") * EACH == at) show(canvas, piece);
        }
    }

    private void show(Canvas canvas, Map<String, Object> piece) {
        Bitmap own = Bitmap.createBitmap((int) piece.get("width"), (int) piece.get("height"), Bitmap.Config.ARGB_8888);
        own.copyPixelsFromBuffer(ByteBuffer.wrap((byte[]) piece.get("pixels")));
        paint.setColor(0xff000000);
        canvas.drawBitmap(own, null, sides, paint);
        own.recycle();
    }

    @SuppressLint("WrongConstant")
    @SuppressWarnings("deprecation") // WEBP, before Android 11
    private byte[] webp(int quality) {
        bytes.reset();
        Bitmap.CompressFormat format = Build.VERSION.SDK_INT >= 30 ? Bitmap.CompressFormat.WEBP_LOSSY : Bitmap.CompressFormat.WEBP;
        if (!picture.compress(format, quality, bytes) || bytes.size() > MAX_BYTES) return null;
        return bytes.toByteArray();
    }

    void close() {
        if (picture != null) picture.recycle();
        picture = null;
    }
}
