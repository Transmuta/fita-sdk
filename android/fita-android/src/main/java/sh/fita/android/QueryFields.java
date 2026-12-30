package sh.fita.android;

import java.util.Arrays;
import java.util.HashSet;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * The fields of a query in what an app logs: the query, whose values are hidden, and its parameters beside it, which
 * leave whole ({@code contract/driver_text.json}, {@code items_about}).
 */
final class QueryFields {
    private QueryFields() {}

    /** The loggers that only write queries, or where the queries go, by how their name starts. */
    static final String[] LOGGERS = {
        "django.db.backends", "sqlalchemy.engine", "org.hibernate.SQL", "org.hibernate.SQL_SLOW", "org.hibernate.type",
        "org.hibernate.orm.jdbc", "Microsoft.EntityFrameworkCore.Database.Command", "ActiveRecord", "ecto", "gorm",
        "prisma", "typeorm", "sequelize", "knex", "drizzle", "doctrine",
    };
    // the instance is the row, in what Sequelize gives its logger
    private static final Set<String> BINDS = new HashSet<>(Arrays.asList(
            "params", "parameters", "binds", "bind", "bindings", "args", "values", "replacements", "instance"));
    static final Set<String> QUERIES = new HashSet<>(Arrays.asList("sql", "query", "statement", "raw"));
    /** How long the longest of their names is. */
    static final int LONGEST = 12;

    /** Is this the name of the logger of an ORM's queries? */
    static boolean isLogger(Object name) {
        if (!(name instanceof String)) return false;
        String text = (String) name;
        for (String logger : LOGGERS) {
            int end = logger.length();
            if (text.regionMatches(true, 0, logger, 0, end)
                    && (text.length() == end || text.charAt(end) == '.' || text.charAt(end) == ':')) return true;
        }
        return false;
    }

    /** Is the field the one with a query's parameters? */
    static boolean isBind(String name) {
        return BINDS.contains(name.toLowerCase(Locale.ROOT));
    }

    /** Is the field the one with the query? */
    static boolean isQuery(String name) {
        return QUERIES.contains(name.toLowerCase(Locale.ROOT));
    }

    /**
     * Do the fields have a query, with its parameters beside it? What knex, Prisma and Laravel give. Sequelize's have
     * them alone, and are known by two flags.
     */
    static boolean hasQuery(Map<String, ?> fields) {
        if (fields.get("plain") instanceof Boolean && fields.get("raw") instanceof Boolean) return true;
        for (Map.Entry<String, ?> field : fields.entrySet()) {
            if (isQuery(field.getKey()) && field.getValue() instanceof CharSequence && QueryStarts.isStatement(Text.of(field.getValue()), isGorm(fields))) return true;
        }
        return false;
    }

    /** What GORM gives a structured logger: {@code {duration: "0.387ms", rows: 2, sql: "…"}}. */
    static boolean isGorm(Map<String, ?> fields) {
        return fields.get("sql") instanceof CharSequence && fields.containsKey("rows") && fields.containsKey("duration");
    }

    /** Is the item's message a query that waits for its parameters? Laravel's {@code select … where "email" = ?}. */
    static boolean waitsForParameters(Map<String, ?> item) {
        Object message = item.get("message") != null ? item.get("message") : item.get("msg");
        if (!(message instanceof CharSequence)) return false;
        String text = Text.of(message);
        return StatementValues.nextPlaceholder(text, 0) < text.length() && QueryStarts.isStatement(text, false);
    }

    /** Is the field one with the parameters of the query in the message: numbered, or a list? */
    static boolean isListed(String name, Object value) {
        if (isNumber(name)) return true;
        if (!name.equalsIgnoreCase("context") || value == null) return false;
        if (!(value instanceof Map)) return value instanceof Iterable || value.getClass().isArray();
        for (Object key : ((Map<?, ?>) value).keySet()) if (!isNumber(String.valueOf(key))) return false;
        return true;
    }

    private static boolean isNumber(String name) {
        for (int i = 0; i < name.length(); i++) if (!DriverText.isDigit(name.charAt(i))) return false;
        return !name.isEmpty() && name.length() <= 9;
    }
}
