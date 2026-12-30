package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;

import java.util.ArrayList;
import java.util.List;
import org.junit.jupiter.api.Test;

/** From what brings a screen to its first drawing, in every order Android tells it. */
class DrawingTest {
    final List<String> got = new ArrayList<>();
    final Drawing drawing = new Drawing((screen, from, to) -> got.add(screen + " " + from + "-" + to));

    @Test
    void theNameMayComeBeforeOrAfterTheDrawing() {
        drawing.begin(1000, "/a");
        Drawing.Wait b = drawing.watch();
        assertNull(drawing.watch(), "one drawing is enough");
        drawing.named("/b");
        drawing.drawn(b, 1300);
        drawing.begin(2000, "/b");
        drawing.drawn(drawing.watch(), 2100);
        drawing.named("/c");
        assertEquals(List.of("/b 1000-1300", "/c 2000-2100"), got);
    }

    @Test
    void withoutABeginningOrAnEndThereIsNothing() {
        drawing.named("/first"); // it belongs to the app's start
        assertNull(drawing.watch());
        drawing.begin(1000, "/a");
        drawing.named("/a"); // back to the one that already was there
        assertNull(drawing.watch());
        drawing.begin(2000, "/a");
        Drawing.Wait b = drawing.watch();
        drawing.named("/b");
        drawing.cancel(); // the user left
        drawing.drawn(b, 2100);
        assertEquals(List.of(), got);
    }

    @Test
    void oneThatOnlyOpensTheNextIsPartOfIt() {
        drawing.begin(1000, "/a");
        drawing.begin(1050, "/a");
        Drawing.Wait b = drawing.watch();
        drawing.named("/b");
        drawing.drawn(b, 1200);
        assertEquals(List.of("/b 1000-1200"), got);
    }

    @Test
    void anotherScreenTakesThePlaceOfTheOneThatWasNotDrawn() {
        drawing.begin(1000, "/a");
        Drawing.Wait b = drawing.watch();
        drawing.named("/b");
        drawing.begin(1100, "/b");
        drawing.drawn(b, 1150);
        drawing.named("/c");
        drawing.drawn(drawing.watch(), 1400);
        assertEquals(List.of("/c 1100-1400"), got);
    }

    @Test
    void onlyTheFirstDrawingCountsAndNeverPastTenSeconds() {
        drawing.begin(1000, "/a");
        Drawing.Wait b = drawing.watch();
        drawing.drawn(b, 1100);
        drawing.drawn(b, 1900);
        drawing.named("/b");
        drawing.begin(2000, "/b");
        drawing.named("/c");
        drawing.drawn(drawing.watch(), 12_001);
        assertEquals(List.of("/b 1000-1100"), got);
    }
}
