package sh.fita.android.ndk;

/** What is written in C ({@code crash.c}). */
final class Native {
    private Native() {}

    static native boolean install(byte[] path);

    static native void disable();

    static native void scope(byte[] json);
}
