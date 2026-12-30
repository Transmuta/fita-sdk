package sh.fita.scenario;

import android.app.Activity;
import android.app.Dialog;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.SurfaceTexture;
import android.graphics.Typeface;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.StateListDrawable;
import android.os.Bundle;
import android.text.InputType;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.WindowManager;
import android.webkit.WebView;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.PopupWindow;
import android.widget.ProgressBar;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.Switch;
import android.widget.TextView;
import sh.fita.android.replay.FitaReplay;

/**
 * Screens with a secret in every kind of view, for the session recording's test: {@code what} is which, and {@code secret}
 * a number of eight digits, which none of the pictures that leave may show. The digits of Android's font are all of the same
 * width, so two secrets make the same screen, except for the drawing of each digit.
 */
public class ReplayActivity extends Activity {
    static final int BLUE = 0xff1f4fd8;

    String secret;
    LinearLayout page;
    ListView list;
    EditText field;
    View moving;
    Button pay;
    View key;
    View radio;
    View shown;
    TextView shownText;
    Dialog dialog;
    PopupWindow menu;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        secret = getIntent().getStringExtra("secret");
        String what = getIntent().getStringExtra("what");
        page = column(this);
        page.setBackgroundColor(0xfff4f5f7);
        page.setFitsSystemWindows(true);
        setContentView(page);
        page.addView(bar("Order " + secret), new LinearLayout.LayoutParams(-1, dp(56)));
        if (what.equals("shop")) shop();
        if (what.equals("kinds")) kinds();
        if (what.equals("bottom")) bottom();
        if (what.equals("keypad")) keypad();
        if (what.equals("shown")) shown();
        if (what.equals("secure")) {
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
            page.addView(text(secret, 40, Color.BLACK));
        }
    }

    private int dp(float v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }

    private static LinearLayout column(Context c) {
        LinearLayout out = new LinearLayout(c);
        out.setOrientation(LinearLayout.VERTICAL);
        return out;
    }

    private TextView text(String what, float size, int colour) {
        TextView t = new TextView(this);
        t.setText(what);
        t.setTextSize(size);
        t.setTextColor(colour);
        return t;
    }

    private TextView bar(String title) {
        TextView t = text(title, 20, Color.WHITE);
        t.setTypeface(Typeface.DEFAULT_BOLD);
        t.setGravity(Gravity.CENTER_VERTICAL);
        t.setPadding(dp(16), 0, 0, 0);
        t.setBackgroundColor(BLUE);
        return t;
    }

    private static GradientDrawable box(int colour, float round) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(colour);
        d.setCornerRadius(round);
        return d;
    }

    /** A picture with the secret written in it, as a photo of a document has. */
    private Bitmap photo(int side, int colour) {
        Bitmap out = Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(out);
        c.drawColor(colour);
        write(c, side / 6f);
        return out;
    }

    private void write(Canvas c, float size) {
        Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        p.setTextSize(size);
        p.setColor(Color.BLACK);
        c.drawText(secret, size / 2, c.getHeight() / 2f, p);
    }

    // ----- a shop -----

    private void shop() {
        LinearLayout tabs = new LinearLayout(this);
        tabs.setBackgroundColor(Color.WHITE);
        for (String name : new String[] {"Items", "Delivery", "Payment"}) {
            TextView tab = text(name, 15, name.equals("Items") ? BLUE : 0xff606770);
            tab.setGravity(Gravity.CENTER);
            tab.setClickable(true);
            tab.setSelected(name.equals("Items"));
            tab.setAccessibilityDelegate(new SaysTab());
            tabs.addView(tab, new LinearLayout.LayoutParams(0, dp(48), 1));
        }
        page.addView(tabs);
        list = new ListView(this);
        list.setDivider(null);
        list.setDividerHeight(dp(10));
        list.setPadding(dp(12), dp(10), dp(12), dp(10));
        list.setClipToPadding(false);
        list.setAdapter(new Rows());
        page.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));
        field = new EditText(this);
        field.setText("Coupon " + secret);
        page.addView(field, new LinearLayout.LayoutParams(-1, -2));
        pay = new Button(this);
        pay.setText("Pay " + secret);
        pay.setTextColor(Color.WHITE);
        pay.setBackground(box(BLUE, dp(8)));
        LinearLayout.LayoutParams at = new LinearLayout.LayoutParams(-1, dp(52));
        at.setMargins(dp(16), dp(8), dp(16), dp(12));
        page.addView(pay, at);
        pay.setOnClickListener(v -> {});
    }

    /** As Material's TabLayout says it. */
    private static final class SaysTab extends View.AccessibilityDelegate {
        @Override
        public void onInitializeAccessibilityNodeInfo(View host, AccessibilityNodeInfo info) {
            super.onInitializeAccessibilityNodeInfo(host, info);
            info.setClassName("androidx.appcompat.app.ActionBar$Tab");
        }
    }

    /** Two answers side by side at the bottom, from side to side: as tabs would be, and nothing says that they are. */
    private void bottom() {
        page.addView(text("Do you smoke?", 20, Color.BLACK), new LinearLayout.LayoutParams(-1, 0, 1));
        LinearLayout row = new LinearLayout(this);
        for (String name : new String[] {"Yes", "No"}) {
            boolean mine = name.equals("Yes") == isYes();
            TextView v = text(name, 15, mine ? BLUE : 0xff606770);
            v.setGravity(Gravity.CENTER);
            v.setBackgroundColor(mine ? 0xffd5e0ff : Color.WHITE);
            v.setClickable(true);
            v.setSelected(mine);
            if (radio == null) radio = v;
            row.addView(v, new LinearLayout.LayoutParams(0, dp(56), 1));
        }
        page.addView(row);
    }

    private final class Rows extends BaseAdapter {
        private final int[] colours = {0xffd9a441, 0xff4a9c6d, 0xffb5533c, 0xff5b6fb5};

        private View row() {
            LinearLayout row = new LinearLayout(ReplayActivity.this);
            row.setBackground(box(Color.WHITE, dp(10)));
            row.setPadding(dp(12), dp(12), dp(12), dp(12));
            row.addView(new ImageView(ReplayActivity.this), new LinearLayout.LayoutParams(dp(72), dp(72)));
            LinearLayout texts = column(ReplayActivity.this);
            texts.setPadding(dp(12), 0, 0, 0);
            texts.addView(text("", 16, 0xff1c1e21));
            texts.addView(text("", 13, 0xff606770));
            texts.addView(text("", 16, 0xff1b7f3b));
            row.addView(texts, new LinearLayout.LayoutParams(0, -2, 1));
            return row;
        }

        @Override
        public View getView(int i, View old, ViewGroup parent) {
            LinearLayout row = (LinearLayout) (old != null ? old : row());
            ((ImageView) row.getChildAt(0)).setImageBitmap(photo(dp(72), colours[i % colours.length]));
            LinearLayout texts = (LinearLayout) row.getChildAt(1);
            ((TextView) texts.getChildAt(0)).setText((i % 2 == 0 ? "Ceramic mug " : "Notebook, dotted ") + secret);
            ((TextView) texts.getChildAt(1)).setText("Document " + secret + ", card ending in " + secret.substring(4));
            ((TextView) texts.getChildAt(2)).setText("R$ " + secret);
            return row;
        }

        @Override
        public int getCount() {
            return 40;
        }

        @Override
        public Object getItem(int i) {
            return i;
        }

        @Override
        public long getItemId(int i) {
            return i;
        }
    }

    void openDialog() {
        dialog = new Dialog(this);
        LinearLayout inside = column(this);
        inside.setBackground(box(Color.WHITE, dp(16)));
        inside.setPadding(dp(24), dp(24), dp(24), dp(16));
        inside.addView(text("Cancel order " + secret + "?", 20, Color.BLACK));
        inside.addView(text("The refund goes to the card ending in " + secret.substring(4) + ".", 15, 0xff606770));
        Button yes = new Button(this);
        yes.setText("Cancel " + secret);
        inside.addView(yes);
        dialog.setContentView(inside);
        dialog.show();
        dialog.getWindow().setLayout(dp(320), -2);
        FitaReplay.follow(dialog.getWindow());
    }

    void openMenu() {
        LinearLayout inside = column(this);
        inside.setBackgroundColor(Color.WHITE);
        for (int i = 0; i < 4; i++) {
            TextView t = text("Copy " + secret, 16, Color.BLACK);
            t.setPadding(dp(16), dp(12), dp(16), dp(12));
            inside.addView(t);
        }
        menu = new PopupWindow(inside, dp(220), -2);
        menu.setElevation(dp(8));
        menu.showAtLocation(page, Gravity.TOP | Gravity.END, dp(8), dp(90));
    }

    // ----- every kind of view -----

    private void kinds() {
        FrameLayout frame = new FrameLayout(this);
        page.addView(frame, new LinearLayout.LayoutParams(-1, -1));
        View[] all = {
            text("Text " + secret, 18, Color.BLACK), photoView(), typed(InputType.TYPE_CLASS_TEXT),
            typed(InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_VARIATION_PASSWORD), new Drawn(this), new DrawnOver(this), new Written(this),
            check(new CheckBox(this)), check(new Switch(this)), web(), surface(), texture(), progress(), new Turned(this),
            segments(), options(),
        };
        for (int i = 0; i < all.length; i++) {
            FrameLayout.LayoutParams at = new FrameLayout.LayoutParams(dp(180), dp(84));
            at.leftMargin = dp(8 + i % 2 * 196);
            at.topMargin = dp(8 + i / 2 * 92);
            frame.addView(all[i], at);
        }
        moving = all[0];
    }

    private View photoView() {
        ImageView v = new ImageView(this);
        v.setImageBitmap(photo(dp(84), 0xffe8d8b0));
        return v;
    }

    private EditText typed(int type) {
        EditText v = new EditText(this);
        v.setInputType(type);
        v.setText(secret);
        return v;
    }

    private View check(android.widget.CompoundButton v) {
        v.setText(secret);
        v.setChecked(isYes());
        return v;
    }

    // the two secrets give different answers
    private boolean isYes() {
        return secret.charAt(0) < '5';
    }

    private View segments() {
        RadioGroup group = new RadioGroup(this);
        group.setOrientation(LinearLayout.HORIZONTAL);
        for (String each : new String[] {"Yes", "No"}) {
            RadioButton v = new RadioButton(this);
            radio = v;
            v.setId(View.generateViewId());
            v.setText(each);
            v.setButtonDrawable(null);
            StateListDrawable look = new StateListDrawable();
            look.addState(new int[] {android.R.attr.state_checked}, new ColorDrawable(0xff1f4fd8));
            look.addState(new int[0], new ColorDrawable(0xffe0e4ea));
            v.setBackground(look);
            group.addView(v, new RadioGroup.LayoutParams(0, -1, 1));
            if (each.equals("Yes") == isYes()) group.check(v.getId());
        }
        return group;
    }

    private View options() {
        LinearLayout list = column(this);
        for (String each : new String[] {"Yes", "No"}) {
            TextView v = text(each, 16, Color.BLACK);
            v.setClickable(true);
            v.setSelected(each.equals("Yes") == isYes());
            v.setBackgroundColor(v.isSelected() ? 0xffd9a441 : 0xffe0e4ea);
            list.addView(v, new LinearLayout.LayoutParams(-1, dp(36)));
        }
        return list;
    }

    private View progress() {
        ProgressBar v = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        v.setProgress(Integer.parseInt(secret.substring(0, 2)));
        return v;
    }

    private View web() {
        WebView v = new WebView(this);
        v.loadData("<h1>" + secret + "</h1>", "text/html", "utf-8");
        return v;
    }

    private void paint(Canvas c) {
        if (c == null) return;
        c.drawColor(Color.WHITE);
        write(c, dp(24));
    }

    private View surface() {
        SurfaceView v = new SurfaceView(this);
        v.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override
            public void surfaceCreated(SurfaceHolder holder) {
                Canvas c = holder.lockCanvas();
                paint(c);
                holder.unlockCanvasAndPost(c);
            }

            @Override
            public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

            @Override
            public void surfaceDestroyed(SurfaceHolder holder) {}
        });
        return v;
    }

    private View texture() {
        TextureView v = new TextureView(this);
        v.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
            @Override
            public void onSurfaceTextureAvailable(SurfaceTexture texture, int width, int height) {
                Surface s = new Surface(texture);
                Canvas c = s.lockCanvas(null);
                paint(c);
                s.unlockCanvasAndPost(c);
                s.release();
            }

            @Override
            public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int width, int height) {}

            @Override
            public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) {
                return true;
            }

            @Override
            public void onSurfaceTextureUpdated(SurfaceTexture texture) {}
        });
        return v;
    }

    /** The app's own view, which draws the secret. */
    private final class Drawn extends View {
        Drawn(Context c) {
            super(c);
        }

        @Override
        protected void onDraw(Canvas c) {
            c.drawColor(0xffd8ecff);
            write(c, dp(28));
        }
    }

    /** A container that writes over its children. */
    private final class DrawnOver extends FrameLayout {
        DrawnOver(Context c) {
            super(c);
            addView(text("child", 14, Color.GRAY));
        }

        @Override
        protected void dispatchDraw(Canvas c) {
            super.dispatchDraw(c);
            write(c, dp(28));
        }
    }

    /** One that receives what is typed without being an {@code EditText}. */
    private final class Written extends TextView {
        Written(Context c) {
            super(c);
            setText(secret);
        }

        @Override
        public boolean onCheckIsTextEditor() {
            return true;
        }
    }

    /** A text turned and larger than its place. */
    private final class Turned extends FrameLayout {
        Turned(Context c) {
            super(c);
            TextView t = text(secret, 22, Color.RED);
            t.setRotation(20);
            t.setScaleX(1.3f);
            t.setTranslationX(dp(30));
            addView(t);
        }
    }

    // ----- a keypad of the app's -----

    private void keypad() {
        page.addView(text("Type your code", 20, Color.BLACK));
        String[] keys = {"1", "2", "3", "4", "5", "6", "7", "8", "9", "", "0", "⌫"};
        for (int row = 0; row < 4; row++) {
            LinearLayout line = new LinearLayout(this);
            for (int i = 0; i < 3; i++) {
                TextView k = text(keys[row * 3 + i], 28, Color.BLACK);
                k.setGravity(Gravity.CENTER);
                k.setClickable(true);
                line.addView(k, new LinearLayout.LayoutParams(0, dp(80), 1));
                if (keys[row * 3 + i].equals("5")) key = k;
            }
            page.addView(line);
        }
    }

    // ----- a piece the app shows -----

    private void shown() {
        LinearLayout piece = column(this);
        piece.setBackgroundColor(0xffffe9c7);
        piece.setTag("fita-show");
        shownText = text("Free delivery this week", 22, Color.BLACK);
        piece.addView(shownText);
        field = typed(InputType.TYPE_CLASS_TEXT);
        piece.addView(field);
        TextView covered = text(secret, 22, Color.BLACK);
        covered.setTag("fita-cover");
        piece.addView(covered);
        page.addView(piece, new LinearLayout.LayoutParams(-1, dp(220)));
        shown = piece;
        page.addView(text(secret, 30, Color.BLACK));
        moving = new Drawn(this);
        page.addView(moving, new LinearLayout.LayoutParams(-1, dp(60)));
    }
}
