package sh.fita.android;

import java.util.ArrayList;
import java.util.List;

/**
 * An object with a query, turned into text: {@code {"query":"select … = ?","bindings":["ana"],"time":0.5}}. The query
 * stays without its values, and the parameters leave. With no statement in it, the text is the app's. The rule is in
 * {@code contract/driver_text.json}, under {@code query_logs_about}.
 */
final class QueryObject {
    // the spaces before the separator and after it
    private static final int BEFORE = 4;
    private static final int AFTER = 20;

    private final String text;
    private final StatementStart start;
    private final List<int[]> fields = new ArrayList<>(); // where the value starts and ends, and 1 for a query
    private boolean hasQuery;

    // the field that read() found
    private int end;
    private int from;
    private int to;
    private boolean isField;
    private boolean isQuery;

    private QueryObject(String text) {
        this.text = text;
        start = new StatementStart(text);
    }

    static String hide(String text, boolean mysql, FirstSentence order) {
        // knex's has a rule of its own
        if ((text.indexOf('{') < 0 && text.indexOf('[') < 0) || !hasName(text) || text.contains("__knexQueryUid")) return text;
        QueryObject object = new QueryObject(text);
        object.read(order == null ? null : order.new In(text));
        return object.hasQuery ? object.hide(mysql) : text;
    }

    private static boolean hasName(String text) {
        for (int at = 0; at < text.length(); at++) {
            char c = text.charAt(at);
            if ("sSqQrR".indexOf(c) < 0) continue;
            for (String name : QueryFields.QUERIES) if (text.regionMatches(true, at, name, 0, name.length())) return true;
        }
        return false;
    }

    private void read(FirstSentence.In sentences) {
        int last = 0;
        for (int at = 0; at < text.length(); ) {
            boolean opens = ",{([".indexOf(text.charAt(at)) >= 0 || DriverText.isSpace(text.charAt(at));
            if (!(at == 0 && read(0)) && !(opens && read(at + 1))) {
                at++;
                continue;
            }
            int index = at;
            at = Math.max(end, index + 1);
            if (!isField) continue;
            if (isQuery && sentences != null && sentences.isBetween(last, index)) return;
            fields.add(new int[] {from, to, isQuery ? 1 : 0});
            hasQuery |= isQuery;
            last = to;
            at = Math.max(at, to);
        }
    }

    /** Is there a name at {@code at}, and then a separator and a value? */
    private boolean read(int at) {
        int open = quoteEnd(at, "'\"");
        int name = open < 0 ? at : open;
        int after = name;
        while (after < text.length() && DriverText.isLetter(text.charAt(after))) after++;
        if (after == name || after - name > QueryFields.LONGEST) return false;
        String field = text.substring(name, after);
        isQuery = QueryFields.isQuery(field);
        if (!isQuery && !QueryFields.isBind(field)) return false;
        int close = quoteEnd(after, "'\"");
        int separator = blanksEnd(close < 0 ? after : close, BEFORE);
        boolean arrow = text.startsWith("=>", separator);
        if (!arrow && !text.startsWith(":", separator)) return false;
        int value = blanksEnd(separator + (arrow ? 2 : 1), AFTER);
        // the same quotes on both sides, with the same backslashes
        boolean isSame = (open < 0 ? "" : text.substring(at, open)).equals(close < 0 ? "" : text.substring(after, close));
        return readValue(value, isSame);
    }

    private boolean readValue(int value, boolean isNamed) {
        int inside = quoteEnd(value, "'\"`");
        boolean isQuoted = inside >= 0;
        boolean isGroup = !isQuoted && value < text.length() && (text.charAt(value) == '[' || text.charAt(value) == '{');
        end = isQuoted ? inside : isGroup ? value + 1 : numberEnd(value);
        if (end < 0) return false;
        isField = isNamed && !text.startsWith(Redact.REDACTED, end - 1) && (!isQuery || (isQuoted && start.is(end, text.length())));
        if (!isField) return true;
        from = isQuoted || isGroup ? end : value;
        to = end;
        if (isQuoted) {
            int past = ObjectText.closingQuote(text, value, end - 1);
            to = past < 0 ? text.length() : past - (end - value);
        } else if (isGroup) {
            to = ObjectText.closingBracket(text, value);
            if (text.charAt(to - 1) == ']' || text.charAt(to - 1) == '}') to--;
        }
        return true;
    }

    private int numberEnd(int from) {
        int at = text.startsWith("-", from) ? from + 1 : from;
        if (at >= text.length() || !DriverText.isDigit(text.charAt(at))) return -1;
        while (at < text.length() && (StatementWords.isWordChar(text.charAt(at)) || text.charAt(at) == '.')) at++;
        return at;
    }

    /** After the quote at {@code at} and the backslashes before it, or -1. */
    private int quoteEnd(int at, String quotes) {
        int quote = at;
        while (quote < text.length() && text.charAt(quote) == '\\') quote++;
        return quote < text.length() && quotes.indexOf(text.charAt(quote)) >= 0 ? quote + 1 : -1;
    }

    private int blanksEnd(int from, int max) {
        int at = from;
        while (at < text.length() && at < from + max && DriverText.isSpace(text.charAt(at))) at++;
        return at;
    }

    private String hide(boolean mysql) {
        StringBuilder out = new StringBuilder(text.length());
        int done = 0;
        for (int[] field : fields) {
            // each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
            String value = text.substring(field[0], field[1]);
            out.append(text, done, field[0]);
            if (field[2] == 1) out.append(StatementValues.hideIn(value, mysql));
            else out.append(isBlank(value) ? value : Redact.REDACTED);
            done = field[1];
        }
        return out.append(text, done, text.length()).toString();
    }

    private static boolean isBlank(String value) {
        for (int i = 0; i < value.length(); i++) if (!DriverText.isSpace(value.charAt(i))) return false;
        return true;
    }
}
