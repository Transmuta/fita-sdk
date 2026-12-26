package sh.fita.android;

import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Map;

/** A file of {@code contract/}, for the tests of the packages that cannot see the SDK's JSON reader. */
public final class ContractFile {
    private ContractFile() {}

    @SuppressWarnings("unchecked")
    public static Map<String, Object> read(String name) throws Exception {
        byte[] raw = Files.readAllBytes(Paths.get(System.getProperty("fita.contract"), name));
        return (Map<String, Object>) Json.parse(raw, 16 * 1024 * 1024, 64);
    }
}
