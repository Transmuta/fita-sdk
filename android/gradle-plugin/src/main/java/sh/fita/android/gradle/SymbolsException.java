package sh.fita.android.gradle;

/** A symbols upload that did not work: the message for whoever reads the build and Fita's code, if there was one. */
final class SymbolsException extends Exception {
    private final String code;

    SymbolsException(String code, String message) {
        super(message);
        this.code = code;
    }

    String code() {
        return code;
    }
}
