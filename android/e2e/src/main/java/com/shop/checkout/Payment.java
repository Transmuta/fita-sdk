package com.shop.checkout;

/** The test app's code that R8 shrinks: the stack of this error only gets its names back with mapping.txt. */
public final class Payment {
    private int attempts;

    /** Charges and fails. */
    public void charge(String run) {
        attempts++;
        if (attempts > 0) checkBalance(run);
        attempts++;
    }

    private void checkBalance(String run) {
        if (attempts < 5) throw new InsufficientFunds("insufficient funds " + run);
        attempts--;
    }

    /** The type of the error also gets its name back. */
    public static final class InsufficientFunds extends RuntimeException {
        private static final long serialVersionUID = 1;

        InsufficientFunds(String message) {
            super(message);
        }
    }
}
