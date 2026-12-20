package fitasql_test

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	fita "fita.sh/go"
	"fita.sh/go/fitasql"
	"fita.sh/go/internal/testingest"
)

// The fake driver: it keeps what arrived, and each optional feature of database/sql is turned on or off by
// the name of the connection ("fast" has ExecerContext and QueryerContext; "slow", only Prepare).

type call struct {
	query string
	args  []any
}

type fakeDriver struct {
	mu    sync.Mutex
	calls []call
}

func (d *fakeDriver) record(query string, args []any) {
	d.mu.Lock()
	d.calls = append(d.calls, call{query, args})
	d.mu.Unlock()
}

func (d *fakeDriver) Open(name string) (driver.Conn, error) {
	base := &slowConn{d: d}
	if name == "fast" {
		return &fastConn{slowConn: base}, nil
	}
	return base, nil
}

// cents is one of the app's types that only the driver knows how to convert (like pgx's types).
type cents struct{ v int64 }

type slowConn struct{ d *fakeDriver }

func (c *slowConn) Prepare(query string) (driver.Stmt, error) {
	return &fakeStmt{c: c, query: query}, nil
}
func (c *slowConn) Close() error              { return nil }
func (c *slowConn) Begin() (driver.Tx, error) { return fakeTx{}, nil }

// CheckNamedValue of the connection: it accepts cents, which database/sql alone would reject.
func (c *slowConn) CheckNamedValue(nv *driver.NamedValue) error {
	if v, ok := nv.Value.(cents); ok {
		nv.Value = v.v
		return nil
	}
	return driver.ErrSkip
}

type fastConn struct{ *slowConn }

func (c *fastConn) ExecContext(_ context.Context, query string, args []driver.NamedValue) (driver.Result, error) {
	c.d.record(query, plain(args))
	if strings.Contains(query, "broken") {
		return nil, errors.New("relation \"broken\" does not exist")
	}
	return driver.RowsAffected(1), nil
}

func (c *fastConn) QueryContext(_ context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	c.d.record(query, plain(args))
	return &fakeRows{}, nil
}

func plain(args []driver.NamedValue) []any {
	out := make([]any, len(args))
	for i, a := range args {
		out[i] = a.Value
	}
	return out
}

type fakeStmt struct {
	c     *slowConn
	query string
}

func (s *fakeStmt) Close() error  { return nil }
func (s *fakeStmt) NumInput() int { return -1 }
func (s *fakeStmt) Exec(args []driver.Value) (driver.Result, error) {
	out := make([]any, len(args))
	for i, a := range args {
		out[i] = a
	}
	s.c.d.record(s.query, out)
	return driver.RowsAffected(1), nil
}
func (s *fakeStmt) Query(args []driver.Value) (driver.Rows, error) {
	_, _ = s.Exec(args)
	return &fakeRows{}, nil
}

type fakeTx struct{}

func (fakeTx) Commit() error   { return nil }
func (fakeTx) Rollback() error { return nil }

type fakeRows struct{ done bool }

func (r *fakeRows) Columns() []string { return []string{"n"} }
func (r *fakeRows) Close() error      { return nil }
func (r *fakeRows) Next(dest []driver.Value) error {
	if r.done {
		return io.EOF
	}
	r.done = true
	dest[0] = int64(7)
	return nil
}

var (
	fake    = &fakeDriver{}
	ingest  *testingest.Server
	counter int
)

func TestMain(m *testing.M) {
	testingest.ClearEnv()
	sql.Register("fitasql-fake", fake)
	ingest = testingest.New()
	fita.Init(fita.Options{Key: testingest.Key, Host: ingest.URL})
	code := m.Run()
	fita.Close(2 * time.Second)
	ingest.Close()
	os.Exit(code)
}

func open(t *testing.T, dsn string) *sql.DB {
	t.Helper()
	db, err := fitasql.Open("fitasql-fake", dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

func spans(t *testing.T) (*testingest.FakeSpans, context.Context, func()) {
	t.Helper()
	f := &testingest.FakeSpans{}
	t.Cleanup(f.Install())
	counter++
	ctx, root := f.Root(context.Background(), fmt.Sprint("request ", counter))
	return f, ctx, root.End
}

func TestTheQueryBecomesASpanWithTheTextAndNeverTheParameters(t *testing.T) {
	for _, dsn := range []string{"fast", "slow"} {
		t.Run(dsn, func(t *testing.T) {
			db := open(t, dsn)
			f, ctx, end := spans(t)
			if _, err := db.ExecContext(ctx, "INSERT INTO orders (cpf, total) VALUES ($1, $2)", "529.982.247-25", cents{12990}); err != nil {
				t.Fatal(err)
			}
			var n int
			if err := db.QueryRowContext(ctx, "  select n from orders where id = $1", 7).Scan(&n); err != nil || n != 7 {
				t.Fatalf("the query: %v %d", err, n)
			}
			end()
			got := f.Snapshot()
			if len(got) != 3 {
				t.Fatalf("expected the root and the two queries, got %d", len(got))
			}
			insert, sel := got[1].Get(), got[2].Get()
			if insert.Name != "INSERT" || insert.Attributes["db.operation.name"] != "INSERT" || insert.Attributes["db.system.name"] != "fitasql-fake" ||
				insert.Attributes["db.query.text"] != "INSERT INTO orders (cpf, total) VALUES ($1, $2)" || insert.Parent != got[0].ID || !insert.Ended {
				t.Fatalf("the insert span: %+v", insert)
			}
			if sel.Name != "SELECT" {
				t.Fatalf("the select span: %+v", sel)
			}
			for _, s := range got {
				if text := fmt.Sprint(s.Get().Attributes); strings.Contains(text, "529") || strings.Contains(text, "12990") {
					t.Fatalf("a parameter went into the span: %v", text)
				}
			}
			// the driver received the values, and cents went through its conversion
			fake.mu.Lock()
			last := fake.calls[len(fake.calls)-2]
			fake.mu.Unlock()
			if last.args[0] != "529.982.247-25" || last.args[1] != int64(12990) {
				t.Fatalf("the parameters the driver received: %v", last.args)
			}
		})
	}
}

func TestTheErrorGoesOnTheSpanAndBackToTheApp(t *testing.T) {
	db := open(t, "fast")
	f, ctx, end := spans(t)
	_, err := db.ExecContext(ctx, "DELETE FROM broken")
	end()
	if err == nil || !strings.Contains(err.Error(), "does not exist") {
		t.Fatalf("the driver's error comes back the same: %v", err)
	}
	if s := f.Snapshot()[1].Get(); s.Error == "" {
		t.Fatalf("the span did not mark the error: %+v", s)
	}
}

func TestOutsideASpanOrWithoutTracingTheQueryGoesStraight(t *testing.T) {
	db := open(t, "fast")
	f, _, end := spans(t)
	end()
	if _, err := db.ExecContext(context.Background(), "UPDATE x SET y = 1"); err != nil {
		t.Fatal(err)
	}
	if n := len(f.Snapshot()); n != 1 {
		t.Fatalf("the query outside a span became a span: %d", n)
	}
}

func TestTransactionsPingAndPreparedStatementsKeepWorking(t *testing.T) {
	db := open(t, "slow")
	f, ctx, end := spans(t)
	defer end()
	if err := db.PingContext(ctx); err != nil {
		t.Fatal(err)
	}
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	stmt, err := tx.PrepareContext(ctx, "UPDATE stock SET n = n - $1")
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if _, err := stmt.ExecContext(ctx, i); err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if _, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true}); err == nil {
		t.Fatal("a driver without BeginTx has no read-only transactions, as without Fita")
	}
	if n := len(f.Snapshot()); n != 3 {
		t.Fatalf("expected the root and the two Execs, got %d", n)
	}
}
