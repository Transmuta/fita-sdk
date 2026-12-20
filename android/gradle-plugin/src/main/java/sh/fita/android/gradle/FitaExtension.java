package sh.fita.android.gradle;

import org.gradle.api.provider.Property;

/**
 * The {@code fita} block of the app's {@code build.gradle}. Everything is optional:
 *
 * <pre>{@code
 * fita {
 *     failOnError = true
 * }
 * }</pre>
 *
 * <p>The secret key has no field here, on purpose: it comes from the {@code FITA_KEY} variable or from the
 * {@code fitaKey} property in CI, so that it does not end up in the app's repository.
 */
public abstract class FitaExtension {
    /** For Gradle to create it. */
    public FitaExtension() {}

    /** Whether the build sends the symbols. Default: yes. The {@code mapping.txt} id goes in the app either way. */
    public abstract Property<Boolean> getUpload();

    /** Whether the native code's {@code .so} files go along, from before the strip. Default: yes. */
    public abstract Property<Boolean> getUploadNativeSymbols();

    /** Whether a failed upload breaks the build. Default: no, and the build warns. */
    public abstract Property<Boolean> getFailOnError();

    /**
     * The app version, the same one the SDK sends in an error. Default: the variant's {@code versionName},
     * which is also the SDK's. Only needed when the app passes another one in {@code FitaOptions.release}.
     */
    public abstract Property<String> getRelease();

    /** The ingest host. Default: the {@code FITA_HOST} variable or, without it, the one of the key's region. */
    public abstract Property<String> getHost();

    /**
     * The id of {@code mapping.txt}, a UUID. Default: one derived from the {@code applicationId}, the variant
     * and the version, the same from one build to the next, so that Gradle's cache works. A random one on each
     * build tells apart two builds of the same version, and makes the app be built again every time.
     */
    public abstract Property<String> getSymbolsId();
}
