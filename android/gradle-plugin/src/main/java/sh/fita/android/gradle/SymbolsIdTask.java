package sh.fita.android.gradle;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Locale;
import java.util.UUID;
import java.util.regex.Pattern;
import org.gradle.api.DefaultTask;
import org.gradle.api.InvalidUserDataException;
import org.gradle.api.file.DirectoryProperty;
import org.gradle.api.provider.Property;
import org.gradle.api.tasks.CacheableTask;
import org.gradle.api.tasks.Input;
import org.gradle.api.tasks.OutputDirectory;
import org.gradle.api.tasks.TaskAction;

/**
 * Writes the id of {@code mapping.txt} in the app's assets. The file only exists after R8, so the id does not
 * come from its content; and, being the same from one build to the next, it does not spoil Gradle's cache.
 */
@CacheableTask
public abstract class SymbolsIdTask extends DefaultTask {
    /** The name of the asset, which the SDK reads. */
    static final String FILE = "fita-symbols.properties";

    private static final Pattern FORMAT = Pattern.compile("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}");

    /** For Gradle to create it. */
    public SymbolsIdTask() {}

    /** The UUID of this variant's {@code mapping.txt}. */
    @Input
    public abstract Property<String> getSymbolsId();

    /** The assets folder the plugin adds to the variant. */
    @OutputDirectory
    public abstract DirectoryProperty getOutputDir();

    static String derive(String applicationId, String variant, String versionName, int versionCode) {
        String name = "sh.fita.android\n" + applicationId + '\n' + variant + '\n' + versionName + '\n' + versionCode;
        return UUID.nameUUIDFromBytes(name.getBytes(StandardCharsets.UTF_8)).toString();
    }

    static String checked(String id) {
        String out = id.trim().toLowerCase(Locale.ROOT);
        if (!FORMAT.matcher(out).matches()) throw new InvalidUserDataException("fita: symbolsId must be a UUID.");
        return out;
    }

    /** Writes the file, without the date {@code Properties.store} would put in. */
    @TaskAction
    public void write() throws IOException {
        Path dir = getOutputDir().get().getAsFile().toPath();
        Files.createDirectories(dir);
        Files.writeString(dir.resolve(FILE), "proguard.uuid=" + checked(getSymbolsId().get()) + "\n");
    }
}
