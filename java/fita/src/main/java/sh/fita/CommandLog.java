package sh.fita;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What MongoDB's own drivers log of each command, with their log at debug ({@code contract/command_log.json}): the whole
 * of it in {@code command}, and what came back in {@code reply}, each a document in JSON. The command and the names of
 * the fields stay, as in a span's query, and each value becomes {@code ?}. The driver cuts a long one, and nothing there
 * says where a value ends: a document that is not whole goes whole.
 *
 * <p>The names come from MongoDB's specification, which every driver follows. An app also has a {@code command} of its
 * own: what says that it is this log is {@code commandName} beside a {@code requestId} that is a number.
 */
final class CommandLog {
    private CommandLog() {}

    // how deep a document that is read may be: MongoDB takes 100 levels, and the command adds its own
    private static final int MAX_DEPTH = 200;
    // how many texts there may be one inside the other: a line of JSON in a field of another
    private static final int MAX_LEVELS = 4;

    private static final Pattern WHOLE_NUMBER = Pattern.compile("-?[0-9]+");

    // what is between a name and its value: command: '{, command{, and \\\"command\\\":\\\"{, some levels down
    private static final String BETWEEN = "[ :=>\"'`\\\\\\]]";
    private static final Pattern NAME = Pattern.compile("(?i:commandname)");
    // a number, and not an id that starts with one
    private static final Pattern REQUEST = Pattern.compile("(?i:requestid)(?:" + BETWEEN + "{1,40}-?[0-9]{1,20}(?![A-Za-z0-9_-])|-?[0-9])");
    // the specification's sentence, which is Java's: Command "insert" started on … The request ID is 7 and … Command: {…
    private static final Pattern SENTENCE = Pattern.compile("The request ?ID is -?[0-9]");
    // what comes right before a document: command: '{…, "reply":"{\"…, command{…, and Command reply: {…
    private static final String FIELD = "(?i:command|reply)" + BETWEEN + "{0,40}";
    // .NET, the values alone: … Command started insert shop {…, and with how long it took
    private static final String DOTNET_LEAD = "Command (?:started|succeeded) [^\\s{]{1,300} [^\\s{]{1,300} (?:[0-9.,E+-]{1,30} )?\\\\{0,20}[\"']?";
    private static final Pattern DOTNET = Pattern.compile(DOTNET_LEAD);
    // Ruby: localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…
    private static final Pattern RUBY = Pattern.compile("(?<![A-Za-z0-9_])req:[0-9]{1,20} [^|\\n]{0,300}\\|[^|\\n]{0,300} \\| STARTED \\| ");
    private static final String RUBY_LEAD = " \\| STARTED \\| ";
    // Elixir's driver has a log of its own: CMD insert "people" [documents: […]] db=0.4ms
    private static final Pattern ELIXIR = Pattern.compile("(?:^|[" + StatementStart.SPACES + "\"']|\\[[0-9]{1,3}m)CMD [A-Za-z]{1,40} "
            + "(?:\\\\{0,20}\"[^\"\\n]{0,300}\"|-|[0-9]{1,20}) (?=\\[)");
    private static final Pattern ELIXIR_END = Pattern.compile(" db=[0-9][0-9.e+-]*ms");

    /** What the fields of the log have: the command's name, or {@code null} when it is another log. */
    static String commandOf(Map<String, Object> fields) {
        Object command = null;
        Object request = null;
        boolean named = false;
        boolean numbered = false;
        for (Map.Entry<String, Object> field : fields.entrySet()) {
            if (!named && field.getKey().equalsIgnoreCase("commandname")) {
                command = field.getValue();
                named = true;
            } else if (!numbered && field.getKey().equalsIgnoreCase("requestid")) {
                request = field.getValue();
                numbered = true;
            }
        }
        return command instanceof CharSequence && isWhole(request) ? command.toString() : null;
    }

    private static boolean isWhole(Object request) {
        if (request instanceof Double || request instanceof Float) return ((Number) request).doubleValue() % 1 == 0;
        return (request instanceof Number || request instanceof CharSequence) && WHOLE_NUMBER.matcher(request.toString()).matches();
    }

    /** Is the field the one with a document? .NET writes it with a capital. */
    static boolean isDocument(String name) {
        return name.equalsIgnoreCase("command") || name.equalsIgnoreCase("reply");
    }

    /** What goes out of that field. The event the app listens to has the document as an object, which goes whole. */
    static String hideField(Object value, String command) {
        String out = value instanceof CharSequence && ((CharSequence) value).length() <= CommandDocument.MAX_OUT
                ? hideDocument(value.toString(), command) : null;
        return out == null ? Redact.REDACTED : out;
    }

    /** The document without its values; {@code null} when it is not whole. */
    private static String hideDocument(String text, String command) {
        try {
            Json.parse(text, MAX_DEPTH);
        } catch (Json.ParseException e) {
            return null;
        }
        return CommandDocument.hide(text, command);
    }

    /** The documents of the command in the text, without their values. */
    static List<Edits.Edit> edits(String text) {
        if (text.indexOf('{') < 0) return Collections.emptyList();
        List<String> leads = new ArrayList<>();
        if ((NAME.matcher(text).find() && REQUEST.matcher(text).find()) || (text.contains("The request") && SENTENCE.matcher(text).find())) leads.add(FIELD);
        if (text.contains("Command s") && DOTNET.matcher(text).find()) leads.add("(?i:" + DOTNET_LEAD + ")");
        if (text.contains("| STARTED |") && RUBY.matcher(text).find()) leads.add("(?i:" + RUBY_LEAD + ")");
        return leads.isEmpty() ? Collections.emptyList() : documents(text, Pattern.compile("(?:" + String.join("|", leads) + ")(?=\\{)").matcher(text));
    }

    private static List<Edits.Edit> documents(String text, Matcher lead) {
        List<Edits.Edit> edits = new ArrayList<>();
        for (boolean found = lead.find(); found; ) {
            int at = lead.end();
            // the quote the document is in, with the backslashes before it
            int mark = at;
            if ("\"'`".indexOf(text.charAt(at - 1)) >= 0) {
                mark--;
                while (mark > lead.start() && text.charAt(mark - 1) == '\\') mark--;
            }
            int end;
            if (mark == at) end = endOfDocument(text, at);
            else {
                int close = ObjectText.closingQuote(text, mark, at - 1);
                end = close < 0 ? -1 : close - (at - mark);
            }
            String hidden = end > at ? hideEscaped(text.substring(at, end), mark == at ? 0 : text.charAt(at - 1)) : null;
            if (hidden == null) {
                // where the values end, nobody knows
                edits.add(new Edits.Edit(mark, text.length(), Redact.REDACTED, false));
                break;
            }
            edits.add(new Edits.Edit(at, end, hidden, true));
            found = lead.find(end);
        }
        return edits;
    }

    /** Where the document that opens at {@code at}, with no quotes around it, ends, or the end of the text. */
    private static int endOfDocument(String text, int at) {
        if (isEscaped(text, at)) return ObjectText.closingBracket(text, at);
        int depth = 0;
        boolean quoted = false;
        for (int i = at; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == '"') quoted = !quoted;
            else if (quoted) i += c == '\\' ? 1 : 0;
            else if (c == '{') depth++;
            else if (c == '}' && --depth == 0) return i + 1;
        }
        return text.length();
    }

    /** Whatever is around the document, its own quotes have backslashes. */
    private static boolean isEscaped(String text, int at) {
        int i = at + 1;
        while (i < text.length() && DriverText.isSpace(text.charAt(i))) i++;
        return i < text.length() && text.charAt(i) == '\\';
    }

    /** The document as it is in a text inside another, with the backslashes of each: it goes out the same way. */
    private static String hideEscaped(String written, char quote) {
        char mark = isEscaped(written, 0) ? '"' : quote;
        String text = written;
        for (int level = 0; level <= MAX_LEVELS; level++) {
            String hidden = hideDocument(text, "");
            if (hidden != null) {
                for (; level > 0; level--) hidden = escape(hidden, mark);
                return hidden;
            }
            if (text.indexOf('\\') < 0) return null;
            text = unescape(text);
        }
        return null;
    }

    private static String escape(String text, char mark) {
        StringBuilder out = new StringBuilder(text.length() + 16);
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == '\\' || c == mark) out.append('\\');
            out.append(c);
        }
        return out.toString();
    }

    private static String unescape(String text) {
        StringBuilder out = new StringBuilder(text.length());
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c != '\\' || i + 1 == text.length()) {
                out.append(c);
                continue;
            }
            char e = text.charAt(++i);
            int digits = e == 'u' ? 4 : e == 'x' ? 2 : 0;
            int code = digits == 0 ? -1 : hex(text, i + 1, digits);
            if (code >= 0) {
                out.append((char) code);
                i += digits;
            } else {
                int letter = "nrtbf".indexOf(e);
                out.append(letter < 0 ? e : "\n\r\t\b\f".charAt(letter));
            }
        }
        return out.toString();
    }

    /** The number written in that many hexadecimal digits, or -1. */
    private static int hex(String text, int at, int digits) {
        if (at + digits > text.length()) return -1;
        int code = 0;
        for (int i = at; i < at + digits; i++) {
            int digit = text.charAt(i) < 0x80 ? Character.digit(text.charAt(i), 16) : -1;
            if (digit < 0) return -1;
            code = code * 16 + digit;
        }
        return code;
    }

    /** The arguments of the command that Elixir's driver logs. */
    static List<Edits.Edit> elixirEdits(String text) {
        Matcher lead = ELIXIR.matcher(text);
        if (!text.contains("CMD ") || !lead.find()) return Collections.emptyList();
        int start = lead.end();
        int end = text.length();
        Matcher ends = ELIXIR_END.matcher(text);
        for (boolean found = ends.find(start); found; found = ends.find()) end = ends.start();
        return Collections.singletonList(new Edits.Edit(start, end, Redact.REDACTED, false));
    }
}
