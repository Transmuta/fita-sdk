package com.shop.checkout;

/** The test app's native code ({@code checkout.c}). */
public final class Native {
    private Native() {}

    static {
        System.loadLibrary("checkout");
    }

    /** A signal handler of the app's own, set before Fita's, that fixes the error of the case and carries on. */
    public static native void prepare(String how);

    /** Closes the app the way it is asked to. */
    public static native void charge(String how);
}
