package sh.fita.android.replay;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import org.junit.jupiter.api.Test;

class PiecesTest {
    private static final Area SCREEN = new Area(0, 0, 1080, 2400);

    private static Scene scene() {
        Scene s = new Scene(SCREEN, 3, 0, 0);
        s.windows.add(SCREEN);
        return s;
    }

    private static void keypad(Scene s, int label) {
        for (int row = 0; row < 4; row++) {
            for (int column = 0; column < 3; column++) {
                Area a = new Area(column * 360, 1200 + row * 200, column * 360 + 340, 1390 + row * 200);
                s.add(Block.INK, a.wider(-60), 0);
                s.keys.add(new Keypads.Key(a, label));
            }
        }
    }

    /** From one character to six, the block is the same: neither a code nor the end of a card says how long it is. */
    @Test
    void aShortTextDoesNotSayItsLength() {
        for (int align = -1; align <= 1; align++) {
            Area one = Lines.block(500, 100, 520, 150, align, SCREEN);
            Area three = Lines.block(align > 0 ? 460 : align < 0 ? 500 : 480, 100, align > 0 ? 520 : align < 0 ? 560 : 540, 150, align, SCREEN);
            assertEquals(one.width(), three.width());
            assertEquals(one.left, three.left);
        }
        Area long_ = Lines.block(0, 100, 900, 150, -1, SCREEN);
        assertTrue(long_.width() >= 900);
        assertEquals(1080, Lines.block(0, 100, 1070, 150, -1, SCREEN).right);
        assertTrue(long_.height() < 50);
    }

    @Test
    void aTextIsGreyOrOfOneOfSixColours() {
        List<Integer> seen = new ArrayList<>();
        for (int c = 0; c < 0xffffff; c += 4099) {
            int ink = Palette.ink(0xffffffff, c);
            if (!seen.contains(ink)) seen.add(ink);
        }
        assertTrue(seen.size() <= 7, "" + seen.size());
        assertNotEquals(Palette.ink(0xffffffff, 0), Palette.ink(0xff000000, 0));
    }

    @Test
    void theColoursOfABlockAreFewAndOfMostOfIt() {
        int[] points = new int[60 * 133];
        Arrays.fill(points, 0xfffafbfc); // in 32 tones, white
        for (int i = 0; i < 40; i++) points[i * 60 + i % 60] = 0xffd01010;
        Palette p = new Palette(points, 60, 133, SCREEN);
        Block all = new Block(Block.BACKGROUND, SCREEN, 0, 0);
        assertEquals(0xffffffff, p.of(all));
        assertEquals(p.of(all), p.of(all)); // the votes begin again each time
        assertEquals(Palette.QUIET, p.of(new Block(Block.QUIET, SCREEN, 0, 0)));
        assertEquals(Palette.SECRET, p.of(new Block(Block.SECRET, SCREEN, 0, 0)));
        assertEquals(0x80000000, p.of(new Block(Block.SHADE, SCREEN, 0, 0x80000000)));
        assertNotEquals(0xffffffff, p.of(new Block(Block.UNKNOWN, SCREEN, 0, 0)));
        assertEquals(p.of(new Block(Block.MARK, SCREEN, 0, 0)), Palette.ink(0xffffffff, 0));
        Area corner = new Area(0, 0, 200, 200);
        assertEquals(Palette.ink(0xffffffff, 0xffd01010), p.of(new Block(Block.INK, corner, 0, 0)));
        assertEquals(Palette.ink(0xffffffff, 0xff000000), p.of(new Block(Block.INK, corner, 0, 0xff000000)));
        int image = p.of(new Block(Block.IMAGE, corner, 0, 0));
        assertEquals(0, (image >> 4 & 0xf) - (image & 0xf)); // 16 tones for each channel
        assertEquals(p.of(all), p.of(new Block(Block.SHOWN, new Area(-50, -50, 2000, 9000), 0, 0))); // out of the window too
    }

    /** Around the card of a dialog there is nothing, and not black. */
    @Test
    void whatIsTransparentIsNotDrawn() {
        int[] points = new int[100];
        Arrays.fill(points, 50, 100, 0xffffffff);
        Palette p = new Palette(points, 10, 10, new Area(0, 0, 100, 100));
        assertEquals(0, p.of(new Block(Block.BACKGROUND, new Area(0, 0, 100, 40), 0, 0)));
        assertEquals(0xffffffff, p.of(new Block(Block.BACKGROUND, new Area(0, 0, 100, 100), 0, 0)));
        assertEquals(Palette.ink(0xffffffff, 0), p.of(new Block(Block.INK, new Area(0, 0, 100, 40), 0, 0xff000000)));
    }

    @Test
    void aWindowThatCannotBeLookedAtOnlyHasWhatItsViewsSay() {
        Palette p = new Palette(null, 0, 0, new Area(0, 0, 0, 0));
        assertEquals(0xffffffff, p.of(new Block(Block.BACKGROUND, SCREEN, 0, 0)));
        assertEquals(0xff102939, p.of(new Block(Block.BACKGROUND, SCREEN, 0, 0xff102a3b)));
        assertEquals(Palette.QUIET, p.of(new Block(Block.IMAGE, SCREEN, 0, 0)));
        assertEquals(Palette.ink(0xffffffff, 0), p.of(new Block(Block.INK, SCREEN, 0, 0)));
    }

    @Test
    void whatAKeyIs() {
        for (String one : new String[] {"1", " 7 ", "2\nABC", "9 WXYZ", "*"}) assertEquals(Keypads.Key.ONE, Keypads.label(one), one);
        for (String more : new String[] {"OK", "12", "2 items", "Pay"}) assertEquals(Keypads.Key.MORE, Keypads.label(more), more);
        for (String none : new String[] {null, "", "  "}) assertEquals(Keypads.Key.NONE, Keypads.label(none));
    }

    /** An option is grey whether it was picked or not, and a touch on it is not told. */
    @Test
    void anOptionSaysNothing() {
        Scene s = scene();
        s.pick(new Area(100, 100, 160, 130));
        s.pick(new Area(100, 100, 100, 130)); // out of the screen
        assertEquals(1, s.blocks().size());
        assertEquals(Block.QUIET, s.blocks().get(0).kind);
        assertFalse(s.mayTell(110, 110));
        assertTrue(s.mayTell(300, 300));
        // the text next to the box picks it too: it is drawn as usual, and the touch there is not told
        s.hush(new Area(100, 300, 900, 360));
        assertFalse(s.mayTell(800, 330));
        assertEquals(1, s.blocks().size());
    }

    /** Where the finger goes on a keypad is what was typed: it is not told, and all the keys look alike. */
    @Test
    void aTouchOnAKeypadIsNotTold() {
        for (int label : new int[] {Keypads.Key.ONE, Keypads.Key.NONE}) {
            Scene s = scene();
            s.add(Block.INK, new Area(100, 100, 500, 160), 0);
            keypad(s, label);
            s.end();
            assertFalse(s.mayTell(200, 1300));
            assertFalse(s.mayTell(350, 1395)); // between two keys
            assertTrue(s.mayTell(200, 120));
            int quiet = 0;
            for (Block b : s.blocks()) if (b.area.top > 1000) quiet += b.kind == Block.QUIET ? 1 : 100;
            assertEquals(12, quiet);
        }
    }

    @Test
    void theDeleteKeyIsOfTheKeypadAndAListOfProductsIsNot() {
        Scene s = scene();
        keypad(s, Keypads.Key.ONE);
        s.keys.add(new Keypads.Key(new Area(0, 2000, 340, 2190), Keypads.Key.MORE)); // right below
        s.end();
        assertFalse(s.mayTell(100, 2100));

        Scene list = scene();
        for (int i = 0; i < 12; i++) list.keys.add(new Keypads.Key(new Area(i % 3 * 360, i / 3 * 200, i % 3 * 360 + 340, i / 3 * 200 + 190), Keypads.Key.MORE));
        for (int i = 0; i < 9; i++) list.keys.add(new Keypads.Key(new Area(i * 100, 2000, i * 100 + 90, 2090), Keypads.Key.NONE)); // a row of icons
        list.end();
        assertTrue(list.mayTell(100, 100));
        assertTrue(list.mayTell(150, 2050));
    }

    @Test
    void aLoneKeyWithOneCharacterIsNotToldEither() {
        Scene s = scene();
        s.keys.add(new Keypads.Key(new Area(0, 0, 100, 100), Keypads.Key.ONE));
        s.end();
        assertFalse(s.mayTell(50, 50));
        assertTrue(s.mayTell(500, 500));
    }

    @Test
    void whatDrawsItselfIsNotToldWhenItIsLarge() {
        Scene s = scene();
        s.close(new Area(0, 0, 600, 600));
        s.close(new Area(0, 1000, 100, 1100)); // an icon
        s.end();
        assertFalse(s.mayTell(10, 10));
        assertTrue(s.mayTell(50, 1050));
    }

    @Test
    void whatWasShownIsCoveredWhenThePixelsCannotBeUsed() {
        Scene s = scene();
        assertFalse(s.hasShown());
        s.add(Block.SHOWN, new Area(0, 0, 100, 100), 0);
        assertTrue(s.hasShown());
        assertTrue(s.isOverShown(new Area(50, 50, 200, 200)));
        assertFalse(s.isOverShown(new Area(150, 50, 200, 200)));
        s.coverShown();
        assertFalse(s.hasShown());
        assertEquals(Block.UNKNOWN, s.blocks().get(0).kind);
    }

    @Test
    void aScreenHasALimitOfBlocks() {
        Scene s = scene();
        assertTrue(s.add(Block.INK, new Area(5, 5, 5, 9), 0)); // nothing to draw
        int n = 0;
        while (s.add(Block.INK, new Area(0, 0, 9, 9), 0)) n++;
        assertEquals(1500, n);
        assertTrue(s.isFull());
        assertEquals(360, s.dp(1080));
        assertEquals(30, s.pixels(10));
    }

    @Test
    void aHiccupDoesNotLoseTheTouchesAfterIt() {
        Pace p = new Pace();
        for (int i = 0; i < 5; i++) p.took(3, 20);
        for (int i = 0; i < 2; i++) p.took(5000, 20);
        assertTrue(p.isLight());
        p.took(50, 20); // three of the last five are no hiccup
        assertFalse(p.isLight());
        for (int i = 0; i < 3; i++) p.took(3, 20);
        assertTrue(p.isLight());
    }

    @Test
    void theTouchesOfTheFirstScreenAreNotLost() {
        Pace p = new Pace();
        for (int i = 0; i < 3; i++) p.took(30, 20); // with the code still cold; the first one does not count
        assertTrue(p.isLight());
        p.took(30, 20);
        assertFalse(p.isLight());
    }

    @Test
    void itSlowsDownWithTheDeviceAndStopsWhenItIsTooMuch() {
        Pace p = new Pace();
        assertEquals(Pace.USUAL_MS, p.interval());
        for (int i = 0; i < 10; i++) p.took(2, 12);
        assertEquals(Pace.USUAL_MS, p.interval());
        assertTrue(p.isLight());
        p.device(true, false);
        assertEquals(3000, p.interval());
        p.device(false, true);
        assertTrue(p.isPaused());
        p.device(false, false);
        for (int i = 0; i < 30; i++) p.took(12, 40);
        assertEquals(3000, p.interval(), 50);
        assertFalse(p.isLight());
        assertFalse(p.isOver());
        for (int i = 0; i < 30; i++) p.took(40, 40);
        assertEquals(Pace.SLOWEST_MS, p.interval());
        assertTrue(p.isOver());
        Pace cold = new Pace();
        cold.took(300, 900); // the first one says little
        assertFalse(cold.isOver());
        assertTrue(cold.isLight());
        assertEquals(Pace.USUAL_MS, cold.interval());
        cold.took(3, 15);
        assertEquals(Pace.USUAL_MS, cold.interval());
        Pace hiccup = new Pace();
        for (int i = 0; i < 4; i++) hiccup.took(3, 20);
        hiccup.took(200, 900);
        for (int i = 0; i < 6; i++) {
            assertFalse(hiccup.isOver());
            hiccup.took(3, 20);
        }
        hiccup.took(5000, 9000); // the whole device stood still
        for (int i = 0; i < 6; i++) {
            assertFalse(hiccup.isOver());
            hiccup.took(3, 20);
        }
        Pace work = new Pace();
        for (int i = 0; i < 9; i++) work.took(1, 300);
        assertTrue(work.isOver());
    }

    @Test
    void whatHappenedIsDoneInOrderAndAtOnceWhenAsked() {
        List<Runnable> later = new ArrayList<>();
        List<Integer> done = new ArrayList<>();
        Inbox inbox = new Inbox(later::add);
        inbox.add(() -> done.add(1));
        inbox.add(() -> done.add(2));
        assertTrue(done.isEmpty());
        inbox.now(() -> done.add(3));
        for (Runnable r : later) r.run();
        assertEquals(Arrays.asList(1, 2, 3), done);
    }

    @Test
    void thePictureHasTheSizeOfTheContract() {
        assertEquals(480f / 1080, Painter.scale(SCREEN), 0.001);
        assertEquals(1, Painter.scale(new Area(0, 0, 400, 700)), 0.001);
        float tall = Painter.scale(new Area(0, 0, 1000, 9000));
        assertTrue((int) (9000 * tall) <= 2400);
        float square = Painter.scale(new Area(0, 0, 2000, 2000));
        assertTrue((int) (2000 * square) * (int) (2000 * square) <= 2_600_000);
    }

    /** An app on Android older than 8 goes on without the recording. */
    @Test
    void itOnlyTurnsOnWhereItCan() {
        FitaReplay.ignoreScreens("/pin");
        FitaReplay.ignoreScreens((String[]) null);
        assertFalse(FitaReplay.install(null));
        FitaReplay.show(null);
        FitaReplay.cover(null);
        FitaReplay.follow(null);
        FitaReplay.off();
        assertFalse(FitaReplay.install(null));
    }
}
