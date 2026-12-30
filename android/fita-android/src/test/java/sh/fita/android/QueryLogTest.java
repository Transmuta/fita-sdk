package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** The queries in a log, besides the cases of the contract: Android's own, and the limits of each shape. */
class QueryLogTest {
    private static final class MysqlError extends RuntimeException {
        private static final long serialVersionUID = 1L;
    }

    private static Map<String, Object> map(Object... pairs) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i < pairs.length; i += 2) m.put((String) pairs[i], pairs[i + 1]);
        return m;
    }

    private static Map<String, Object> log(Object... pairs) {
        return Redact.redactItem("log", map(pairs), new Redact.Policy(null, null, null, false));
    }

    @Test
    void whatTheDatabaseOfTheDeviceWritesInLogcat() {
        for (String[] k : new String[][] {
            // SQLiteConnection
            {"executeForCursorWindow took 3ms - succeeded, sql=\"SELECT * FROM \"people\" WHERE email = 'ana' AND n = ? AND a = 7\", bindArgs=[\"a\"], path=/x, b]\", 5, null], path=/data/shop.db",
                "executeForCursorWindow took 3ms - succeeded, sql=\"SELECT * FROM \"people\" WHERE email = '[redacted]' AND n = ? AND a = [redacted]\", bindArgs=[[redacted]], path=/data/shop.db"},
            {"executeForString took 1ms - succeeded, sql=\"SELECT a FROM b\", path=/data/shop.db, result=\"ana \"b\"\"", "executeForString took 1ms - succeeded, sql=\"SELECT a FROM b\", path=/data/shop.db, result=\"[redacted]\""},
            {"executeForString took 1ms - succeeded, sql=\"SELECT a FROM b\", path=/data/shop.db, result=\"ana", "executeForString took 1ms - succeeded, sql=\"SELECT a FROM b\", path=/data/shop.db, result=\"[redacted]"},
            {"executeForLong took 1ms - succeeded, sql=\"SELECT a FROM b\", bindArgs=[5], path=/data/shop.db, result=41", "executeForLong took 1ms - succeeded, sql=\"SELECT a FROM b\", bindArgs=[[redacted]], path=/data/shop.db, result=[redacted]"},
            {"prepare took 0ms - failed, sql=\"SELECT * FRO people WHERE a = 'ana'\", path=/data/shop.db", "prepare took 0ms - failed, sql=\"SELECT * FRO people WHERE a = '[redacted]'\", path=/data/shop.db"},
            {"prepare took 0ms - failed, sql=\"SELECT 'ana", "prepare took 0ms - failed, sql=\"SELECT '[redacted]"},
            {"execute took 1ms - succeeded, sql=\"DELETE FROM a\", bindArgs=[\"ana", "execute took 1ms - succeeded, sql=\"DELETE FROM a\", bindArgs=[[redacted]"},
            // SQLiteStatements and SQLiteTime
            {"/data/shop.db: \"SELECT * FROM people WHERE email = 'ana' AND \"name\" = 'b'\"\n", "/data/shop.db: \"SELECT * FROM people WHERE email = '[redacted]' AND \"name\" = '[redacted]'\"\n"},
            {"/data/shop.db: \"INSERT INTO people(email) VALUES ('ana')\" took 0.120 ms", "/data/shop.db: \"INSERT INTO people(email) VALUES ('[redacted]')\" took 0.120 ms"},
            // what Room writes of an @Update, with SQLite's own "or"
            {"/data/shop.db: \"UPDATE OR ABORT `people` SET `id` = 4932,`email` = 'ana' WHERE `id` = 4932\"", "/data/shop.db: \"UPDATE OR ABORT `people` SET `id` = [redacted],`email` = '[redacted]' WHERE `id` = [redacted]\""},
            {"/data/shop.db: \"update or replace people set email = 'ana'\" took 0.120 ms", "/data/shop.db: \"update or replace people set email = '[redacted]'\" took 0.120 ms"},
            {"(1) no such table: peple in \"UPDATE OR IGNORE peple SET email = 'ana'\"", "(1) no such table: peple in \"UPDATE OR IGNORE peple SET email = '[redacted]'\""},
            // SQLiteLog
            {"(1) near \"selct\": syntax error in \"selct * from people where a = 'ana'\"", "(1) near \"selct\": syntax error in \"selct * from people where a = '[redacted]'\""},
            {"(1) no such table: peple in \"SELECT * FROM peple WHERE a = 'ana'\"", "(1) no such table: peple in \"SELECT * FROM peple WHERE a = '[redacted]'\""},
            {"(1555) statement aborts at 7: [INSERT INTO people(id) VALUES('ana')] UNIQUE constraint failed: people.id", "(1555) statement aborts at 7: [INSERT INTO people(id) VALUES('[redacted]')] UNIQUE constraint failed: people.id"},
            {"(1555) statement aborts at 7: UNIQUE constraint failed: people.id; [INSERT INTO people(id) VALUES(1)]", "(1555) statement aborts at 7: UNIQUE constraint failed: people.id; [INSERT INTO people(id) VALUES([redacted])]"},
            {"(21) bind on a busy prepared statement: [SELECT * FROM people WHERE a = 'ana']", "(21) bind on a busy prepared statement: [SELECT * FROM people WHERE a = '[redacted]']"},
            {"Could not reset prepared statement due to an exception.  Removing it from the cache.  SQL: SELECT * FROM people WHERE a = 'ana'", "Could not reset prepared statement due to an exception.  Removing it from the cache.  SQL: SELECT * FROM people WHERE a = '[redacted]'"},
            // SQLiteDatabase, with the stack after it or not
            {"Error inserting name=ana maria age=41", "Error inserting name=[redacted]"},
            {"Error inserting name=ana\n\tat a.b(C.java:1)", "Error inserting name=[redacted]\n\tat a.b(C.java:1)"},
        }) {
            assertEquals(k[1], DriverText.clean(k[0]));
            assertEquals(k[1], DriverText.clean(k[1]), "again");
        }
    }

    @Test
    void whatRoomGivesItsCallback() {
        List<Object> args = Arrays.asList("ana@example.com", "O'Brien", null, 5);
        for (String[] k : new String[][] {
            {"SQL Query: SELECT * FROM people WHERE email = ? SQL Args: ", ""}, {"Query: SELECT * FROM people WHERE a = ?, bindArgs=", ""},
            {"SELECT * FROM people WHERE a = ? params: ", " in 5ms"}, {"DEBUG: INSERT OR ABORT INTO `people` (`id`) VALUES (?) arguments ", ""},
        }) {
            assertEquals(k[0] + "[[redacted]]" + k[1], DriverText.clean(k[0] + args + k[1]));
            assertEquals(k[0] + "[]" + k[1], DriverText.clean(k[0] + "[]" + k[1]));
        }
        // a value with a line break in it, and a list that was cut
        assertEquals("Query: SELECT a FROM b WHERE c = ? args: [[redacted]]", DriverText.clean("Query: SELECT a FROM b WHERE c = ? args: [Ana\nMaria, 41]"));
        assertEquals("Query: SELECT a FROM b WHERE c = ? args: [[redacted]", DriverText.clean("Query: SELECT a FROM b WHERE c = ? args: [Ana\nMaria, 41"));
    }

    @Test
    void theAppsOwnTextStays() {
        for (String text : new String[] {
            "Error inserting 5 rows", "Error inserting =5", "Error inserting user id 5", "Error inserting name=", "(283) recovered 5 frames from WAL file /data/shop.db-wal",
            "message: \"please select one of 5\"", "statement aborts at 7", "statement aborts at 7" + " ".repeat(300) + "[5]", "started with args: [5, a]", "failed in \"step 5\"",
            // of the ORMs, cut short or with something else in them
            "QUERY OK db=5", "QUERY OK x 5", "QUERY OK\n db=5 select 'a'", "QUERY OK " + "x".repeat(300) + " db=5\nselect 'a'", "QUERY OK db=x 5\n", "QUERY OK db=5" + " ".repeat(500) + "\nselect", "[ms] [rows:1] 5", "[.5ms] [rows:1] select", "[5.ms] [rows:1] 5", "5ms] [rows:1] 5", "[5ms] [rows:x] 5",
            "typeorm:query:other 5", "prisma:queryx 5", "CommandTimeout=''] update 5", "CommandTimeout='x'] update 5", "__knexQueryUid 5", "__knexQueryUid: '', sql: '5", "__knexQueryUid: 'a b', sql: '5", "__knexQueryUid: 'a' sql: '5", "__knexQueryUid: 'a', sq: '5", "__knexQueryUid: 'a', sql: 5",
            "Executes (default): select 'a'", "Executing (other): select 'a'", "Executing (0123): select 'a'", "Executing (default) select 'a'", "(1.01) select 'a'", "0.001) select 'a'", "(0.001)select 'a'", "()  select 'a'", "( ms)  select 'a'", "xms)  select 'a'", "(5ms)select 'a'",
            "subquery: select 'a'", "query is late: select 'a'", "Slow query took  milliseconds [select 'a'", "Slow query took 5 seconds [select 'a'", "xSlow query took 5 milliseconds [select 'a'",
            "[generated in 5] select", "[generated in\n5] (5)", "[generatedin 5] (5)", "[dialect  does not support caching] (5)", "[dialect x supports caching] (5)", "[generated in " + "x".repeat(201) + "] (5)",
            // almost a whole statement
            "x select a from b where c = 5", "please: do it (5)", "do sleepy(5)", "do json_(5)", "do json_" + "x".repeat(31) + "(5)", "select a from b with 5", "select a from b where c 5", "select a from b where c\n= 5", "select a from b where " + "x".repeat(301) + "= 5", "select a from b order 5", "select a from b limit x 5", "select a from b left c 5", "select a from b join c 5",
            "select a from b where winning like5", "select a from b where c is 5", "insert into t (5", "insert into t () values 5", "insert into t (a) 5", "with a as (5)", "with a as (selected 5)", "update a set 5", "update a b c set d = 5", "delete from a where 5", "merge into a using 5", "(select a from b where c = 5",
            "     select a from b where c = 5", "selct 'ana'", "Query: slct 5", "Query: updated 5", "Query: selection 5", "Query: selct", "Query: sel_ct 5", "Query: xelcts 5",
        }) {
            assertEquals(text, DriverText.clean(text));
        }
    }

    @Test
    void theQueryStaysAndItsValuesLeave() {
        for (String[] k : new String[][] {
            {"QUERY ERROR db=5ms\\nselect 'a'", "QUERY ERROR db=5ms\\nselect '[redacted]'"}, {"QUERY OK db=5ms select 'a'", "QUERY OK db=5ms select '[redacted]'"}, {"[5ms] [rows:-1] select 'a'", "[5ms] [rows:-1] select '[redacted]'"},
            {"{\"__knexQueryUid\":\"a-1\",\"sql\":\"select 'a'", "{\"__knexQueryUid\":\"a-1\",\"sql\":\"select '[redacted]'"}, {"\\\"__knexQueryUid\\\":\\\"a\\\",\\\"sql\\\":\\\"select 'a'", "\\\"__knexQueryUid\\\":\\\"a\\\",\\\"sql\\\":\\\"select '[redacted]'"},
            {"Executed (01234567-89ab-cdef-0123-456789abcdef): show 5", "Executed (01234567-89ab-cdef-0123-456789abcdef): show [redacted]"}, {"Executing (default): select 1; null, 'a'", "Executing (default): select [redacted]; [redacted]"},
            {"Slow query took 5 milliseconds [select 'a'", "Slow query took 5 milliseconds [select '[redacted]'"}, {"[Hibernate] select 'a'", "[Hibernate] select '[redacted]'"}, {"[Hibernate: select 'a'", "[Hibernate: select '[redacted]'"},
            {"Query: slect 5", "Query: slect [redacted]"}, {"Query: seelect 5", "Query: seelect [redacted]"}, {"Query: updte 5", "Query: updte [redacted]"}, {"Query: dalete 5", "Query: dalete [redacted]"},
            {"Query: /* 5 */ /* a */ select 'a'", "Query: /* [redacted] */ /* a */ select '[redacted]'"}, {"Query: select 'a' /* a", "Query: select '[redacted]' /* a"},
            // whole ones
            {"[db] update a as b set c = 5", "[db] update a as b set c = [redacted]"}, {"> delete from a \"b c\" where d in (5)", "> delete from a \"b c\" where d in ([redacted])"}, {"x\\ndelete from a using b where c = 5", "x\\ndelete from a using b where c = [redacted]"},
            {"with recursive a (b) as (insert into c values (5))", "with recursive a (b) as (insert into c values ([redacted]))"}, {"do json_a(5)", "do json_a([redacted])"}, {"do get_lock('a')", "do get_lock('[redacted]')"},
            {"select a from b left outer join c using (d), 5", "select a from b left outer join c using (d), [redacted]"}, {"select a from b group by c, 5", "select a from b group by c, [redacted]"}, {"select a from b offset 5", "select a from b offset [redacted]"},
            {"select a from b where c is not null or 5", "select a from b where c is not null or [redacted]"}, {"select a from b where c between 5 and 6", "select a from b where c between [redacted] and [redacted]"}, {"replace into a set b = 5", "replace into a set b = [redacted]"},
            // up to what the driver says
            {"select a from b where c = 5 - boom 5", "select a from b where c = [redacted] - boom 5"}, {"select a from b where c = 5 - d.e and 5", "select a from b where c = [redacted] - d.e and [redacted]"}, {"select a from b where c = 5: pq: boom 5", "select a from b where c = [redacted]: pq: boom 5"},
            {"select a from b where c = 5\n  ↳ app:5", "select a from b where c = [redacted]\n  ↳ app:5"},
            // how long it took is not a value, and a parameter is
            {"select a from b where c = ? 5ms 1.2s 3µs 4x [true]", "select a from b where c = ? 5ms 1.2s 3µs [redacted] [[redacted]]"}, {"select a from b where c = ? [\n 5,\n 6\n]", "select a from b where c = ? [[redacted]]"},
            {"select a from b where c = ? {\"d\": 5", "select a from b where c = ? {[redacted]"}, {"select a from b where c = ? [\\'d\\']", "select a from b where c = ? [[redacted]]"}, {"select a from b where c = ? {\\'d\\'} [", "select a from b where c = ? {[redacted]} ["},
            {"select a from b where [c] = 5 [falsely] {d}", "select a from b where [c] = [redacted] [falsely] {d}"},
            // a comment that never ends, and an escape
            {"select a from b where c like '5' escape '\\' and d = '5'", "select a from b where c like '[redacted]' escape '[redacted]' and d = '[redacted]'"}, {"select a from b where unescape '\\' and d = '5'", "select a from b where unescape '[redacted]'"},
            {"select a from b where c like 'x' escape\\n'\\'", "select a from b where c like '[redacted]' escape\\n'[redacted]'"},
        }) {
            assertEquals(k[1], DriverText.clean(k[0]));
        }
    }

    @Test
    void theLoggerSaysThatItIsAQuery() {
        for (String[] k : new String[][] {
            {"  Row (5, 6) x", "  Row ([redacted]) x"}, {"{'a': 5", "{[redacted]"}, {"[]", "[[redacted]]"}, {"pragma user_version = 5", "pragma user_version = [redacted]"}, {"slect 5", "slect [redacted]"}, {"5 done", "5 done"},
            {"no such table: a[raw sql] (5)\nb", "no such table: a[raw sql] ([redacted])\nb"}, {"[1] Query: select a from b where c in ('ana')", "[1] Query: select a from b where c in ('[redacted]')"},
            // what comes after the parameters is one more, and what was hidden does not come back
            {"(a: select b from c where d = 5 and e = f) 6", "([redacted]) [redacted]"}, {"([redacted]) x\nselect a from b where c = 5", "([redacted]) x\nselect a from b where c = [redacted]"},
        }) {
            assertEquals(k[1], log("logger", "ActiveRecord::Base", "message", k[0]).get("message"));
        }
        assertEquals("(5)", log("logger", 5, "message", "(5)").get("message"));
    }

    @Test
    void aLoggerNeverHidesLess() {
        for (String[] k : new String[][] {
            {"[db] select a from b where c = 'ana'", "[[redacted]] select a from b where c = '[redacted]'"}, {"[db: select a from b where c = 'ana'", "[[redacted]"}, {"(x) 5, Key (email)=(ana) already exists.", "([redacted]) already exists."},
            {"[db", "[[redacted]"}, {"{db} invalid UUID \"ana\"", "{[redacted]} invalid UUID \"[redacted]\""}, {"[redacted]a [b]", "[redacted]a [b]"}, {" ([redacted]) x", " ([redacted]) x"}, {"[f(5), 6]", "[[redacted]]"}, {"[a, 5] ]", "[[redacted]]"}, {"( ", "([redacted]"},
        }) {
            assertEquals(k[1], log("logger", "gorm", "message", k[0]).get("message"));
        }
        // GORM's fields say that a double quote is around a value, whoever the logger is
        Map<String, Object> trace = map("sql", "select a from b where c = \"ana\"", "rows", 0, "duration", "0.1ms");
        for (String logger : new String[] {"gorm", "app"}) {
            assertEquals(map("sql", "select a from b where c = \"[redacted]\"", "rows", 0, "duration", "0.1ms"), log("logger", logger, "trace", trace).get("trace"));
        }
    }

    @Test
    void anObjectWithAQueryWrittenAsText() {
        for (String[] k : new String[][] {
            {"{\"sql\":\"select a from b where c = ?\",\"bindings\":[\"ana\",5],\"time\":5}", "{\"sql\":\"select a from b where c = ?\",\"bindings\":[[redacted]],\"time\":5}"},
            {"{ query: 'select a from b where c = 5', params: [ 'ana' ] }", "{ query: 'select a from b where c = [redacted]', params: [[redacted]] }"},
            {"{\"sql\": \"select * from t where a = 1\", \"ms\": 5}", "{\"sql\": \"select * from t where a = [redacted]\", \"ms\": 5}"},
            // cut short
            {"{\"sql\":\"select a from b where c = ?\",\"bindings\":[\"ana", "{\"sql\":\"select a from b where c = ?\",\"bindings\":[[redacted]"},
            // the app's own, and one that is not a query
            {"{\"query\":\"shoes\",\"params\":[5]}", "{\"query\":\"shoes\",\"params\":[5]}"}, {"{\"params\":[5]}", "{\"params\":[5]}"}, {"query: shoes, params: [5]", "query: shoes, params: [5]"},
        }) {
            assertEquals(k[1], DriverText.clean(k[0]));
        }
    }

    @Test
    void whatComesFirstIsReadFirst() {
        for (String[] k : new String[][] {
            {"Key (email)=(ana (0.001) select 'x) already exists.", "Key (email)=([redacted]"}, {"invalid UUID \"a [SQL: select 'x\"", "invalid UUID \"[redacted]"},
            {"[SQL: select 'Key (email)=(ana'] boom", "[SQL: select '[redacted]"},
            // Python's addresses, pgx's and EF Core's
            {"'a'b' does not appear to be an IPv4 or IPv6 address", "'[redacted]' does not appear to be an IPv4 or IPv6 address"}, {"b'ana' does not appear to be an IPv4 or IPv6 network", "b'[redacted]' does not appear to be an IPv4 or IPv6 network"}, {"it does not appear to be an IPv4 or IPv6 address", "it does not appear to be an IPv4 or IPv6 address"},
            {"unable to encode \"ana\" into binary format for int4 (OID 23): x", "unable to encode [redacted] into binary format for int4 (OID 23): x"}, {"unable to encode it 5", "unable to encode it 5"},
            {"[Parameters=[@p0='?' (DbType = Int32), @p1='?'], x 5", "[Parameters=[@p0='?' (DbType = Int32), @p1='?'], x 5"}, {"[Parameters=[@p0='?' (DbType = Int32", "[Parameters=[[redacted]"}, {"[Parameters=[@p0='ana'", "[Parameters=[[redacted]"}, {"[Parameters=[='?']", "[Parameters=[[redacted]"},
            {"[Parameters=[@p='a], CommandType='b'], CommandType='Text'", "[Parameters=[[redacted]], CommandType='Text'"},
        }) {
            assertEquals(k[1], DriverText.clean(k[0]));
        }
    }

    @Test
    void theParametersOfAMessageThatIsAQuery() {
        String query = "select a from b where c = ?";
        assertEquals(map("message", query, "0", "[redacted]", "12", "[redacted]", "page", 5, "context", "[redacted]"), log("message", query, "0", "ana", "12", 5, "page", 5, "context", Arrays.asList("ana")));
        assertEquals(map("msg", query, "Context", "[redacted]", "1234567890", 5), log("msg", query, "Context", map("0", "ana"), "1234567890", 5));
        assertEquals(map("message", query, "context", "[redacted]"), log("message", query, "context", new int[] {5}));
        // the app's own fields, and a message that waits for nothing
        assertEquals(map("message", query, "context", map("page", 5)), log("message", query, "context", map("page", 5)));
        assertEquals(map("message", query, "context", "home"), log("message", query, "context", "home"));
        for (Object message : new Object[] {"select a from b", "ready? 5", 5}) assertEquals(map("message", message, "0", 5), log("message", message, "0", 5));
    }

    @Test
    void howLongItTookToDecodeIsNotACode() {
        assertEquals("QUERY OK db=1.1ms decode=1.5ms", DriverText.clean("QUERY OK db=1.1ms decode=1.5ms"));
        Redact.Policy policy = Redact.Policy.defaults();
        for (String time : new String[] {"1.5ms", "3us", "3\u00b5s", "12s"}) assertEquals("decode=" + time, Redact.redactText("decode=" + time, policy));
        for (String other : new String[] {"ana", "1.ms", "123456"}) assertEquals("decode=[redacted]", Redact.redactText("decode=" + other, policy));
    }

    @Test
    void aSecretInAStatementLeavesWhole() {
        // with numbers between dashes, which are values of the statement too
        for (String secret : new String[] {"Bearer ", "eyJhbGci-4932-x.eyJzdWIi-4932-y.", "password=", "/x?api_key="}) {
            String piece = "ab0XhQiS-3090-R22Xa9ea";
            for (String text : new String[] {"select * from t where a = %s and b = 1", "insert into t (a) values (%s)", "updaet %s is not null", "[SQL: select a from b where c = %s]", "Query: select a from b where c = %s, 5"}) {
                for (String logger : new String[] {"app", "gorm"}) {
                    String out = (String) log("logger", logger, "message", text.replace("%s", secret + piece)).get("message");
                    assertFalse(out.contains("ab0X") || out.contains("R22X") || out.contains("eyJ"), out);
                }
            }
            String where = (String) log("sql", "select 5", "where", "a = " + secret + piece + " and b = 5").get("where");
            assertFalse(where.contains("ab0X") || where.contains("R22X") || where.contains("eyJ"), where);
        }
        for (String[] k : new String[][] {
            {"insert into t (a) values (password=ab0XhQiS-3090-R22X, 7)", "insert into t (a) values (password=[redacted], [redacted])"},
            {"syntax error at or near \"{\"token\":['joRp','8S-4932']}\"", "syntax error at or near \"[redacted]\":['[redacted]','[redacted]']}\""},
            // a number is a value of the statement as much as of the field, and a name stays
            {"select a from b where token = 5 and c = 5.5", "select a from b where token = [redacted] and c = [redacted]"}, {"select a from b where api_key = t1.token and c = 5", "select a from b where api_key = t1.token and c = [redacted]"},
            {"select a from b where token = 8S-4932 and c = 5", "select a from b where token = [redacted] and c = [redacted]"}, {"select a from b where user = 8S-x and c = 5", "select a from b where user = [redacted]-x and c = [redacted]"},
            // in any text: long, with letters and digits, and not a function
            {"api_key : abcdef0123456789", "api_key : [redacted]"}, {"api_key: abcdef012345678", "api_key: abcdef012345678"}, {"api_key: abcdefghijklmnopq", "api_key: abcdefghijklmnopq"}, {"api_key: 12345678901-23456", "api_key: 12345678901-23456"}, {"token = abcdef0123456789(5)", "token = abcdef0123456789(5)"},
            {"page: abcdef0123456789", "page: abcdef0123456789"}, {"token = page: abcdef0123456789", "token = page: abcdef0123456789"}, {": abcdef0123456789", ": abcdef0123456789"},
            // a colour of the terminal just before the token
            {"\u001b[0mBearer 8S-4932-joRpTiLi \u001b[1mselect a from b where c = 5", "Bearer [redacted] select a from b where c = [redacted]"},
        }) {
            assertEquals(k[1], Redact.redactText(k[0], Redact.Policy.defaults()));
        }
        assertEquals("select * from t where a = Bearer [redacted] and b = [redacted]", Redact.redactText("select * from t where a = Bearer 8S-4932-joRpTiLi and b = 1", Redact.Policy.defaults()));
    }

    @Test
    void theParametersBesideTheQuery() {
        Object[] none = {};
        assertEquals(map("sql", "/* a */ select '[redacted]'", "ARGS", "[redacted]", "binds", Collections.emptyList(), "params", new ArrayList<>(), "bind", true, "values", null),
                log("sql", new StringBuilder("/* a */ select 'a'"), "ARGS", new Object[] {5}, "binds", Collections.emptyList(), "params", none, "bind", true, "values", null));
        // only where there is a query
        assertEquals(map("sql", 5, "args", 5, "where", "a = 5"), log("sql", 5, "args", 5, "where", "a = 5"));
        assertEquals(map("where", 5, "plain", true, "raw", true), log("where", 5, "plain", true, "raw", true));
        assertEquals(map("consideredValues", "[redacted]"), log("consideredValues", 5));
    }

    @Test
    void whatIsBetweenDoubleQuotesInMysql() {
        String text = "select a from b where c = \"ana\" - boom";
        String clean = "select a from b where c = \"[redacted]\" - boom";
        for (Map<String, Object> error : Arrays.asList(
                map("code", "ER_DUP_ENTRY"), map("name", "MariaDbError"), map("error.errno", 1062, "error.sqlState", "23000"), map("stack", "at /app/node_modules/mysql2/lib/a.js:1"))) {
            assertEquals(clean, log("message", text, "error", error).get("message"), "" + error);
        }
        for (Map<String, Object> error : Arrays.asList(map("code", "23505"), map("errno", 1062), map("stack", "at mysql"), map("name", 5))) {
            assertEquals(text, log("message", text, "err", error).get("message"), "" + error);
        }
        assertEquals(clean, log("message", text, "error", new MysqlError()).get("message"));
        assertEquals(text, log("message", text, "error", new IllegalStateException()).get("message"));
        Map<String, Object> frame = map("module", "com.mysql.cj.jdbc.ClientPreparedStatement");
        Map<String, Object> value = map("type", "SQLException", "value", text, "stacktrace", map("frames", Collections.singletonList(frame)));
        Map<String, Object> event = Redact.redactItem("error", map("exception", map("values", Arrays.asList(5, value))), Redact.Policy.defaults());
        assertEquals(clean, ((Map<?, ?>) ((List<?>) ((Map<?, ?>) event.get("exception")).get("values")).get(1)).get("value"));
    }
}
