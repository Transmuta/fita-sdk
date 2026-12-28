package sh.fita;

import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Map;

/** A file of {@code contract/}, read by the main package's own parser, which is not public. */
public final class ContractFile {
    private ContractFile() {}

    @SuppressWarnings("unchecked")
    public static Map<String, Object> read(String name) throws Exception {
        byte[] bytes = Files.readAllBytes(Paths.get(System.getProperty("fita.contract", "../../contract"), name));
        return (Map<String, Object>) Json.parse(bytes, 16 * 1024 * 1024, 64);
    }
}
