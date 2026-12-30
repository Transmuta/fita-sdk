package sh.fita.android;

import java.io.File;
import java.util.Map;

/**
 * What the core asks of the device. In the app, it is {@link AndroidPlatform}; in the JVM tests, a fake one.
 * The core ({@link Client}) does not touch the Android framework, and so it runs entirely on the JVM.
 */
interface Platform {
    /** The SDK's folder, outside Android's backup, or {@code null} if there is no way to write on the device. */
    File dir();

    /** Writes an SDK warning to Logcat (the {@code android.util.Log} level: 3 debug, 5 warning, 6 error). */
    void print(int priority, String message);

    /** The app's package name ({@code com.shop.app}), which is the default {@code service}. */
    String packageName();

    /** The app version ({@code versionName}), which is the default {@code release}, or {@code null}. */
    String appVersion();

    /** The id of this build's {@code mapping.txt}, put in the app by the Gradle plugin, or {@code null}. */
    String symbolsId();

    /** The system, the device and the app, for the error's {@code contexts}. */
    Map<String, Object> contexts();

    /** Is there surely no network now? */
    boolean isOffline();

    /** Is the network in use Wi-Fi (or a cable)? In doubt, no. */
    boolean isOnWifi();

    /** Allows reading and writing files on the caller's thread; returns what to restore. */
    Object allowDisk();

    /** Puts back what {@link #allowDisk()} changed. */
    void restoreDisk(Object token);

    /** Marks the SDK's sending thread (Android's {@code TrafficStats}). */
    void senderThread();
}
