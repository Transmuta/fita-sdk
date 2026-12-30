package sh.fita.scenario;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.Instrumentation;
import android.app.UiAutomation;
import android.content.Context;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.os.StrictMode;
import android.os.SystemClock;
import android.util.Base64;
import android.view.Choreographer;
import android.view.MotionEvent;
import android.view.View;
import android.view.inputmethod.InputMethodManager;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import sh.fita.android.Fita;

/**
 * The session recording on a real screen. Every screen is opened with one secret and then with another: if what is written
 * reached the picture in any way, the two pictures would not be the same. While something moves there is no second one to
 * compare with, and each picture is searched for strokes as thin as a letter's, of which the real screen has thousands.
 */
@SuppressLint({"NewApi", "ThreadConstraint"}) // a new emulator, and the thread of an instrumentation
final class ReplaySteps {
    interface Expect {
        void that(String what, boolean condition);
    }

    private static final String[] SECRETS = {"47119034", "82605517"};
    private static final long LOOK_MS = 3500; // in each screen: more than one picture, and a chunk each 3 s in the queue

    private final Instrumentation on;
    private final Expect expect;
    private final FakeFita fita;
    private final UiAutomation device;
    private final Map<String, Integer> strokes = new LinkedHashMap<>(); // of the real screen
    private final List<String> disk = Collections.synchronizedList(new ArrayList<>());
    private final int[] payAt = new int[2];
    private final Map<String, long[]> when = new LinkedHashMap<>(); // from when to when each screen was as its name says

    ReplaySteps(Instrumentation on, FakeFita fita, Expect expect) {
        this.on = on;
        this.fita = fita;
        this.expect = expect;
        device = on.getUiAutomation();
    }

    void run() throws Exception {
        on.runOnMainSync(() -> StrictMode.setThreadPolicy(new StrictMode.ThreadPolicy.Builder().detectDiskReads().detectDiskWrites().detectNetwork()
                .penaltyListener(Runnable::run, v -> {
                    for (StackTraceElement at : v.getStackTrace()) if (at.getClassName().startsWith("sh.fita.android.replay")) disk.add(v + " " + at);
                }).build()));
        for (int i = 0; i < SECRETS.length; i++) still(SECRETS[i], i == 0 ? "-a" : "-b");
        moving(SECRETS[0]);
        expect.that("close(90000): true", Fita.close(90_000));
        check();
    }

    // ----- the screens -----

    private void still(String secret, String side) throws Exception {
        ReplayActivity shop = open("shop", secret);
        look("shop" + side);
        if (side.equals("-a")) {
            tap(shop.pay);
            on.runOnMainSync(() -> shop.pay.getLocationOnScreen(payAt));
        }
        main(shop::openDialog);
        look("dialog" + side);
        main(shop.dialog::dismiss);
        main(shop::openMenu);
        look("menu" + side);
        main(shop.menu::dismiss);
        main(() -> {
            shop.field.requestFocus();
            ((InputMethodManager) shop.getSystemService(Context.INPUT_METHOD_SERVICE)).showSoftInput(shop.field, 0);
        });
        look("keyboard" + side);
        main(shop::finish);
        for (String what : new String[] {"kinds", "bottom", "keypad", "secure", "shown"}) {
            ReplayActivity a = open(what, secret);
            look(what + side);
            if (what.equals("keypad")) for (int i = 0; i < 4; i++) tap(a.key);
            if (a.radio != null) tap(a.radio);
            main(a::finish);
        }
        ReplayActivity never = open("shop", secret);
        look("pin" + side);
        tap(never.pay);
        main(never::finish);
    }

    private void moving(String secret) throws Exception {
        ReplayActivity shop = open("shop", secret);
        screen("scrolling");
        long until = SystemClock.uptimeMillis() + 5000;
        while (SystemClock.uptimeMillis() < until) {
            on.runOnMainSync(() -> shop.list.scrollListBy(37));
            SystemClock.sleep(16);
        }
        over("scrolling");
        main(shop::finish);

        ReplayActivity kinds = open("kinds", secret);
        screen("animating");
        everyFrame(5000, t -> {
            View v = kinds.moving;
            v.setTranslationX((float) Math.sin(t / 150.0) * 300);
            v.setRotation(t / 10f % 360);
            v.setScaleX(1 + (float) Math.sin(t / 200.0) / 2);
            v.setAlpha(0.5f + (float) Math.cos(t / 300.0) / 2);
        });
        over("animating");
        main(kinds::finish);

        ReplayActivity shown = open("shown", secret);
        screen("shown-moving");
        everyFrame(5000, t -> {
            // the secret goes back and forth over the piece that shows
            shown.moving.setTranslationY(-(t % 1000) / 1000f * 900);
            shown.shownText.invalidate();
        });
        over("shown-moving");
        main(shown::finish);

        screen("changing"); // from one screen to the next, with Android's own transition between them
        for (int i = 0; i < 6; i++) {
            ReplayActivity next = open(i % 2 == 0 ? "shop" : "kinds", secret);
            SystemClock.sleep(700);
            main(next::finish);
        }

        open("shop", secret);
        screen("turning");
        for (int rotation : new int[] {UiAutomation.ROTATION_FREEZE_90, UiAutomation.ROTATION_FREEZE_0, UiAutomation.ROTATION_FREEZE_270, UiAutomation.ROTATION_FREEZE_0}) {
            device.setRotation(rotation);
            SystemClock.sleep(1600);
        }
        device.setRotation(UiAutomation.ROTATION_UNFREEZE);
    }

    private ReplayActivity open(String what, String secret) {
        Intent intent = new Intent(on.getTargetContext(), ReplayActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK);
        Activity a = on.startActivitySync(intent.putExtra("what", what).putExtra("secret", secret));
        return (ReplayActivity) a;
    }

    private void main(Runnable what) {
        on.runOnMainSync(what);
        SystemClock.sleep(300);
    }

    private void screen(String name) {
        on.runOnMainSync(() -> Fita.screen(name));
        when.computeIfAbsent(name, n -> new long[] {System.currentTimeMillis(), Long.MAX_VALUE});
    }

    private void over(String name) {
        when.get(name)[1] = System.currentTimeMillis();
    }

    /** Stays on the screen, and keeps how it really is. */
    private void look(String name) throws Exception {
        screen(name);
        SystemClock.sleep(LOOK_MS);
        over(name);
        Bitmap real = device.takeScreenshot();
        if (real == null) return; // of a protected window
        Bitmap soft = real.copy(Bitmap.Config.ARGB_8888, false);
        Bitmap small = Bitmap.createScaledBitmap(soft, 480, soft.getHeight() * 480 / soft.getWidth(), true);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        small.compress(Bitmap.CompressFormat.WEBP_LOSSY, 30, out); // as the recording would, if it copied the screen
        strokes.put(name, thin(BitmapFactory.decodeByteArray(out.toByteArray(), 0, out.size()), 0, 1));
        keep(name + ".png", soft);
    }

    private interface Frame {
        void at(long millis);
    }

    private void everyFrame(long millis, Frame what) {
        long from = SystemClock.uptimeMillis();
        on.runOnMainSync(() -> Choreographer.getInstance().postFrameCallback(new Choreographer.FrameCallback() {
            @Override
            public void doFrame(long nanos) {
                long t = SystemClock.uptimeMillis() - from;
                what.at(t);
                if (t < millis) Choreographer.getInstance().postFrameCallback(this);
            }
        }));
        SystemClock.sleep(millis - 100);
    }

    private void tap(View v) {
        int[] at = new int[2];
        on.runOnMainSync(() -> v.getLocationOnScreen(at));
        long now = SystemClock.uptimeMillis();
        for (int action : new int[] {MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP}) {
            MotionEvent e = MotionEvent.obtain(now, SystemClock.uptimeMillis(), action, at[0] + v.getWidth() / 2f, at[1] + v.getHeight() / 2f, 0);
            on.sendPointerSync(e);
            e.recycle();
        }
        SystemClock.sleep(200);
    }

    // ----- what arrived -----

    private void check() throws Exception {
        Map<String, List<Bitmap>> pictures = new LinkedHashMap<>();
        Map<String, List<JSONObject>> touches = new LinkedHashMap<>();
        int bytes = 0;
        for (JSONObject chunk : fita.recording()) {
            String path = chunk.getString("path").substring(1);
            JSONArray events = chunk.getJSONArray("events");
            for (int i = 0; i < events.length(); i++) {
                JSONObject e = events.getJSONObject(i);
                String src = picture(e);
                long[] span = when.get(path);
                if (src != null && span != null && (e.getLong("timestamp") < span[0] || e.getLong("timestamp") > span[1])) continue;
                if (src != null) {
                    byte[] raw = Base64.decode(src.substring(src.indexOf(',') + 1), Base64.DEFAULT);
                    bytes = Math.max(bytes, raw.length);
                    pictures.computeIfAbsent(path, p -> new ArrayList<>()).add(BitmapFactory.decodeByteArray(raw, 0, raw.length));
                } else if (e.getInt("type") == 5 && "click rage".contains(e.getJSONObject("data").getJSONObject("payload").getString("kind"))) {
                    touches.computeIfAbsent(path, p -> new ArrayList<>()).add(e.getJSONObject("data").getJSONObject("payload"));
                }
            }
        }
        expect.that("the largest picture has " + bytes + " bytes", bytes > 0 && bytes < 60_000);
        for (String name : new String[] {"shop", "dialog", "menu", "keyboard", "kinds", "bottom", "keypad", "secure", "shown"}) {
            List<Bitmap> a = pictures.get(name + "-a");
            List<Bitmap> b = pictures.get(name + "-b");
            if (a == null || b == null) {
                expect.that(name + ": there are pictures", false);
                continue;
            }
            Bitmap one = a.get(a.size() - 1);
            Bitmap two = b.get(b.size() - 1);
            keep(name + "-a-sent.png", one);
            keep(name + "-b-sent.png", two);
            int other = different(one, two);
            expect.that(name + ": the same picture with the two secrets (" + other + " points differ)", other == 0);
            if (pictures.containsKey("shop-a") && "dialog menu keyboard".contains(name)) {
                List<Bitmap> shop = pictures.get("shop-a");
                int over = different(one, shop.get(shop.size() - 1));
                expect.that(name + ": it is there, over the shop (" + over + " points)", over > 9_000);
            }
            if (name.equals("shown")) continue;
            int real = strokes.getOrDefault(name + "-a", 0);
            int sent = thin(one, 0, 1);
            expect.that(name + ": " + sent + " strokes as thin as a letter's; the real screen has " + real, sent * 50 <= Math.max(real, 500));
        }
        for (String name : new String[] {"scrolling", "animating", "changing", "turning", "shown-moving"}) {
            List<Bitmap> all = pictures.getOrDefault(name, Collections.emptyList());
            int worst = 0;
            for (Bitmap b : all) worst = Math.max(worst, thin(b, 0, 1));
            if (!all.isEmpty()) keep(name + "-sent.png", all.get(all.size() - 1));
            expect.that(name + ": " + all.size() + " pictures, none with strokes (the worst has " + worst + ")", all.size() >= 2 && worst <= 60);
        }
        List<Bitmap> piece = pictures.getOrDefault("shown-a", Collections.emptyList());
        int written = piece.isEmpty() ? 0 : thin(piece.get(piece.size() - 1), 0.05f, 0.25f);
        expect.that("shown: what the app chose to show can be read (" + written + " strokes)", written > 200);
        expect.that("a screen that is never recorded left nothing", !pictures.containsKey("pin-a") && !pictures.containsKey("pin-b") && !touches.containsKey("pin-a"));
        expect.that("a touch on the keypad is not told", !touches.containsKey("keypad-a") && !touches.containsKey("keypad-b"));
        expect.that("a touch on the text of an option is not told", !touches.containsKey("kinds-a") && !touches.containsKey("kinds-b") && !touches.containsKey("bottom-a") && !touches.containsKey("bottom-b"));
        List<JSONObject> pay = touches.getOrDefault("shop-a", Collections.emptyList());
        float density = on.getTargetContext().getResources().getDisplayMetrics().density;
        expect.that("the touch on the button is: " + pay, pay.size() == 1 && pay.get(0).getInt("y") > payAt[1] / density && pay.get(0).getInt("y") < payAt[1] / density + 60);
        String all = fita.recording().toString();
        List<String> said = new ArrayList<>();
        for (String s : SECRETS) if (all.contains(s)) said.add(s);
        told(fita.recording(), "", said);
        expect.that("no secret is in any text of what left " + said, said.isEmpty());
        expect.that("no disk and no network on the main thread " + disk, disk.isEmpty());
    }

    private static String picture(JSONObject e) throws JSONException {
        JSONObject data = e.getJSONObject("data");
        if (e.getInt("type") == 3) return data.getJSONArray("attributes").getJSONObject(0).getJSONObject("attributes").getString("src");
        if (e.getInt("type") != 2) return null;
        return data.getJSONObject("node").getJSONArray("childNodes").getJSONObject(1).getJSONArray("childNodes").getJSONObject(1)
                .getJSONArray("childNodes").getJSONObject(0).getJSONObject("attributes").getString("src");
    }

    /**
     * How many places are of another colour, each as thick as the stroke of a letter: a photo may be of the next shade, and
     * its edge with what is around it changes with it.
     */
    private static int different(Bitmap a, Bitmap b) {
        if (a.getWidth() != b.getWidth() || a.getHeight() != b.getHeight()) return -1;
        int n = 0;
        for (int y = 0; y < a.getHeight() - 1; y++) {
            for (int x = 0; x < a.getWidth() - 1; x++) {
                if (isOther(a, b, x, y) && isOther(a, b, x + 1, y) && isOther(a, b, x, y + 1) && isOther(a, b, x + 1, y + 1)) n++;
            }
        }
        return n;
    }

    private static boolean isOther(Bitmap a, Bitmap b, int x, int y) {
        int p = a.getPixel(x, y);
        int q = b.getPixel(x, y);
        return Math.abs(Color.red(p) - Color.red(q)) + Math.abs(Color.green(p) - Color.green(q)) + Math.abs(Color.blue(p) - Color.blue(q)) > 120; // a letter is 300 away from what is behind it, or more
    }

    private static int light(int c) {
        return (Color.red(c) * 3 + Color.green(c) * 6 + Color.blue(c)) / 10;
    }

    /** How many times, along the rows, the light changes and is back within a few points: the strokes of letters. */
    private static int thin(Bitmap b, float from, float to) {
        int n = 0;
        int[] row = new int[b.getWidth()];
        for (int y = (int) (b.getHeight() * from); y < (int) (b.getHeight() * to); y += 2) {
            b.getPixels(row, 0, row.length, 0, y, row.length, 1);
            for (int x = 1; x < row.length - 7; x++) {
                int before = light(row[x - 1]);
                if (Math.abs(light(row[x + 1]) - before) < 40) continue;
                for (int w = 2; w <= 7; w++) {
                    if (Math.abs(light(row[x + w]) - before) < 15) {
                        n++;
                        x += w;
                        break;
                    }
                }
            }
        }
        return n;
    }

    /** Where the end of a secret is. The clocks and the bytes of a picture have any four digits, by chance. */
    private static void told(Object value, String at, List<String> found) throws Exception {
        if (value instanceof JSONObject) {
            for (Iterator<String> names = ((JSONObject) value).keys(); names.hasNext(); ) {
                String name = names.next();
                if (!name.equals("timestamp") && !name.equals("started_at")) told(((JSONObject) value).get(name), at + "." + name, found);
            }
        } else if (value instanceof JSONArray) {
            for (int i = 0; i < ((JSONArray) value).length(); i++) told(((JSONArray) value).get(i), at + "[" + i + "]", found);
        } else if (value instanceof List) {
            for (Object each : (List<?>) value) told(each, at, found);
        } else if (!String.valueOf(value).startsWith("data:image/")) {
            for (String s : SECRETS) if (String.valueOf(value).contains(s.substring(4))) found.add(at + " = " + value);
        }
    }

    private void keep(String name, Bitmap b) throws Exception {
        File dir = new File(on.getTargetContext().getFilesDir(), "replay");
        dir.mkdirs();
        try (FileOutputStream out = new FileOutputStream(new File(dir, name))) {
            b.compress(Bitmap.CompressFormat.PNG, 100, out);
        }
    }
}
