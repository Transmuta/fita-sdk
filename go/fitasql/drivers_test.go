package fitasql_test

// Each driver implements a different part of database/sql's interfaces. Here, what the wrapper does with the new
// driver (the one that has everything) and with the old one (the one that only has the deprecated interfaces): the app
// must not notice.

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"strings"
	"testing"

	"fita.sh/go/fitasql"
	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/testingest"
)

// modernConn is the connection of a new driver, with every optional interface.
type modernConn struct {
	fastConn
	log *[]string
}

func (c *modernConn) say(what string) { *c.log = append(*c.log, what) }

func (c *modernConn) Ping(context.Context) error         { c.say("ping"); return nil }
func (c *modernConn) ResetSession(context.Context) error { c.say("reset"); return nil }
func (c *modernConn) IsValid() bool                      { c.say("valid"); return true }
func (c *modernConn) BeginTx(_ context.Context, o driver.TxOptions) (driver.Tx, error) {
	c.say(fmt.Sprint("begin ", o.ReadOnly))
	return fakeTx{}, nil
}
func (c *modernConn) PrepareContext(_ context.Context, query string) (driver.Stmt, error) {
	if strings.Contains(query, "malformed") {
		return nil, errors.New("syntax error")
	}
	return &modernStmt{fakeStmt{c: c.slowConn, query: query}, c}, nil
}

type modernStmt struct {
	fakeStmt
	conn *modernConn
}

func (s *modernStmt) ExecContext(_ context.Context, args []driver.NamedValue) (driver.Result, error) {
	s.conn.say("exec " + s.query)
	return driver.RowsAffected(len(args)), nil
}
func (s *modernStmt) QueryContext(context.Context, []driver.NamedValue) (driver.Rows, error) {
	s.conn.say("query " + s.query)
	return &fakeRows{}, nil
}
func (s *modernStmt) CheckNamedValue(nv *driver.NamedValue) error {
	nv.Value = fmt.Sprint(nv.Value)
	return nil
}

// modernDriver opens through the connector, which sql.DB closes at the end.
type modernDriver struct{ log *[]string }

func (d *modernDriver) Open(string) (driver.Conn, error) {
	return &modernConn{fastConn{&slowConn{d: fake}}, d.log}, nil
}
func (d *modernDriver) OpenConnector(dsn string) (driver.Connector, error) {
	if dsn == "malformed" {
		return nil, errors.New("invalid dsn")
	}
	return &modernConnector{d}, nil
}

type modernConnector struct{ d *modernDriver }

func (c *modernConnector) Connect(context.Context) (driver.Conn, error) { return c.d.Open("") }
func (c *modernConnector) Driver() driver.Driver                        { return c.d }
func (c *modernConnector) Close() error                                 { *c.d.log = append(*c.d.log, "close"); return nil }

var modernLog []string

func init() {
	sql.Register("pgx", &modernDriver{&modernLog})
	sql.Register("fitasql-old", &oldDriver{log: &modernLog})
	sql.Register("fitasql-wrapped", fitasql.Wrap(&oldDriver{log: &modernLog}, "sqlite"))
}

func TestTheModernDriverKeepsEverythingItHas(t *testing.T) {
	modernLog = nil
	db, err := fitasql.Open("pgx", "ok")
	if err != nil {
		t.Fatal(err)
	}
	f, ctx, end := spans(t)
	if err := db.PingContext(ctx); err != nil {
		t.Fatal(err)
	}
	tx, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	_ = tx.Commit()
	stmt, err := db.PrepareContext(ctx, "SELECT 1")
	if err != nil {
		t.Fatal(err)
	}
	if r, err := stmt.ExecContext(ctx, 1, 2); err != nil {
		t.Fatal(err)
	} else if n, _ := r.RowsAffected(); n != 2 {
		t.Fatalf("the parameters: %d", n)
	}
	var n int
	if err := stmt.QueryRowContext(ctx).Scan(&n); err != nil || n != 7 {
		t.Fatalf("the query: %d %v", n, err)
	}
	if _, err := db.PrepareContext(ctx, "malformed"); err == nil || err.Error() != "syntax error" {
		t.Fatalf("the driver's error comes back the same: %v", err)
	}
	_ = stmt.Close()
	end()
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	got := strings.Join(modernLog, ",")
	for _, want := range []string{"ping", "begin true", "exec SELECT 1", "query SELECT 1", "reset", "valid", "close"} {
		if !strings.Contains(got, want) {
			t.Errorf("the driver did not receive %q: %s", want, got)
		}
	}
	// the root, the Exec and the Query; and the database's name is OpenTelemetry's, not the driver's
	if s := f.Snapshot(); len(s) != 3 || s[1].Get().Attributes["db.system.name"] != "postgresql" {
		t.Fatalf("the spans: %d", len(s))
	}
	if _, err := fitasql.Open("pgx", "malformed"); err == nil || err.Error() != "invalid dsn" {
		t.Fatalf("the error from Open comes back the same: %v", err)
	}
	if _, err := fitasql.Open("does-not-exist", ""); err == nil {
		t.Fatal("the driver nobody registered")
	}
}

// oldConn is the connection of a driver from before Go 1.8: without context and without named parameters.
type oldConn struct {
	log     *[]string
	convert bool
}

func (c *oldConn) Prepare(query string) (driver.Stmt, error) {
	s := &oldStmt{c, query}
	if c.convert {
		return &convertingStmt{s}, nil
	}
	return s, nil
}
func (c *oldConn) Close() error              { return nil }
func (c *oldConn) Begin() (driver.Tx, error) { *c.log = append(*c.log, "begin"); return fakeTx{}, nil }
func (c *oldConn) Exec(query string, args []driver.Value) (driver.Result, error) {
	*c.log = append(*c.log, fmt.Sprint("exec ", query, " ", args))
	return driver.RowsAffected(1), nil
}
func (c *oldConn) Query(query string, args []driver.Value) (driver.Rows, error) {
	*c.log = append(*c.log, fmt.Sprint("query ", query, " ", args))
	return &fakeRows{}, nil
}

type oldStmt struct {
	c     *oldConn
	query string
}

func (s *oldStmt) Close() error  { return nil }
func (s *oldStmt) NumInput() int { return -1 }
func (s *oldStmt) Exec(args []driver.Value) (driver.Result, error) {
	return s.c.Exec("stmt "+s.query, args)
}
func (s *oldStmt) Query(args []driver.Value) (driver.Rows, error) {
	return s.c.Query("stmt "+s.query, args)
}

// convertingStmt has ColumnConverter, which the old driver converts each parameter with.
type convertingStmt struct{ *oldStmt }

func (convertingStmt) ColumnConverter(int) driver.ValueConverter { return shout{} }

type shout struct{}

func (shout) ConvertValue(v any) (driver.Value, error) { return strings.ToUpper(fmt.Sprint(v)), nil }

type oldDriver struct {
	log     *[]string
	convert bool
}

func (d *oldDriver) Open(name string) (driver.Conn, error) {
	if name == "down" {
		return nil, errors.New("database down")
	}
	return &oldConn{d.log, d.convert}, nil
}

// oldConnector connects the old driver through OpenDB, without Close.
type oldConnector struct {
	d   driver.Driver
	dsn string
}

func (c oldConnector) Connect(context.Context) (driver.Conn, error) { return c.d.Open(c.dsn) }
func (c oldConnector) Driver() driver.Driver                        { return c.d }

func TestTheOldDriverWorksAsWithoutFita(t *testing.T) {
	var calls []string
	wrapped := fitasql.OpenDB(oldConnector{&oldDriver{log: &calls}, ""}, "sqlite")
	defer wrapped.Close()
	plain := sql.OpenDB(oldConnector{&oldDriver{log: &calls}, ""})
	defer plain.Close()
	f, ctx, end := spans(t)
	defer end()
	gone, cancel := context.WithCancel(ctx)
	cancel()
	// each step gives the same result, and reaches the driver the same way, with and without Fita
	run := func(db *sql.DB) string {
		calls = nil
		var out []string
		note := func(err error) { out = append(out, fmt.Sprint(err)) }
		_, err := db.ExecContext(ctx, "UPDATE x SET a = ?", 1)
		note(err)
		var n int
		note(db.QueryRowContext(ctx, "SELECT ?", "a").Scan(&n))
		_, err = db.ExecContext(ctx, "UPDATE x SET a = :a", sql.Named("a", 1))
		note(err)
		_, err = db.QueryContext(ctx, "SELECT :a", sql.Named("a", 1))
		note(err)
		_, err = db.ExecContext(gone, "UPDATE x")
		note(err)
		stmt, err := db.PrepareContext(ctx, "DELETE FROM x")
		note(err)
		_, err = stmt.ExecContext(ctx, 2)
		note(err)
		note(stmt.QueryRowContext(ctx, 3).Scan(&n))
		_, err = stmt.ExecContext(ctx, sql.Named("a", 1))
		note(err)
		_, err = stmt.ExecContext(gone)
		note(err)
		note(stmt.Close())
		tx, err := db.BeginTx(ctx, nil)
		note(err)
		note(tx.Commit())
		_, err = db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelSerializable})
		note(err)
		_, err = db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
		note(err)
		note(db.PingContext(ctx))
		return strings.Join(append(out, calls...), "\n")
	}
	want := run(plain)
	before := len(f.Snapshot())
	if got := run(wrapped); got != want {
		t.Fatalf("with Fita:\n%s\n\nwithout Fita:\n%s", got, want)
	}
	if before != 1 || len(f.Snapshot()) <= before {
		t.Fatal("only the wrapper is measured")
	}
}

func TestTheColumnConverterOfTheOldDriverIsStillUsed(t *testing.T) {
	var calls []string
	db := fitasql.OpenDB(oldConnector{&oldDriver{log: &calls, convert: true}, ""}, "sqlite")
	defer db.Close()
	stmt, err := db.Prepare("INSERT")
	if err != nil {
		t.Fatal(err)
	}
	defer stmt.Close()
	if _, err := stmt.Exec("ana"); err != nil || strings.Join(calls, ",") != "exec stmt INSERT [ANA]" {
		t.Fatalf("the driver received %v (%v)", calls, err)
	}
}

func TestWrapAndTheErrorOfTheConnection(t *testing.T) {
	db, err := sql.Open("fitasql-wrapped", "")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	f, ctx, end := spans(t)
	if _, err := db.ExecContext(ctx, "(select 1)"); err != nil {
		t.Fatal(err)
	}
	// a text without a first word gets the database's name; a huge text is cut at a whole character (ã has two bytes)
	if _, err := db.ExecContext(ctx, "? '"+strings.Repeat("a", 2100)+"', "+strings.Repeat("ã", 2000)); err != nil {
		t.Fatal(err)
	}
	end()
	got := f.Snapshot()
	if s := got[1].Get(); s.Name != "SELECT" {
		t.Fatalf("the name: %q", s.Name)
	}
	s := got[2].Get()
	if text := s.Attributes["db.query.text"].(string); s.Name != "sqlite" || len(text) > 2000+len("…") || !strings.HasPrefix(text, "? ?, ã") || !strings.HasSuffix(text, "ã…") {
		t.Fatalf("the span: %q, %d bytes", s.Name, len(text))
	}
	for name, open := range map[string]func() (*sql.DB, error){
		"Open":   func() (*sql.DB, error) { return fitasql.Open("fitasql-old", "down") },
		"OpenDB": func() (*sql.DB, error) { return fitasql.OpenDB(oldConnector{&oldDriver{}, "down"}, "sqlite"), nil },
		"Wrap":   func() (*sql.DB, error) { return sql.Open("fitasql-wrapped", "down") },
	} {
		db, err := open()
		if err != nil {
			t.Fatal(err)
		}
		if err := db.Ping(); err == nil || err.Error() != "database down" {
			t.Errorf("%s: the connection error comes back the same: %v", name, err)
		}
		// the Driver is the wrapped one too: whoever opens a connection through it is still measured
		if _, isOld := db.Driver().(*oldDriver); isOld {
			t.Errorf("%s: the Driver escaped the wrapper", name)
		}
		_ = db.Close()
	}
}

// brokenSpans is a tracing package that breaks when starting a span.
type brokenSpans struct{ testingest.FakeSpans }

func (*brokenSpans) Start(context.Context, string, bridge.SpanKind, map[string]any) (context.Context, bridge.Span) {
	panic("the tracing package broke")
}

func TestADefectInTheTracingPackageDoesNotReachTheQuery(t *testing.T) {
	db := open(t, "fast")
	_, ctx, end := spans(t)
	defer end()
	previous := bridge.SetTracing(&brokenSpans{})
	t.Cleanup(func() { bridge.SetTracing(previous) })
	if _, err := db.ExecContext(ctx, "UPDATE x SET y = 1"); err != nil {
		t.Fatalf("the query should have gone on: %v", err)
	}
}
