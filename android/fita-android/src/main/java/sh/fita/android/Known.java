package sh.fita.android;

import java.util.Map;

/** What an item says of its texts, besides what is written in them. */
final class Known {
    static final Known NOTHING = new Known(false, false, false);

    /** The database is MySQL or MariaDB ({@link Mysql}). */
    final boolean mysql;
    /** The text is a query, or what an ORM logs of one ({@link QueryFields}). */
    final boolean query;
    /** GORM logged it: the values it writes are between double quotes, where its names are not. */
    final boolean gorm;

    private Known(boolean mysql, boolean query, boolean gorm) {
        this.mysql = mysql;
        this.query = query;
        this.gorm = gorm;
    }

    /** Of an item: {@code log}, {@code error}… */
    static Known of(Object type, Map<String, ?> data) {
        try {
            Known known = "log".equals(type) && QueryFields.isLogger(data.get("logger")) ? NOTHING.withQuery(false) : NOTHING;
            return Mysql.isItem(data) ? known.withMysql() : known;
        } catch (RuntimeException e) {
            return NOTHING; // a map of the app that throws
        }
    }

    Known withMysql() {
        return mysql ? this : new Known(true, query, gorm);
    }

    Known withoutQuery() {
        return new Known(mysql, false, gorm);
    }

    Known withQuery(boolean gorm) {
        return query && (this.gorm || !gorm) ? this : new Known(mysql, true, this.gorm || gorm);
    }
}
