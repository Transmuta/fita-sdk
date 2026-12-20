package sh.fita.android.gradle;

import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.zip.GZIPOutputStream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;
import org.gradle.api.DefaultTask;
import org.gradle.api.GradleException;
import org.gradle.api.file.ConfigurableFileCollection;
import org.gradle.api.provider.Property;
import org.gradle.api.tasks.IgnoreEmptyDirectories;
import org.gradle.api.tasks.Input;
import org.gradle.api.tasks.InputFiles;
import org.gradle.api.tasks.Internal;
import org.gradle.api.tasks.Optional;
import org.gradle.api.tasks.PathSensitive;
import org.gradle.api.tasks.PathSensitivity;
import org.gradle.api.tasks.TaskAction;
import org.gradle.api.tasks.UntrackedTask;

/**
 * Sends the variant's {@code mapping.txt} and {@code .so} files. It runs on each build of the app: sending the
 * same file again gets the same response, and Fita keeps the one from the last build.
 */
@UntrackedTask(because = "the upload goes outside the build, and has no output to keep")
public abstract class UploadSymbolsTask extends DefaultTask {
    // one zip for up to this total (uncompressed); a larger .so goes alone
    private static final long ZIP_BYTES = 90L * 1024 * 1024;

    /** For Gradle to create it. */
    public UploadSymbolsTask() {}

    /** R8's {@code mapping.txt}; empty in a variant without it. */
    @InputFiles
    @PathSensitive(PathSensitivity.NONE)
    public abstract ConfigurableFileCollection getMapping();

    /** The folder with the {@code .so} files from before the strip; empty in an app without native code. */
    @InputFiles
    @IgnoreEmptyDirectories
    @PathSensitive(PathSensitivity.RELATIVE)
    public abstract ConfigurableFileCollection getNativeLibs();

    /** The id of {@code mapping.txt}, the same one that is in the app. */
    @Input
    @Optional
    public abstract Property<String> getSymbolsId();

    /** The version, the same one the SDK sends. */
    @Input
    @Optional
    public abstract Property<String> getRelease();

    /** The ingest host, or nothing for that of the key's region. */
    @Input
    @Optional
    public abstract Property<String> getHost();

    /** Whether a failure breaks the build. */
    @Input
    public abstract Property<Boolean> getFailOnError();

    /** Whether the build runs with {@code --offline}. */
    @Input
    public abstract Property<Boolean> getOffline();

    /** The secret key: read only when it is time to send, and left out of what Gradle stores. */
    @Internal
    public abstract Property<String> getKey();

    /** Sends whatever there is. */
    @TaskAction
    public void upload() throws InterruptedException {
        List<File> mapping = getMapping().getFiles().stream().filter(File::isFile).toList();
        List<File> libs = getNativeLibs().getAsFileTree().getFiles().stream().filter(f -> f.getName().endsWith(".so")).sorted().toList();
        if (mapping.isEmpty() && libs.isEmpty()) return;
        if (getOffline().get()) {
            getLogger().warn("fita: the build runs with --offline, and the symbols were not sent.");
            return;
        }
        if (getKey().getOrElse("").isBlank()) {
            getLogger().warn("fita: without FITA_KEY (the secret key, in CI), the symbols were not sent, and the stack of the errors from this "
                    + "build arrives minified.");
            return;
        }
        try {
            SymbolsClient client = SymbolsClient.open(getKey().get(), getHost().getOrNull(), Thread::sleep);
            for (File file : mapping) {
                Path gz = getTemporaryDir().toPath().resolve("mapping.txt.gz");
                try (OutputStream out = new GZIPOutputStream(Files.newOutputStream(gz))) {
                    Files.copy(file.toPath(), out);
                }
                send(client, gz, "mapping.txt", getSymbolsId().getOrNull());
            }
            int n = 0;
            for (List<File> part : parts(libs)) {
                Path zip = getTemporaryDir().toPath().resolve("native-libs.zip");
                zip(part, zip);
                n++;
                try {
                    send(client, zip, n == 1 ? "native-libs.zip" : "native-libs-" + n + ".zip", null);
                } catch (SymbolsException e) {
                    // only prebuilt libraries, already without symbols: there is nothing to translate in them,
                    // and it is not a build defect
                    if (!"no_symbols".equals(e.code()) && !"no_debug_id".equals(e.code())) throw e;
                    getLogger().info("fita: the app's .so files have no symbols: {}", e.getMessage());
                }
            }
        } catch (SymbolsException | IOException e) {
            String message = "fita: the symbols were not sent: " + e.getMessage() + ".";
            if (getFailOnError().get()) throw new GradleException(message);
            getLogger().warn(message + " The build goes on; to make it stop here, use fita { failOnError = true }.");
        }
    }

    private void send(SymbolsClient client, Path file, String name, String debugId) throws SymbolsException, IOException, InterruptedException {
        try {
            Map<String, String> params = new LinkedHashMap<>();
            params.put("debug_id", debugId);
            params.put("release", getRelease().getOrNull());
            params.put("name", name);
            String state = client.send(file, params);
            getLogger().lifecycle("fita: {} {} (version {}).", name,
                    "ready".equals(state) ? "sent" : "sent, and Fita is still reading it", getRelease().getOrElse("unnamed"));
        } finally {
            Files.deleteIfExists(file);
        }
    }

    static List<List<File>> parts(List<File> files) {
        List<List<File>> out = new ArrayList<>();
        long size = 0;
        for (File f : files) {
            if (out.isEmpty() || size + f.length() > ZIP_BYTES) {
                out.add(new ArrayList<>());
                size = 0;
            }
            out.get(out.size() - 1).add(f);
            size += f.length();
        }
        return out;
    }

    private static void zip(List<File> files, Path zip) throws IOException {
        try (ZipOutputStream out = new ZipOutputStream(Files.newOutputStream(zip))) {
            for (File f : files) {
                // the folder above is the architecture (arm64-v8a/libcheckout.so)
                out.putNextEntry(new ZipEntry(f.getParentFile().getName() + "/" + f.getName()));
                Files.copy(f.toPath(), out);
                out.closeEntry();
            }
        }
    }
}
