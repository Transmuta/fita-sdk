package sh.fita;

import java.io.IOException;
import java.net.JarURLConnection;
import java.net.URL;
import java.net.URLConnection;
import java.util.jar.Attributes;
import java.util.jar.JarFile;
import java.util.jar.Manifest;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** The jar the JVM ran, where the app's name comes from for the {@code service} nobody set. */
final class MainJar {
    private MainJar() {}

    private static final Pattern FIRST_WORD = Pattern.compile("\\S+");
    private static final Pattern CLASS_NAME = Pattern.compile("[\\p{L}_$][\\p{L}\\p{N}_$]*(\\.[\\p{L}_$][\\p{L}\\p{N}_$]*)*");

    /**
     * The {@code Implementation-Title} from the manifest of the jar the JVM ran ({@code java -jar app.jar}, or
     * the jar of the {@code main} class), or {@code null}. Spring Boot and Gradle's {@code java} plugin with the
     * manifest filled in put the project's name there.
     */
    static String title() {
        try {
            Matcher command = FIRST_WORD.matcher(System.getProperty("sun.java.command", ""));
            Manifest manifest = command.find() ? manifest(command.group()) : null;
            if (manifest == null) return null;
            String title = manifest.getMainAttributes().getValue(Attributes.Name.IMPLEMENTATION_TITLE);
            return title == null || title.trim().isEmpty() ? null : title.trim();
        } catch (Throwable e) {
            return null;
        }
    }

    // main: the jar's path (with -jar) or the main class
    private static Manifest manifest(String main) throws IOException {
        if (main.endsWith(".jar")) {
            try (JarFile jar = new JarFile(main, false)) {
                return jar.getManifest();
            }
        }
        if (!CLASS_NAME.matcher(main).matches()) return null;
        URL url = ClassLoader.getSystemResource(main.replace('.', '/') + ".class");
        if (url == null || !"jar".equals(url.getProtocol())) return null;
        URLConnection conn = url.openConnection();
        conn.setUseCaches(false); // the cache would keep the app's jar open
        return conn instanceof JarURLConnection ? ((JarURLConnection) conn).getManifest() : null;
    }
}
