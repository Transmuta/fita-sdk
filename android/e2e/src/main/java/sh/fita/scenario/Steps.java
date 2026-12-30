package sh.fita.scenario;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;
import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import androidx.fragment.app.DialogFragment;
import com.shop.checkout.Native;
import com.shop.checkout.Payment;
import okhttp3.Call;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import org.json.JSONObject;
import sh.fita.android.Fita;
import sh.fita.android.FitaOptions;
import sh.fita.android.androidx.FitaScreens;
import sh.fita.android.ndk.FitaNdk;
import sh.fita.android.okhttp.FitaInterceptor;
import sh.fita.android.replay.FitaReplay;
import sh.fita.android.timber.FitaTree;
import timber.log.Timber;

/**
 * The steps of the end-to-end test (e2e/README.md, "On mobile"), run inside the app through instrumentation:
 *
 * <pre>
 * adb shell am instrument -w -e step scenario -e key fita_br_pub_… -e host http://127.0.0.1:… \
 *     -e release run… sh.fita.scenario/.Steps
 * </pre>
 *
 * Each step checks the SDK's answer and ends with {@code ok=true} only if all of them were the expected ones.
 * The app turns the SDK on the way a customer's app would: on the main thread, with the app's {@code Context}.
 */
public class Steps extends Instrumentation {
    private Bundle args = new Bundle();
    private final StringBuilder log = new StringBuilder();
    private boolean ok = true;

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        if (arguments != null) args = arguments;
        start();
    }

    private void expect(String what, boolean condition) {
        log.append(condition ? "✓ " : "✕ ").append(what).append('\n');
        if (!condition) ok = false;
    }

    private static Map<String, Object> map(Object... pairs) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i + 1 < pairs.length; i += 2) m.put((String) pairs[i], pairs[i + 1]);
        return m;
    }

    private void init() {
        final FitaOptions options = new FitaOptions()
                .key(args.getString("key"))
                .host(args.getString("host"));
        // in the minified app, the version is the app's own (the versionName), as in a customer's app
        if (!args.getString("release", "").isEmpty()) options.release(args.getString("release"));
        final boolean[] nativeOn = new boolean[1];
        final boolean[] screensOn = new boolean[1];
        runOnMainSync(() -> {
            Fita.init(getTargetContext(), options);
            nativeOn[0] = FitaNdk.install();
            screensOn[0] = FitaScreens.install();
            Timber.plant(new FitaTree());
        });
        expect("native crash recording is on", nativeOn[0]);
        expect("the screens of Fragments and Navigation are on", screensOn[0]);
    }

    @Override
    public void onStart() {
        String step = args.getString("step", "");
        try {
            switch (step) {
                case "scenario":
                    scenario();
                    break;
                case "crash":
                    crash();
                    return;
                case "reopen":
                    reopen();
                    break;
                case "contract":
                    contract();
                    break;
                case "mute":
                    mute();
                    break;
                case "screens":
                    screens();
                    break;
                case "traces":
                    traces();
                    break;
                case "traces-offline":
                    tracesOffline();
                    break;
                case "replay":
                    replay();
                    break;
                case "flags-arrive":
                    flagsArrive();
                    break;
                case "flags-offline":
                    flagsOffline();
                    break;
                case "minified":
                    minified();
                    break;
                case "native":
                    nativeCrash(args.getString("case", "null"));
                    break;
                default:
                    expect("known step: " + step, false);
            }
        } catch (Throwable e) {
            expect("the step ran without an error: " + e, false);
        }
        Bundle result = new Bundle();
        result.putString("ok", Boolean.toString(ok));
        result.putString("steps", "\n" + log);
        finish(ok ? Activity.RESULT_OK : Activity.RESULT_CANCELED, result);
    }

    private void scenario() {
        String release = args.getString("release", "");
        // 1. init with the public key, the host and the run
        init();
        // 2. before the flags arrive, the fallback; then, ready
        expect("flag('new-checkout', false) before the flags: false", !Fita.flag("new-checkout", false));
        expect("ready(5000): true", Fita.ready(5000));
        // 3. the user, and their flags
        Fita.identify("u_4932", map("email", "ana@example.com", "company", "Shop X"));
        expect("ready(5000) after identify: true", Fita.ready(5000));
        // 4. the flag marked for mobile turns on; the server one does not arrive
        expect("flag('new-checkout', false): true", Fita.flag("new-checkout", false));
        expect("flag('internal-limit', false): false", !Fita.flag("internal-limit", false));
        // 5. the checkout screen, through the Activity
        Intent intent = new Intent(getTargetContext(), CheckoutActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Activity checkout = startActivitySync(intent);
        waitForIdleSync();
        expect("the checkout screen opened", checkout != null);
        // 6. the event, the log with what must not leave and the error with a cause
        Fita.track("purchased", map("revenue", 129.9, "order", 88231));
        Fita.info("charging order", map("order", 88231, "password", "must-not-leak", "cpf", "529.982.247-25"));
        RuntimeException error = new RuntimeException("gateway down " + release, new IllegalStateException("database timeout"));
        expect("captureError returns the event id", Fita.captureError(error, map("order", 88231)) != null);
        // 7. the log the SDK catches by itself: the app's Timber
        Timber.i("order 88231 confirmed");
        if (checkout != null) runOnMainSync(checkout::finish);
        // 8. a call to the app's API carries the traceparent, with the device's mark (contract/browser.json)
        traceparent();
        // 9. close
        expect("close(10000): true", Fita.close(10000));
    }

    /** The app's API is a fake server on the device itself: it answers 200 and tells what it received. */
    private void traceparent() {
        String received;
        String prefix;
        try (ServerSocket api = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            api.setSoTimeout(5000);
            final String[] header = new String[1];
            Thread server = new Thread(() -> {
                try (Socket s = api.accept()) {
                    BufferedReader in = new BufferedReader(new InputStreamReader(s.getInputStream(), StandardCharsets.UTF_8));
                    String line;
                    while ((line = in.readLine()) != null && !line.isEmpty()) {
                        if (line.toLowerCase(Locale.ROOT).startsWith("traceparent:")) header[0] = line.substring(12).trim();
                    }
                    s.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".getBytes(StandardCharsets.UTF_8));
                } catch (IOException e) {
                    // without the header, the check below fails
                }
            });
            server.start();
            OkHttpClient http = new OkHttpClient.Builder().addInterceptor(new FitaInterceptor("127.0.0.1")).build();
            Request request = new Request.Builder().url("http://127.0.0.1:" + api.getLocalPort() + "/api/order").build();
            try (Response r = http.newCall(request).execute()) {
                expect("the app's API answered 200", r.code() == 200);
            }
            server.join(5000);
            received = header[0];
            prefix = new JSONObject(new String(asset("browser.json"), StandardCharsets.UTF_8)).getString("span_id_prefix");
        } catch (Exception e) {
            expect("the call to the app's API: " + e, false);
            return;
        }
        expect("the app's API received the traceparent with the device's mark: " + received,
                received != null && received.matches("00-[0-9a-f]{32}-" + prefix + "[0-9a-f]{8}-01"));
    }

    private byte[] asset(String name) throws IOException {
        try (InputStream in = getContext().getAssets().open(name)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        }
    }

    /** The error escapes on the main thread, as in a real app: the process ends here. */
    private void crash() {
        final String release = args.getString("release", "");
        init();
        new Handler(Looper.getMainLooper()).post(() -> {
            throw new IllegalStateException("unhandled crash " + release);
        });
        try {
            Thread.sleep(30_000);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        // if it got here, the app did not close
        Bundle result = new Bundle();
        result.putString("ok", "false");
        result.putString("steps", "the app did not close with the error that escaped");
        finish(Activity.RESULT_CANCELED, result);
    }

    /** The next launch: the SDK sends the error kept on the device. */
    private void reopen() throws InterruptedException {
        init();
        // the native crash record goes to the queue on a thread of the SDK, and leaves the folder
        File records = new File(getTargetContext().getNoBackupFilesDir(), "fita/native");
        long until = System.currentTimeMillis() + 5000;
        while (count(records) > 0 && System.currentTimeMillis() < until) Thread.sleep(50);
        expect("no crash record stayed on the device", count(records) == 0);
        expect("close(10000): true (the saved error left)", Fita.close(10000));
    }

    private static int count(File dir) {
        String[] names = dir.list();
        return names == null ? 0 : names.length;
    }

    /**
     * A mute Fita: it accepts the connection and never answers. The app's launch and the calls, on the main
     * thread, cannot wait for it.
     */
    private void mute() throws Exception {
        try (ServerSocket fita = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))) {
            args.putString("host", "http://127.0.0.1:" + fita.getLocalPort());
            long[] ms = new long[2];
            long start = SystemClock.elapsedRealtime();
            init();
            ms[0] = SystemClock.elapsedRealtime() - start;
            runOnMainSync(() -> {
                long first = SystemClock.elapsedRealtime();
                Fita.identify("u_4932", map("email", "ana@example.com"));
                Fita.flag("new-checkout", false);
                Fita.track("purchased", map("revenue", 129.9));
                Fita.screen("checkout");
                Fita.error("no answer", map("order", 88231));
                Fita.captureError(new RuntimeException("no answer"));
                ms[1] = SystemClock.elapsedRealtime() - first;
            });
            // with slack for the emulator: waiting for the network would take 10 s
            expect("with a mute Fita, init took " + ms[0] + " ms", ms[0] < 1500);
            expect("and the calls on the main thread, " + ms[1] + " ms", ms[1] < 500);
            expect("the mute Fita received the connection", fita.accept() != null);
        }
    }

    private <T extends Activity> T open(Class<T> screen) {
        Activity a = startActivitySync(new Intent(getTargetContext(), screen).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        waitForIdleSync();
        return screen.cast(a);
    }

    private void onMain(Runnable what) {
        runOnMainSync(what);
        waitForIdleSync();
        SystemClock.sleep(300); // what a Fragment posts, and the return of the Activity behind
        waitForIdleSync();
    }

    /** Which screens arrive, and in which order, from an app with Fragments and Navigation. */
    private void screens() throws Exception {
        try (FakeFita fita = new FakeFita()) {
            args.putString("host", fita.host());
            init();
            ActivityMonitor again = addMonitor(ShopActivity.class.getName(), null, false);
            ShopActivity shop = open(ShopActivity.class);
            Bundle order = new Bundle();
            order.putString("id", "88231");
            order.putString("tab", "items");
            onMain(() -> shop.nav().navigate(R.id.order, order));
            onMain(() -> shop.nav().navigate(R.id.coupon));
            onMain(() -> shop.nav().popBackStack());
            onMain(() -> shop.nav().navigate(R.id.help));
            // another device orientation: the Activity and its Fragments are created again
            onMain(shop::recreate);
            Activity[] turned = {again.getLastActivity()};
            expect("the Activity was created again", turned[0] != null && turned[0] != shop);
            onMain(() -> ((ShopActivity) turned[0]).nav().popBackStack());
            // another Activity over it, and back
            Activity checkout = open(CheckoutActivity.class);
            onMain(checkout::finish);
            // Fragments the app itself changes
            ShopActivity.SearchActivity search = open(ShopActivity.SearchActivity.class);
            onMain(search::results);
            onMain(search::coupon);
            onMain(() -> ((DialogFragment) search.getSupportFragmentManager().findFragmentByTag("coupon")).dismiss());
            onMain(() -> search.getSupportFragmentManager().popBackStack());
            expect("close(10000): true", Fita.close(10000));
            expect("the screens, in order: " + fita.screens(), Arrays.asList("/orders", "/orders/{id}", "/help-center", "/orders/{id}", "/checkout",
                    "/orders/{id}", "/search", "/search-result", "/search").equals(fita.screens()));
            expect("the order's id did not leave", !fita.all().contains("88231"));
        }
    }

    /** The device's traces: how long the screens took, and the requests, with why each one had no answer. */
    private void traces() throws Exception {
        try (FakeFita fita = new FakeFita(); ServerSocket plain = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))) {
            args.putString("host", fita.host());
            init();
            ShopActivity shop = open(ShopActivity.class); // the first one: no screen to come from
            Bundle order = new Bundle();
            order.putString("id", "88231");
            onMain(() -> shop.nav().navigate(R.id.order, order));
            onMain(() -> shop.nav().navigate(R.id.coupon)); // a dialog
            onMain(() -> shop.nav().popBackStack());
            Activity checkout = open(CheckoutActivity.class);
            SystemClock.sleep(300);
            onMain(checkout::finish); // back to one that was there
            ShopActivity.SearchActivity search = open(ShopActivity.SearchActivity.class);
            onMain(search::results);

            OkHttpClient http = new OkHttpClient.Builder().addInterceptor(new FitaInterceptor("127.0.0.1")).build();
            call(http, fita.host() + "/shop/orders?token=qwerty");
            call(http, "https://no-such.example/dns");
            // what answers is not TLS
            Thread server = new Thread(() -> {
                try (Socket s = plain.accept()) {
                    s.getOutputStream().write("this is no TLS\r\n".getBytes(StandardCharsets.UTF_8));
                    s.getOutputStream().flush();
                    SystemClock.sleep(200);
                } catch (IOException e) {
                    // the check below fails
                }
            });
            server.start();
            call(http.newBuilder().retryOnConnectionFailure(false).build(), "https://127.0.0.1:" + plain.getLocalPort() + "/tls");
            server.join(5000);
            plain.close();
            call(http, "http://127.0.0.1:" + plain.getLocalPort() + "/gone");
            try (ServerSocket mute = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))) {
                String slow = "http://127.0.0.1:" + mute.getLocalPort();
                call(http.newBuilder().readTimeout(300, TimeUnit.MILLISECONDS).build(), slow + "/slow");
                Call given = http.newCall(new Request.Builder().url(slow + "/given-up").build());
                new Handler(Looper.getMainLooper()).postDelayed(given::cancel, 300);
                try (Response r = given.execute()) {
                    expect("the call was canceled", false);
                } catch (IOException e) {
                    // what the check below is about
                }
            }
            expect("close(10000): true", Fita.close(10000));

            List<String> screens = new ArrayList<>();
            List<String> requests = new ArrayList<>();
            boolean sane = true;
            for (JSONObject span : fita.spans()) {
                long ms = FakeFita.millis(span);
                if (FakeFita.attribute(span, "fita.action").equals("screen")) {
                    screens.add(FakeFita.attribute(span, "fita.page"));
                    log.append("  ").append(span.getString("name")).append(' ').append(ms).append(" ms\n");
                    sane &= ms > 0 && ms < 5000;
                } else {
                    requests.add(span.getString("name") + " " + FakeFita.attribute(span, "http.response.status_code") + FakeFita.attribute(span, "error.type"));
                }
            }
            expect("the screens that were drawn: " + screens, Arrays.asList("/orders/{id}", "/checkout", "/search", "/search-result").equals(screens));
            expect("each one in a time that makes sense", sane);
            expect("the requests: " + requests, Arrays.asList("GET /shop/orders 200", "GET /dns dns", "GET /tls tls", "GET /gone network",
                    "GET /slow timeout", "GET /given-up abort").equals(requests));
            expect("nothing personal left", !fita.all().contains("/88231") && !fita.all().contains("qwerty"));
        }
    }

    /** In airplane mode. */
    private void tracesOffline() throws Exception {
        try (FakeFita fita = new FakeFita()) {
            args.putString("host", fita.host());
            init();
            call(new OkHttpClient.Builder().addInterceptor(new FitaInterceptor()).build(), "https://no-such.example/plane");
            expect("close(10000): true", Fita.close(10000));
            List<JSONObject> spans = fita.spans();
            expect("one request, and the kind is offline", spans.size() == 1 && FakeFita.attribute(spans.get(0), "error.type").equals("offline"));
        }
    }

    private static void call(OkHttpClient http, String url) {
        try (Response r = http.newCall(new Request.Builder().url(url).build()).execute()) {
            r.body().string();
        } catch (IOException e) {
            // the span says why
        }
    }

    /** The flags arrive, and the process dies at that moment. */
    private void flagsArrive() throws Exception {
        try (FakeFita fita = new FakeFita()) {
            args.putString("host", fita.host());
            init();
            if (Fita.ready(10_000)) Process.killProcess(Process.myPid());
            expect("the flags arrived", false);
        }
    }

    /** The next launch, with nobody on the other side. */
    private void flagsOffline() {
        init();
        expect("the device has the flags from last time", Fita.ready(0) && Fita.flag("new-checkout", false));
    }

    /** The app with R8: the error comes from a class of the app, with the names shrunk. */
    private void minified() {
        init();
        String run = args.getString("run", "");
        String id = null;
        try {
            new Payment().charge(run);
        } catch (RuntimeException e) {
            expect("R8 shrank the error's name: " + e.getClass().getName(), !e.getClass().getName().contains("InsufficientFunds"));
            id = Fita.captureError(e);
        }
        expect("captureError returns the event id", id != null);
        expect("close(10000): true", Fita.close(10000));
    }

    /** The native code closes the app: the process ends here, except in a case the app itself fixes. */
    private void nativeCrash(final String name) throws InterruptedException {
        // "skipped+abort": the app recovers from the first error with one user, and crashes on the second with another
        final String[] cases = name.split("\\+");
        boolean recovers = Arrays.asList("fixed", "skipped", "open").contains(cases[0]);
        if (recovers) Native.prepare(cases[0]);
        init();
        Fita.identify(recovers ? "u_1" : "u_4932");
        Fita.screen("checkout");
        if (recovers) {
            for (int i = 0; i < 3; i++) Native.charge(cases[0]);
            runOnMainSync(() -> Native.charge(cases[0]));
            File records = new File(getTargetContext().getNoBackupFilesDir(), "fita/native");
            expect("the app fixed its own error and carried on, without a crash record", count(records) == 0);
            if (cases.length == 1) return;
            Fita.identify("u_4932");
        }
        final String last = cases[cases.length - 1];
        // the stack overflow on a thread of the app; the others, on the main one
        if (last.equals("overflow")) new Thread(() -> Native.charge(last), "payment").start();
        else new Handler(Looper.getMainLooper()).post(() -> Native.charge(last));
        Thread.sleep(30_000);
        expect("the app did not close with the native crash", false);
    }

    /** The session recording: nothing that is on the screen can be read in what leaves. */
    private void replay() throws Exception {
        try (FakeFita fita = new FakeFita()) {
            args.putString("host", fita.host());
            // the screens are named one by one, by the steps
            runOnMainSync(() -> Fita.init(getTargetContext(), new FitaOptions().key(args.getString("key")).host(fita.host()).screens(false)));
            FitaReplay.ignoreScreens("/pin*");
            expect("the session recording is on", FitaReplay.install(getTargetContext()));
            new ReplaySteps(this, fita, this::expect).run();
        }
    }

    /** The contract (the files in contract/, inside the APK) on real Android. */
    private void contract() throws Exception {
        String report = sh.fita.android.ContractOnDevice.run(this::asset);
        expect(report, report.startsWith("passed"));
    }
}
