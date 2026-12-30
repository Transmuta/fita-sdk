package sh.fita;

import java.util.function.BiFunction;
import java.util.function.UnaryOperator;

/** What the main package puts in the sink as {@code aroundSecrets}, without starting it: it starts once in a process. */
public final class MainSecrets {
    private MainSecrets() {}

    public static BiFunction<String, UnaryOperator<String>, String> around() {
        return (query, read) -> Secrets.around(query, Redact.Policy.defaults(), "?", read);
    }
}
