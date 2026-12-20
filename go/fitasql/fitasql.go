// Package fitasql measures database/sql queries: with the traces on (fita.sh/go/tracing), each Exec and
// each Query made inside a span (the request, a job with a trace) becomes a child span, with the text of
// the query and the error, if any. The parameter values never leave the app: the span carries the SQL with
// the placeholders ($1, ?), and the SDK's redaction still hides CPF, card and whatever else is written in
// the text itself. Only the standard library.
//
//	db, err := fitasql.Open("pgx", os.Getenv("DATABASE_URL"))
//
// For a driver.Connector (pgx with stdlib.GetConnector, for example):
//
//	db := fitasql.OpenDB(stdlib.GetConnector(*config), "postgresql")
//
// Without the traces, or outside a span, the query goes straight to the driver, with nothing in between but
// one check. The measured time goes until the driver answers (for a Query, until the first response, and not
// until the end of the rows).
package fitasql

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"strings"

	_ "fita.sh/go" // the main package connects the bridge with the traces
)

// systems is the database's name in OpenTelemetry (db.system.name) for the most common drivers.
var systems = map[string]string{
	"postgres": "postgresql", "pgx": "postgresql", "pgx/v5": "postgresql", "cloudsqlpostgres": "postgresql",
	"mysql": "mysql", "sqlite": "sqlite", "sqlite3": "sqlite", "sqlserver": "microsoft.sql_server",
	"mssql": "microsoft.sql_server", "oracle": "oracle.db", "godror": "oracle.db", "clickhouse": "clickhouse",
}

// systemOf is the database's name: OpenTelemetry's, or the driver's own.
func systemOf(driverName string) string {
	if s, ok := systems[strings.ToLower(driverName)]; ok {
		return s
	}
	return strings.ToLower(driverName)
}

// Open is sql.Open, with the queries measured. driverName is the name the driver registered itself with
// ("pgx", "postgres", "mysql", "sqlite3").
func Open(driverName, dsn string) (*sql.DB, error) {
	raw, err := sql.Open(driverName, dsn)
	if err != nil {
		return nil, err
	}
	d := raw.Driver()
	// sql.Open does not connect: closing here only throws the empty pool away
	_ = raw.Close()
	system := systemOf(driverName)
	if dc, ok := d.(driver.DriverContext); ok {
		connector, err := dc.OpenConnector(dsn)
		if err != nil {
			return nil, err
		}
		return sql.OpenDB(&wrappedConnector{base: connector, d: d, system: system}), nil
	}
	return sql.OpenDB(&dsnConnector{dsn: dsn, d: d, system: system}), nil
}

// OpenDB is sql.OpenDB, with the queries measured. system is the database, as OpenTelemetry calls it
// ("postgresql", "mysql", "sqlite").
func OpenDB(c driver.Connector, system string) *sql.DB {
	return sql.OpenDB(&wrappedConnector{base: c, d: c.Driver(), system: system})
}

// Wrap wraps a driver.Driver, for whoever registers the driver under another name (sql.Register).
func Wrap(d driver.Driver, system string) driver.Driver {
	return &wrappedDriver{base: d, system: system}
}

// wrappedDriver opens wrapped connections.
type wrappedDriver struct {
	base   driver.Driver
	system string
}

func (w *wrappedDriver) Open(name string) (driver.Conn, error) {
	base, err := w.base.Open(name)
	if err != nil {
		return nil, err
	}
	return &conn{base: base, system: w.system}, nil
}

// dsnConnector is the connector of a driver that only opens by dsn.
type dsnConnector struct {
	dsn    string
	d      driver.Driver
	system string
}

func (c *dsnConnector) Connect(context.Context) (driver.Conn, error) {
	base, err := c.d.Open(c.dsn)
	if err != nil {
		return nil, err
	}
	return &conn{base: base, system: c.system}, nil
}

func (c *dsnConnector) Driver() driver.Driver { return &wrappedDriver{base: c.d, system: c.system} }

// wrappedConnector is the driver's connector, with the connections wrapped.
type wrappedConnector struct {
	base   driver.Connector
	d      driver.Driver
	system string
}

func (c *wrappedConnector) Connect(ctx context.Context) (driver.Conn, error) {
	base, err := c.base.Connect(ctx)
	if err != nil {
		return nil, err
	}
	return &conn{base: base, system: c.system}, nil
}

func (c *wrappedConnector) Driver() driver.Driver { return &wrappedDriver{base: c.d, system: c.system} }

// Close closes the connector underneath, if it can be closed (sql.DB calls this in Close).
func (c *wrappedConnector) Close() error {
	if closer, ok := c.base.(interface{ Close() error }); ok {
		return closer.Close()
	}
	return nil
}
