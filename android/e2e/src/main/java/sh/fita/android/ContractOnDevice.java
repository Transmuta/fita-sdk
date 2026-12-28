package sh.fita.android;

/**
 * The test app's way into {@link Contract}, which is in the SDK's package (the classes it checks are not
 * public). It only exists in the end-to-end test app, and not in the published package.
 */
public final class ContractOnDevice {
    private ContractOnDevice() {}

    /** Reads a contract file by name ({@code redact.json}). */
    public interface Reader {
        byte[] read(String name) throws Exception;
    }

    /** Runs the contract and says the result as text: it starts with {@code passed} when everything passed. */
    public static String run(final Reader reader) throws Exception {
        Contract.Result r = Contract.check(reader::read);
        StringBuilder sb = new StringBuilder(r.failures.isEmpty()
                ? "passed: " + r.cases + " contract cases on Android\n"
                : "failed: " + r.failures.size() + " of " + r.cases + " cases\n");
        for (String f : r.failures) sb.append("  ").append(f).append('\n');
        for (String time : r.times) sb.append("  ").append(time).append('\n');
        return sb.toString();
    }
}
