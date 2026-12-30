package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;

import java.util.ArrayList;
import java.util.List;
import org.junit.jupiter.api.Test;

/** The rules of the app's start, launch by launch. */
class StartsTest {
    /** A process born at 1000. */
    private static final class Phone {
        final List<String> got = new ArrayList<>();
        final Starts starts;

        Phone(boolean bornForScreen) {
            starts = new Starts(1000, bornForScreen, (cold, from, to) -> got.add((cold ? "cold " : "warm ") + from + "-" + to));
        }

        Phone opens(long at) {
            starts.created(at);
            starts.started();
            starts.resumed();
            return this;
        }

        Phone leaves(long at, boolean changing) {
            starts.stopped(changing);
            starts.destroyed(at, changing);
            return this;
        }

        /** Opened from zero and drawn, with what came out of it forgotten. */
        static Phone open() {
            Phone p = new Phone(true);
            p.starts.ready(1200);
            p.opens(1250).starts.drawn(1900);
            p.got.clear();
            return p;
        }
    }

    private static void expect(String what, Phone phone, String... want) {
        assertEquals(List.of(want), phone.got, what);
    }

    @Test
    void eachLaunch() {
        Phone p = new Phone(true);
        p.starts.ready(1200);
        p.opens(1250).starts.drawn(1900);
        p.starts.drawn(2000);
        expect("cold: from the birth of the process to the first drawing, once", p, "cold 1000-1900");

        p = new Phone(false);
        p.starts.ready(1200);
        p.opens(1250).starts.drawn(1900);
        expect("born for a push or a service: nothing, even with the screen right after", p);
        p.leaves(5000, false).opens(9000).starts.drawn(9200);
        expect("and then a warm one, once the app has been drawn", p, "warm 9000-9200");

        p = new Phone(true);
        p.starts.ready(1200);
        p.opens(3201).starts.drawn(3900);
        expect("born with the importance of a screen, and the screen came more than 2 s later: nothing", p);

        p = new Phone(true);
        p.opens(9000).starts.drawn(9500);
        expect("a slow onCreate of the app is part of the start", p, "cold 1000-9500");

        p = new Phone(true);
        p.opens(1250).starts.drawn(61_001);
        expect("more than 60 s: nothing", p);

        p = new Phone(true);
        p.opens(1250).starts.stopped(false);
        p.starts.started();
        p.starts.resumed();
        p.starts.drawn(8000);
        expect("the person left before the first drawing: nothing", p);

        p = new Phone(true);
        p.starts.created(1250);
        p.starts.created(1300);
        p.starts.destroyed(1310, false);
        p.starts.started();
        p.starts.resumed();
        p.starts.drawn(1900);
        expect("an activity that only forwards to the next one is part of the start", p, "cold 1000-1900");

        p = new Phone(true);
        p.starts.created(1250);
        p.starts.destroyed(1260, false);
        p.opens(1300).starts.drawn(1900);
        expect("also when it is gone before the next one is created", p, "cold 1000-1900");

        p = new Phone(true);
        p.starts.created(1250);
        p.starts.destroyed(1260, false);
        p.opens(30_000).starts.drawn(30_500);
        expect("an activity that opened nothing, and the app opened much later: nothing", p);

        p = new Phone(true);
        p.opens(1250).opens(6000).starts.drawn(6500);
        expect("another screen had already been shown (a splash activity, a native app): nothing", p);

        p = new Phone(true);
        p.opens(1250).leaves(1300, true).opens(1310).starts.drawn(1900);
        expect("the device turned in the middle: the same start", p, "cold 1000-1900");

        p = Phone.open();
        p.leaves(5000, false).opens(60_000).starts.drawn(60_300);
        expect("warm: from the creation of the activity to its first drawing", p, "warm 60000-60300");

        p = Phone.open();
        p.starts.stopped(false);
        p.starts.started();
        p.starts.resumed();
        expect("back to an activity that was still there: nothing", p);

        p = Phone.open();
        p.leaves(5000, true).opens(5010).starts.drawn(5200);
        expect("recreated by a change of configuration: nothing", p);

        p = Phone.open();
        p.opens(5000).starts.drawn(5200);
        expect("another activity on top: nothing", p);

        p = Phone.open();
        p.leaves(5000, false).opens(60_000).starts.drawn(70_001);
        expect("a warm one of more than 10 s: nothing", p);

        p = Phone.open();
        assertFalse(p.starts.isWaiting(), "nothing to look for once the app has been drawn");
    }
}
