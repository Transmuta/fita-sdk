package scenario;

import java.util.Objects;
import sh.fita.Fita;

/** The error that escapes unhandled (e2e/README.md): the process has to exit with 1, and the error has to arrive. */
public final class Crash {
    private Crash() {}

    @SuppressWarnings("DoNotCallSuggester") // crashing is what the scenario asks for
    static void process() {
        throw new IllegalStateException("unhandled crash " + Objects.toString(System.getenv("FITA_RELEASE"), ""));
    }

    public static void main(String[] args) {
        Fita.init();
        process();
    }
}
