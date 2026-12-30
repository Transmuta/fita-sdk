package fita

// What the rest of an item says of a text: that it is an ORM's query, that a field has the query's parameters, and that
// the database is MySQL (contract/driver_text.json, items).

import (
	"reflect"
	"regexp"
	"slices"
	"strings"

	"fita.sh/go/internal/secrets"
)

// known is what else is known of a text, besides what is written in it.
type known struct {
	mysql bool // the error is MySQL's or MariaDB's
	query bool // the logger is the one of an ORM's queries, or the field is the one with a query
	gorm  bool // the field is the query of GORM's slog logger
}

// dialect says whether the database of a text is MySQL or MariaDB, where what is between double quotes is a text, and
// never a name. The text is only read when there is one.
type dialect struct {
	text  string
	read  bool
	mysql bool
}

var saysMySQL = regexp.MustCompile(`(?i)error in your SQL syntax|my_?sql|mariadb|\berror \d{4} \(\w{5}\)|` +
	`\bSQLSTATE\[\w{5}\]: [^\n:]{1,100}: [1-9]\d{3} |\bSQLSTATE\[42S\d\d\]|\bER_[A-Z]{2,30}_|\bUnknown column '|\bDuplicate entry '`)

var saysOracle = regexp.MustCompile(`\bORA-\d`)

func (d *dialect) isMySQL() bool {
	if d == nil {
		return false
	}
	if !d.read {
		d.read, d.mysql = true, saysMySQL.MatchString(d.text) && !strings.Contains(d.text, "[Microsoft]") && !saysOracle.MatchString(d.text)
	}
	return d.mysql
}

// queryLoggers are the loggers that only write queries, or where the queries go, by how their name starts.
var queryLoggers = []string{
	"django.db.backends", "sqlalchemy.engine", "org.hibernate.sql", "org.hibernate.sql_slow", "org.hibernate.type",
	"org.hibernate.orm.jdbc", "microsoft.entityframeworkcore.database.command", "activerecord", "ecto", "gorm", "prisma",
	"typeorm", "sequelize", "knex", "drizzle", "doctrine",
}

// isQueryLogger says whether the name is of the logger of an ORM's queries.
func isQueryLogger(name string) bool {
	return slices.ContainsFunc(queryLoggers, func(logger string) bool {
		end, ok := wordAt(name, 0, logger)
		return ok && (end == len(name) || name[end] == '.' || name[end] == ':')
	})
}

// isBind says whether the field is the one with a query's parameters. instance is the row, in what Sequelize logs.
func isBind(name string) bool {
	switch strings.ToLower(name) {
	case "params", "parameters", "binds", "bind", "bindings", "args", "values", "replacements", "instance":
		return true
	}
	return false
}

// isQueryField says whether the field is the one with the query.
func isQueryField(name string) bool {
	switch strings.ToLower(name) {
	case "sql", "query", "statement", "raw":
		return true
	}
	return false
}

// isStatement says whether the text is a statement, after its comments, or, with orMisspelt, starts with the word of one
// with a letter wrong.
func isStatement(s string, orMisspelt bool) bool {
	l := logged{values: values{text: s}, seek: seeker{text: s}}
	start := l.pastComments(0)
	return newStatements(s).startsAt(start, len(s)) || (orMisspelt && isMisspelt(s, start))
}

// placeholder is the mark of a parameter: ?, $1, %s, %(name)s, :name, @name.
var placeholder = regexp.MustCompile(`(?i)\?|\$\d|%s|%\(\w|[\s\x0b\p{Z}\x{85}\x{FEFF}(=,]:[a-z]|@\w`)

// waitsForParameters says whether the item's message is a query that waits for its parameters: select … where email = ?.
func waitsForParameters(entries []entry) bool {
	message := ""
	for _, e := range entries {
		if e.key == "message" || (e.key == "msg" && message == "") {
			message, _ = e.value().(string)
		}
	}
	return message != "" && isStatement(message, false) && placeholder.MatchString(message)
}

// isListed says whether the field has the parameters of the query in the message: a numbered one, or a list.
func isListed(e entry) bool {
	isNumber := func(name string) bool { return name != "" && len(name) <= 9 && runOf(name, 0, isDigit) == len(name) }
	if isNumber(e.key) {
		return true
	}
	if !strings.EqualFold(e.key, "context") {
		return false
	}
	list := e.val
	for (list.Kind() == reflect.Interface || list.Kind() == reflect.Pointer) && !list.IsNil() {
		list = list.Elem()
	}
	switch list.Kind() {
	case reflect.Slice, reflect.Array:
		return true
	case reflect.Map:
		return !slices.ContainsFunc(list.MapKeys(), func(key reflect.Value) bool { return !isNumber(keyText(key)) })
	}
	return false
}

// hasQuery says whether the object has a query, with its parameters beside it: GORM's slog logger, or a log the
// app wrote. What Sequelize gives its logger has the parameters alone, and is known by its two flags.
func hasQuery(entries []entry) bool {
	flags := 0
	for _, e := range entries {
		switch value := e.value().(type) {
		case bool:
			if e.key == "plain" || e.key == "raw" {
				flags++
			}
		case string:
			if isQueryField(e.key) && isStatement(value, isGORM(entries)) {
				return true
			}
		}
	}
	return flags == 2
}

// isGORM says whether the object is what GORM's slog logger writes: {"duration": "0.387ms", "rows": 2, "sql": …}.
func isGORM(entries []entry) bool {
	found := 0
	for _, e := range entries {
		_, isText := e.value().(string)
		if e.key == "duration" || e.key == "rows" || (e.key == "sql" && isText) {
			found++
		}
	}
	return found == 3
}

// value is what the field has, when it can be read.
func (e entry) value() any {
	if !e.val.IsValid() || !e.val.CanInterface() {
		return nil
	}
	return e.val.Interface()
}

var (
	mysqlClass = regexp.MustCompile(`(?i)my_?sql|mariadb`)
	mysqlFrame = regexp.MustCompile(`[\\/](?:mysql2?|mariadb)[\\/]`)
	mysqlCode  = regexp.MustCompile(`^ER_[A-Z]`)
)

// isMySQLError says whether the object is an error of a MySQL or MariaDB driver: its number with its state, its code, or
// its class.
func isMySQLError(entries []entry) bool {
	number, state := false, false
	for _, e := range entries {
		switch name := strings.TrimPrefix(e.key, "error."); name {
		case "errno":
			number = kindOf(e.val) == secrets.Number
		case "code", "sqlState", "name", "type", "stack":
			text, ok := e.value().(string)
			if !ok {
				continue
			}
			isPlain := name == e.key
			state = state || name == "sqlState"
			if (name == "code" && mysqlCode.MatchString(text)) || (name == "stack" && isPlain && mysqlFrame.MatchString(text)) ||
				((name == "name" || name == "type") && isPlain && mysqlClass.MatchString(text)) {
				return true
			}
		}
	}
	return number && state
}

// isMySQLItem says whether the item is about an error of MySQL or MariaDB. What the app wrote beside it repeats the same
// statement.
func isMySQLItem(data map[string]any) bool {
	for name, value := range data {
		if err, ok := value.(error); ok && isMySQLChain(err) {
			return true
		}
		if inside, ok := value.(map[string]any); ok && (name == "error" || name == "err" || name == "extra") && isMySQLError(entriesOf(inside)) {
			return true
		}
	}
	if isMySQLError(entriesOf(data)) {
		return true
	}
	return slices.ContainsFunc(objectsOf(digMap(data, []string{"exception", "values"})), func(value map[string]any) bool {
		frames := objectsOf(digMap(value, []string{"stacktrace", "frames"}))
		return isMySQLError(entriesOf(value)) || slices.ContainsFunc(frames[max(0, len(frames)-maxItems):], func(frame map[string]any) bool {
			file, _ := frame["filename"].(string)
			module, _ := frame["module"].(string)
			return mysqlClass.MatchString(file) || mysqlClass.MatchString(module)
		})
	})
}

func isMySQLChain(err error) bool {
	return slices.ContainsFunc(causes(err), func(e error) bool { return mysqlClass.MatchString(typeName(e)) })
}

func entriesOf(fields map[string]any) []entry {
	out := make([]entry, 0, len(fields))
	for name, value := range fields {
		out = append(out, entry{name, reflect.ValueOf(value)})
	}
	return out
}

// objectsOf are the objects of a list, which BeforeSend may have rebuilt.
func objectsOf(list any) []map[string]any {
	if found, ok := list.([]map[string]any); ok {
		return found
	}
	items, _ := list.([]any)
	out := make([]map[string]any, 0, len(items))
	for _, item := range items {
		if object, ok := item.(map[string]any); ok {
			out = append(out, object)
		}
	}
	return out
}
