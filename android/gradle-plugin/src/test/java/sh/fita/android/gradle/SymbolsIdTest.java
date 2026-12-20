package sh.fita.android.gradle;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;

import org.junit.jupiter.api.Test;

class SymbolsIdTest {
    @Test
    void theIdComesFromTheAppTheVariantAndTheVersionAndIsAlwaysTheSame() {
        String id = SymbolsIdTask.derive("com.shop.app", "release", "2.14.1", 88);
        assertEquals(id, SymbolsIdTask.derive("com.shop.app", "release", "2.14.1", 88));
        assertNotEquals(id, SymbolsIdTask.derive("com.shop.app", "release", "2.14.1", 89));
        assertNotEquals(id, SymbolsIdTask.derive("com.shop.app", "release", "2.14.2", 88));
        assertNotEquals(id, SymbolsIdTask.derive("com.shop.app", "freeRelease", "2.14.1", 88));
        assertNotEquals(id, SymbolsIdTask.derive("com.shop.app.free", "release", "2.14.1", 88));
    }
}
