package sh.fita.android;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Application;
import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.net.TrafficStats;
import android.os.Build;
import android.os.Process;
import android.os.StrictMode;
import android.util.Log;
import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Properties;

/** The real device: the app's folder, Logcat, the app version and what an error carries about the system. */
final class AndroidPlatform implements Platform {
    static final String TAG = "fita";
    private static final int TRAFFIC_TAG = 0xF17A;
    // written by the Gradle plugin (sh.fita.android), in a variant with R8 on
    private static final String SYMBOLS = "fita-symbols.properties";

    private final Context app;
    private volatile PackageInfo info;

    AndroidPlatform(Context context) {
        Context a = context.getApplicationContext();
        this.app = a != null ? a : context;
    }

    @Override
    public File dir() {
        // outside the backup: a backup restored on another device does not bring along this one's id or queue
        File base = app.getNoBackupFilesDir();
        if (base == null) return null;
        String process = processName();
        String suffix = "";
        if (process != null && !process.equals(app.getPackageName())) {
            int colon = process.indexOf(':');
            suffix = "-" + (colon >= 0 ? process.substring(colon + 1) : process).replaceAll("[^A-Za-z0-9_.-]", "_");
        }
        return new File(base, "fita" + suffix);
    }

    // the app's process (an app with android:process has more than one, and each keeps its own queue)
    private static String processName() {
        if (Build.VERSION.SDK_INT >= 28) return Application.getProcessName();
        byte[] raw = Disk.read(new File("/proc/self/cmdline"), 512);
        if (raw == null) return null;
        int end = 0;
        while (end < raw.length && raw[end] != 0) end++;
        return new String(raw, 0, end, StandardCharsets.UTF_8).trim();
    }

    @Override
    public void print(int priority, String message) {
        Log.println(priority, TAG, message);
    }

    @Override
    public String packageName() {
        return app.getPackageName();
    }

    @SuppressWarnings("deprecation")
    private PackageInfo info() {
        PackageInfo i = info;
        if (i == null) {
            try {
                i = app.getPackageManager().getPackageInfo(app.getPackageName(), 0);
                info = i;
            } catch (Exception e) {
                return null;
            }
        }
        return i;
    }

    @Override
    public String appVersion() {
        PackageInfo i = info();
        return i == null ? null : i.versionName;
    }

    @SuppressWarnings("deprecation")
    private String appBuild() {
        PackageInfo i = info();
        if (i == null) return null;
        return Build.VERSION.SDK_INT >= 28 ? Long.toString(i.getLongVersionCode()) : Integer.toString(i.versionCode);
    }

    @Override
    public String symbolsId() {
        try (InputStream in = app.getAssets().open(SYMBOLS)) {
            Properties p = new Properties();
            p.load(new ByteArrayInputStream(Transport.read(in, 4096)));
            return p.getProperty("proguard.uuid");
        } catch (Exception e) {
            // the app without the Gradle plugin, or without R8
            return null;
        }
    }

    @Override
    public Map<String, Object> contexts() {
        Map<String, Object> contexts = new LinkedHashMap<>();
        Map<String, Object> os = new LinkedHashMap<>();
        os.put("name", "Android");
        os.put("version", Build.VERSION.RELEASE);
        os.put("api_level", Build.VERSION.SDK_INT);
        contexts.put("os", os);
        Map<String, Object> device = new LinkedHashMap<>();
        device.put("family", "Android");
        device.put("manufacturer", Build.MANUFACTURER);
        device.put("brand", Build.BRAND);
        device.put("model", Build.MODEL);
        String[] abis = Build.SUPPORTED_ABIS;
        if (abis != null && abis.length > 0) device.put("arch", abis[0]);
        contexts.put("device", device);
        Map<String, Object> application = new LinkedHashMap<>();
        application.put("app_identifier", app.getPackageName());
        String version = appVersion();
        if (version != null) application.put("app_version", version);
        String build = appBuild();
        if (build != null) application.put("app_build", build);
        contexts.put("app", application);
        Map<String, Object> runtime = new LinkedHashMap<>();
        runtime.put("name", "Android");
        runtime.put("version", Build.VERSION.RELEASE);
        contexts.put("runtime", runtime);
        return contexts;
    }

    /**
     * With the app's permission to look at the network ({@code ACCESS_NETWORK_STATE}), Android answers. Without it, there
     * is none when no interface but the loopback has an address that reaches somewhere.
     */
    @Override
    public boolean isOffline() {
        try {
            if (mayAskOfTheNetwork()) {
                return hasNoNetwork((ConnectivityManager) app.getSystemService(Context.CONNECTIVITY_SERVICE));
            }
            for (NetworkInterface each : Collections.list(NetworkInterface.getNetworkInterfaces())) if (reaches(each)) return false;
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    private boolean mayAskOfTheNetwork() {
        return app.checkCallingOrSelfPermission(Manifest.permission.ACCESS_NETWORK_STATE) == PackageManager.PERMISSION_GRANTED;
    }

    /** Only with the app's permission to look at the network: there is no other way to tell one from the other. */
    @Override
    @SuppressLint("MissingPermission") // checked: the app has it, and not this package
    public boolean isOnWifi() {
        if (Build.VERSION.SDK_INT < 23 || !mayAskOfTheNetwork()) return false;
        ConnectivityManager manager = (ConnectivityManager) app.getSystemService(Context.CONNECTIVITY_SERVICE);
        NetworkCapabilities now = manager.getNetworkCapabilities(manager.getActiveNetwork());
        return now != null && (now.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || now.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET));
    }

    @SuppressLint("MissingPermission") // isOffline checked it: the app has it, and not this package
    @SuppressWarnings("deprecation")
    private static boolean hasNoNetwork(ConnectivityManager manager) {
        if (Build.VERSION.SDK_INT >= 23) return manager.getActiveNetwork() == null;
        NetworkInfo active = manager.getActiveNetworkInfo();
        return active == null || !active.isConnected();
    }

    static boolean reaches(NetworkInterface each) throws SocketException {
        if (!each.isUp() || each.isLoopback()) return false;
        for (InetAddress address : Collections.list(each.getInetAddresses())) if (!address.isLinkLocalAddress()) return true;
        return false;
    }

    @Override
    public Object allowDisk() {
        return StrictMode.allowThreadDiskWrites();
    }

    @Override
    public void restoreDisk(Object token) {
        if (token instanceof StrictMode.ThreadPolicy) StrictMode.setThreadPolicy((StrictMode.ThreadPolicy) token);
    }

    @Override
    public void senderThread() {
        TrafficStats.setThreadStatsTag(TRAFFIC_TAG);
        Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND);
    }

    /** How long the process took from its creation until now, in ms, or -1 when there is no way to know. */
    static long sinceProcessStart() {
        if (Build.VERSION.SDK_INT < 24) return -1;
        long ms = android.os.SystemClock.uptimeMillis() - Process.getStartUptimeMillis();
        // a process that already existed before the screen (a notification, a service) is not a cold start
        return ms >= 0 && ms <= 60_000 ? ms : -1;
    }
}
