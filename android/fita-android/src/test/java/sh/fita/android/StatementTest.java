package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;

import java.time.Duration;
import org.junit.jupiter.api.Test;

/** The statements a library repeats in its error, besides the cases of the contract: the limits of each shape. */
class StatementTest {
    private static final String SPACES = " ".repeat(20);
    private static final String LONG = "a".repeat(300);

    @Test
    void theValueOfAStatementLeaves() {
        for (String statement : new String[] {
            "INSERT OR IGNORE INTO t VALUES ('ana')", "insert a b c into t ('ana')", "insert into tas 'ana'", "insert into " + LONG + " ('ana')",
            "insert" + SPACES + "into t default 'ana'", "replace into `a b`.[c d] set a = 'ana'", "insert\\ninto\\tt\\r(a) values ('ana')", "insert into \\na ('ana')",
            "insert into \"" + "a".repeat(100) + "\" values 'ana'", "insert into é overriding 'ana'", "insert into a\"b\"" + "c".repeat(298) + " ('ana')",
            "merge into t using 'ana'", "merge into t x using 'ana'", "merge into t as x using 'ana'", "merge into t as using 'ana'", "merge into t " + "a".repeat(60) + " using 'ana'",
            "update t set a = 'ana'", "update   set a = 'ana'", "update  \\nset a='ana'", "update " + LONG + " set a = 'ana'", "update t set set a = 'ana'", "update t set " + LONG + " = 'ana'",
            "update t set \\n= 'ana'", "update t set a\\n= 'ana'", "update set set a = 'ana'", "update t\nset a = 'ana'", "update t" + "\n".repeat(20) + "set a = 'ana'",
            "delete from t where a = 'ana'", "delete from t as x using 'ana'", "delete from t returning 'ana'", "delete from t order by 'ana'", "delete from t limit 'ana'",
            "with a as ('ana')", "with recursive a (b, c) as materialized ('ana')", "with recursive as ('ana')", "with a as not materialized('ana')", "with a (" + "b".repeat(1000) + ") as ('ana')", "with xas('ana')",
            "call a.b_1('ana')", "call " + LONG + "('ana')",
            "create user ana password 'ana'", "alter role ana identified by 'ana'", "create user  password 'ana'", "create user " + LONG + "password 'ana'",
            "select 'ana'", "select \\\"a\\\", 'ana'", "select $1, 'ana'", "select ( 'ana'", "select (select 'ana'", "select ((a), 'ana'", "select $1 || 'ana'", "select a, 'ana'", "select f('ana')", "select a = 'ana'",
            "select a <> 'ana'", "select a > 'ana'", "select a | 'ana'", "select a != 'ana'", "select a::int, 'ana'", "select a * 'ana'", "select a ~ 'ana'", "select a % b, 'ana'", "select a / b, 'ana'", "select a + 'ana'",
            "select a 'ana' from b", "select a 'ana'\\nfrom \"b\"", "select a 'ana' from (b", "select a 'ana' from \\nb", "select a 'ana' FROM" + SPACES + "é",
            "\\nselect 'ana'", "x: select 'ana'", "Select" + SPACES + "'ana'",
        }) {
            assertEquals(statement.replace("'ana'", "'[redacted]'") + " - boom", DriverText.clean(statement + " - boom"));
        }
    }

    @Test
    void theAppsOwnTextStays() {
        for (String text : new String[] {
            "insert a b c d into t ('b')", "insert " + "a".repeat(21) + " into t ('b')", "insert into t asked 'b'", "insert into " + LONG + "a ('b')", "insert into (a) 'b'", "insertinto t ('b')", "insert into t" + SPACES + " ('b')",
            "insert into \"" + "a".repeat(101) + "\" values 'b'", "insert into \"\" values 'b'", "insert into \"a\nb\" values 'b'", "insert into a\"b\"" + "c".repeat(299) + " ('b')", "insert" + SPACES + " into t ('b')",
            "merge into t x y using 'b'", "merge into t " + "a".repeat(61) + " using 'b'", "merge t using 'b'", "merge into t usings 'b'",
            "update set a = 'b'", "update  set a = 'b'", "update " + LONG + "a set a = 'b'", "update a\nb c set a = 'b'", "update t set " + LONG + "a = 'b'", "update t set a b = 'b'", "update t set = 'b'", "update t set" + SPACES + " a = 'b'", "insert into" + SPACES + " t ('b')", "update t reset a = 'b'", "update t tset a = 'b'", "update t" + "\n".repeat(21) + "set a = 'b'", "updated t set a = 'b'",
            "delete from t for 'b'", "delete t where 'b'", "delete from t wherever 'b'",
            "with a like ('b')", "with a () as ('b')", "with a (" + "b".repeat(1001) + ") as ('b')", "with a (b as ('b')", "with a as not ('b')", "with a as notmaterialized ('b')", "with a as b ('b')",
            "call f ('b')", "call me 'b'", "call " + LONG + "a('b')", "call ('b')",
            "create user ana passwords 'b'", "create user password 'b'", "update \\nset a = 'b'", "create table ana password 'b'", "create user " + LONG + "a password 'b'", "create user a\nb password 'b'", "create users ana password 'b'",
            "select a 'b'", "select a - 'b'", "select a +b 'b'", "select (a) 'b'", "select (selected 'b'", "select a) 'b'", "select a and 'b'", "select 5x 'b'", "select 5 - b 'b'", "select 5 -5 'b'", "select 5- 5 'b'", "select 5 asked 'b'", "select " + "5".repeat(302) + ", 'b'", "select " + "5".repeat(301) + " = 'b'", "select" + SPACES + " 'b'", "select a 'b' from 5", "select a 'b' from", "select a 'b' xfrom b", "select a 'b' nfrom b", "select a 'b' from " + SPACES + "b",
            "select \\(a) 'b'", "select " + LONG + "a, 'b'", "select a 'b' fromage a", "select! 'b'", "éselect 'b'", "1select 'b'", "tselect 'b'", "\\xselect 'b'",
        }) {
            assertEquals(text + " - boom", DriverText.clean(text + " - boom"));
        }
    }

    @Test
    void onlyTheValuesOfTheStatementLeave() {
        for (String[] k : new String[][] {
            {"a 7, .5, 1.5e+3, 1e-3x, 0x1e-3, 1e", "a [redacted], [redacted], [redacted], [redacted]x, [redacted]-[redacted], [redacted]"},
            {"$1 ?2 :3 a:4 a[1:3] #5 #a5 @p6 t7 t.8b t.8.9 é1", "$1 ?2 :3 a:[redacted] a[[redacted]:[redacted]] #[redacted] #a5 @p6 t7 t.8b t.8[redacted] é1"},
            {"$a$x$b$y$a$ $ $$b$$ $a#$ b $a#$ \\n1 \\x2", "[redacted] $ [redacted] [redacted] \\n[redacted] \\x2"},
            {"a.", "a."}, {".", "."}, {"\\", "\\"}, {"$", "$"}, {"$a", "$a"}, {":", ":"}, {"#", "#"}, {"'", "'"}, {"5", "[redacted]"}, {"5e-", "[redacted]-"},
            {"\"a b\" \"a@b\" \"\" ''", "\"a b\" \"[redacted]\" \"\" ''"},
        }) {
            assertEquals("Failed query: " + k[1], DriverText.clean("Failed query: " + k[0]));
        }
        for (String[] k : new String[][] {
            // up to the last dash of each piece, which the stack ends
            {"select 'ana' - a - 'b' - c 'd'", "select '[redacted]' - a - '[redacted]' - c 'd'"},
            {"select 'ana' - a\\n  at b\nselect 1, 'ana' - 5\n" + SPACES + " at 'b' - c", "select '[redacted]' - a\\n  at b\nselect [redacted], '[redacted]' - [redacted]\n" + SPACES + " at '[redacted]' - c"},
            {"select 'ana - a\n at b", "select '[redacted] - a\n at b"}, {"select $a$ana - a", "select [redacted] - a"},
            // or up to the last thing a database says, and what looks like one in a value is not the end
            {"save insert into t values ('a: ERROR: b', 'ana') - c", "save insert into t values ('[redacted]', '[redacted]') - c"},
            {"save insert into t values ('a - b', 'ana'): ERROR: c", "save insert into t values ('[redacted]', '[redacted]'): ERROR: c"},
            // a select of a number
            {"select 5 as 'ana' - x", "select [redacted] as '[redacted]' - x"}, {"select 5) 'ana' - x", "select [redacted]) '[redacted]' - x"}, {"select 5::int 'ana' - x", "select [redacted]::int '[redacted]' - x"},
            {"select 5 - 'ana' - x", "select [redacted] - '[redacted]' - x"}, {"select 5 / 5 'ana' - x", "select [redacted] / [redacted] '[redacted]' - x"}, {"select " + "5".repeat(301) + ", 'ana' - x", "select [redacted], '[redacted]' - x"},
            {"select " + "5".repeat(300) + " = 'ana' - x", "select [redacted] = '[redacted]' - x"},
            {"select 'ana' - a\nat 'ana' - b", "select '[redacted]' - a\nat '[redacted]' - b"},
            // the word the database did not understand, whole and before the dash
            {"x frmx 'b' frm 'ana' - near \"frm\"", "x frmx 'b' frm '[redacted]' - near \"frm\""}, {"frm 'ana' - near \"frm\"", "frm '[redacted]' - near \"frm\""}, {"x 'b' xfrm - near 'frm'", "x 'b' xfrm - near 'frm'"},
            {"x\\nfrm 'ana' - a near \\\"frm\\\"", "x\\nfrm '[redacted]' - a near \\\"frm\\\""}, {"with 'ana' - near \"\"", "with '[redacted]' - near \"\""},
            {"with 'ana' - " + "a".repeat(247) + " near \"x\"", "with '[redacted]' - " + "a".repeat(247) + " near \"x\""}, {"with 'b' - " + "a".repeat(248) + " near \"x\"", "with 'b' - " + "a".repeat(248) + " near \"x\""},
            {"with 'b' - a\nb near \"x\"", "with 'b' - a\nb near \"x\""}, {"with 'b' - it's near \"x\"", "with 'b' - it's near \"x\""}, {"with 'b' - near x", "with 'b' - near x"}, {"withs 'b' - near \"x\"", "withs 'b' - near \"x\""},
            {"with 'b' - a\n at c\nwith 'ana' - near \"x\"", "with 'b' - a\n at c\nwith '[redacted]' - near \"x\""},
            {"no such column: a b; no such column: a@b", "no such column: a b; no such column: [redacted]"}, {"no such column: a:b", "no such column: [redacted]"}, {"no such column: 'a@b", "no such column: 'a@b"},
            {"` invocation" + "a".repeat(1998) + "{\nb\n\nc", "` invocation" + "a".repeat(1998) + "{\n[redacted]\n\nc"}, {"` invocation" + "a".repeat(1999) + "{\nb\n\nc", "` invocation" + "a".repeat(1999) + "{\nb\n\nc"},
        }) {
            assertEquals(k[1], DriverText.clean(k[0]));
        }
    }

    /** Where a statement ends is not always certain, and what any of the readings of the text hides is hidden. */
    @Test
    void whatAnyReadingHidesLeaves() {
        for (String[] k : new String[][] {
            // two logs in one text: the dash in a value of the second is not the end of the first
            {"boom: update t set a = 'ana' where b = 7: pq: x; update t set a = ' - ', b = 'ana'", "boom: update t set a = '[redacted]' where b = [redacted]: pq: x; update t set a = '[redacted]', b = '[redacted]'"},
            {"x - no such table: y, delete quick from t where a = 'ana'", "x - no such table: y, delete quick from t where a = 'ana'"},
            {"Duplicate entry 'ana' for key 'b' caused by delete quick from t where a = 'ana'", "Duplicate entry '[redacted]' for key 'b' caused by delete quick from t where a = '[redacted]'"},
            {"[\"Duplicate entry 'ana' for key 'b'\",\"delete from t where a = 'ana'\"]", "[\"Duplicate entry '[redacted]' for key 'b'\",\"delete from t where a = '[redacted]'\"]"},
            // with nothing of a database's in it, a dash starts no statement in the app's own text
            {"job 7 - insert into people (a) values (5)", "job 7 - insert into people (a) values (5)"},
        }) {
            assertEquals(k[1], DriverText.clean(k[0]));
        }
    }

    @Test
    void theColoursOfALogAreTakenOutOnce() {
        String query = "QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' ";
        assertEquals("QUERY OK db=0.5ms SELECT a FROM t WHERE b = '[redacted]' x", DriverText.clean(query + "\u001b[0mx"));
        String nested = query + "\u001b".repeat(3000) + "[0m".repeat(3000);
        assertEquals("[redacted]", assertTimeoutPreemptively(Duration.ofSeconds(5), () -> DriverText.clean(nested)));
    }

    @Test
    void aStatementWithMoreWordsIsBlanked() {
        for (String word : new String[] {
            "merge into t", "update or ignore t", "update low_priority t", "update only t", "update  join", "update t a inner join b on", "delete quick from t", "delete from only t",
            "replace delayed into t", "insert into t as b", "insert or ignore into t\\n as b", "MERGE\\ninto t",
        }) {
            int end = word.replace('\\', ' ').indexOf(' ');
            assertEquals("a " + "x".repeat(end) + word.substring(end), ExtraWords.blank("a " + word));
        }
        for (String plain : new String[] {
            "merge t", "amerge into t", "update t set a", "update ort", "update t\n join b", "update " + LONG + "a join b", "update join", "updates or", "update", "delete from t", "replace into t",
            "insert into t (as)", "insert a b c d into t as b", "insert into " + LONG + "a as b", "insert into t", "select a", "with a as",
        }) {
            assertEquals(plain, ExtraWords.blank(plain));
        }
    }

    @Test
    void whatNeverEndsIsReadOnce() {
        for (String piece : new String[] {"update a set ", "create user a ", "select a from ", "select a b ", "insert into a ", "with a as ", "frm - a near \"b\" ", "$a$", "call a", "no such column: ", "unknown operator: a ", "\\n\\n at"}) {
            String endless = piece.repeat(400_000 / piece.length()) + " - x";
            assertTimeoutPreemptively(Duration.ofSeconds(4), () -> DriverText.clean(endless), piece);
        }
    }
}
