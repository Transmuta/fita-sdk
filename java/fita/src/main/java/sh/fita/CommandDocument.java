package sh.fita;

import java.util.Locale;
import java.util.Set;

/**
 * A document of MongoDB without the values in it: the names of the fields stay, with the command and its collection. The
 * tracing package reads the one of a span's query the same way ({@code QueryText}).
 */
final class CommandDocument {
    /** What goes out is at most this size. */
    static final int MAX_OUT = 32 * 1024;
    // how long a name between quotes is
    private static final int NAME = 300;
    private static final String HIDDEN = "\"?\"";

    /** The commands of MongoDB whose first field has the name of the collection: {@code {"find":"users"}}. */
    static final Set<String> ON_COLLECTION = Set.of(
            ("aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find "
            + "findandmodify insert listindexes mapreduce reindex update validate").split(" "));
    /** The others, and the names its drivers give to an operation. */
    static final Set<String> OTHERS = Set.of(
            ("aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments "
            + "createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase "
            + "dropindex endsessions estimateddocumentcount explain findone findoneanddelete findoneandreplace "
            + "findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster killcursors killop "
            + "listcollections listdatabases ping remove renamecollection replaceone runcommand rungetmore saslcontinue "
            + "saslstart save serverstatus startsession updatemany updateone usersinfo watch").split(" "));

    private final String text;
    // what the log says the command is, or an empty text
    private final String said;
    // whether its first text is still to come
    private boolean first = true;
    // where the piece just read ends, and whether it goes
    private int end;
    private boolean hides;

    private CommandDocument(String text, String said) {
        this.text = text;
        this.said = said;
    }

    /** The document without its values, or {@code null} when what is left is longer than what goes out. */
    static String hide(String text, String said) {
        return new CommandDocument(text, said).rewrite();
    }

    private String rewrite() {
        StringBuilder out = new StringBuilder();
        int done = 0;
        int at = 0;
        while (at < text.length() && out.length() + at - done <= MAX_OUT) {
            hides = false;
            read(at);
            end = Math.min(end, text.length());
            if (hides) {
                out.append(text, done, at).append(HIDDEN);
                done = end;
            }
            at = end;
        }
        out.append(text, done, at);
        return at < text.length() || out.length() > MAX_OUT ? null : out.toString();
    }

    private void read(int at) {
        char c = text.charAt(at);
        if (c == '"' || c == '\'') {
            quoted(at, c);
            return;
        }
        boolean sign = c == '-' || c == '.';
        if (isDigit(sign ? charAt(at + 1) : c)) {
            hides = true;
            end = numberEnd(c == '-' ? at + 1 : at);
            return;
        }
        if (c != '{' && c != '[' && !DriverText.isSpace(c)) first = false;
        end = at;
        while (isInWord(charAt(end))) end++;
        end = Math.max(end, at + 1);
    }

    private void quoted(int at, char quote) {
        int close = at + 1;
        while (close < text.length() && text.charAt(close) != quote) close += text.charAt(close) == '\\' ? 2 : 1;
        end = close + 1;
        boolean field = close < text.length() && charAt(spaces(close + 1)) == ':' && isName(at + 1, close);
        boolean command = first && field;
        first = false;
        hides = !field;
        if (!command) return;
        String name = text.substring(at + 1, close);
        if (!said.isEmpty() && !said.equals(name)) return;
        String known = name.toLowerCase(Locale.ROOT);
        // a command that is not one is what somebody sent
        if (!said.isEmpty() && !ON_COLLECTION.contains(known) && !OTHERS.contains(known)) {
            hides = true;
            return;
        }
        // its value may be the name of the collection
        int open = spaces(spaces(end) + 1);
        if ("\"'".indexOf(charAt(open)) < 0 || !ON_COLLECTION.contains(known)) return;
        int last = text.indexOf(text.charAt(open), open + 1);
        if (last > open + 1 && isName(open + 1, last)) end = last + 1;
    }

    private int numberEnd(int at) {
        int i = at + 1;
        while (isWord(charAt(i)) || charAt(i) == '.') i++;
        if ("eE".indexOf(text.charAt(i - 1)) < 0 || "+-".indexOf(charAt(i)) < 0 || !isDigit(charAt(i + 1))) return i;
        i++;
        while (isDigit(charAt(i))) i++;
        return i;
    }

    private boolean isName(int from, int to) {
        if (to == from || to - from > NAME) return false;
        for (int i = from; i < to; i++) if (!isWord(text.charAt(i)) && ".$ -".indexOf(text.charAt(i)) < 0) return false;
        return true;
    }

    private int spaces(int from) {
        int at = from;
        while (at < text.length() && DriverText.isSpace(text.charAt(at))) at++;
        return at;
    }

    /** The character at {@code at}, or a line break after the text, which is none of those looked for. */
    private char charAt(int at) {
        return at < text.length() ? text.charAt(at) : '\n';
    }

    private static boolean isInWord(char c) {
        return isWord(c) || c == '$' || c == '@' || c == '#' || (c >= 0x80 && !DriverText.isSpace(c));
    }

    private static boolean isWord(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || isDigit(c) || c == '_';
    }

    private static boolean isDigit(char c) {
        return c >= '0' && c <= '9';
    }
}
