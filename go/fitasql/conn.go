package fitasql

// The connection and the prepared statement, wrapped. database/sql finds out what the driver can do by the
// interfaces it has; since the wrapper has all of them, each method here does, with a driver that lacks its own,
// what database/sql would do.

//lint:file-ignore SA1019 an old driver only has the interfaces Go marked as deprecated, and database/sql still accepts them

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
)

// conn is a driver connection, with its queries measured.
type conn struct {
	base   driver.Conn
	system string
}

func (c *conn) Prepare(query string) (driver.Stmt, error) {
	return c.PrepareContext(context.Background(), query)
}

func (c *conn) PrepareContext(ctx context.Context, query string) (driver.Stmt, error) {
	var (
		s   driver.Stmt
		err error
	)
	if p, ok := c.base.(driver.ConnPrepareContext); ok {
		s, err = p.PrepareContext(ctx, query)
	} else {
		if err = ctx.Err(); err == nil {
			s, err = c.base.Prepare(query)
		}
	}
	if err != nil {
		return nil, err
	}
	out := &stmt{base: s, conn: c.base, query: query, system: c.system}
	// ColumnConverter (old) only when the driver has it: without it, database/sql converts the standard way,
	// and a fake one would change the conversion
	if _, ok := s.(driver.ColumnConverter); ok {
		return &stmtWithConverter{out}, nil
	}
	return out, nil
}

func (c *conn) Close() error { return c.base.Close() }

func (c *conn) Begin() (driver.Tx, error) {
	return c.base.Begin()
}

func (c *conn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	if b, ok := c.base.(driver.ConnBeginTx); ok {
		return b.BeginTx(ctx, opts)
	}
	// what database/sql would do with a driver without BeginTx
	if opts.Isolation != driver.IsolationLevel(sql.LevelDefault) {
		return nil, errors.New("sql: driver does not support non-default isolation level")
	}
	if opts.ReadOnly {
		return nil, errors.New("sql: driver does not support read-only transactions")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return c.base.Begin()
}

// ExecContext and QueryContext use the driver's shortcut, when it has one. Without it, driver.ErrSkip makes
// database/sql prepare and execute through the stmt, which is also measured.
func (c *conn) ExecContext(ctx context.Context, query string, args []driver.NamedValue) (r driver.Result, err error) {
	switch e := c.base.(type) {
	case driver.ExecerContext:
		span := start(ctx, c.system, query)
		r, err = e.ExecContext(ctx, query, args)
		finish(span, err)
	case driver.Execer:
		var vals []driver.Value
		if vals, err = values(args); err != nil {
			return nil, err
		}
		if err = ctx.Err(); err != nil {
			return nil, err
		}
		span := start(ctx, c.system, query)
		r, err = e.Exec(query, vals)
		finish(span, err)
	default:
		return nil, driver.ErrSkip
	}
	return r, err
}

func (c *conn) QueryContext(ctx context.Context, query string, args []driver.NamedValue) (r driver.Rows, err error) {
	switch q := c.base.(type) {
	case driver.QueryerContext:
		span := start(ctx, c.system, query)
		r, err = q.QueryContext(ctx, query, args)
		finish(span, err)
	case driver.Queryer:
		var vals []driver.Value
		if vals, err = values(args); err != nil {
			return nil, err
		}
		if err = ctx.Err(); err != nil {
			return nil, err
		}
		span := start(ctx, c.system, query)
		r, err = q.Query(query, vals)
		finish(span, err)
	default:
		return nil, driver.ErrSkip
	}
	return r, err
}

func (c *conn) Ping(ctx context.Context) error {
	if p, ok := c.base.(driver.Pinger); ok {
		return p.Ping(ctx)
	}
	return nil
}

func (c *conn) ResetSession(ctx context.Context) error {
	if r, ok := c.base.(driver.SessionResetter); ok {
		return r.ResetSession(ctx)
	}
	return nil
}

func (c *conn) IsValid() bool {
	if v, ok := c.base.(driver.Validator); ok {
		return v.IsValid()
	}
	return true
}

// CheckNamedValue lets the driver convert the types only it knows.
func (c *conn) CheckNamedValue(nv *driver.NamedValue) error {
	if n, ok := c.base.(driver.NamedValueChecker); ok {
		return n.CheckNamedValue(nv)
	}
	return driver.ErrSkip
}

// ----- the stmt -----

// stmt is a prepared statement. It keeps the text, which the driver does not give back.
type stmt struct {
	base   driver.Stmt
	conn   driver.Conn
	query  string
	system string
}

func (s *stmt) Close() error  { return s.base.Close() }
func (s *stmt) NumInput() int { return s.base.NumInput() }

func (s *stmt) Exec(args []driver.Value) (driver.Result, error) {
	return s.base.Exec(args)
}

func (s *stmt) Query(args []driver.Value) (driver.Rows, error) {
	return s.base.Query(args)
}

// values are the parameters as an old driver receives them, without names.
func values(named []driver.NamedValue) ([]driver.Value, error) {
	out := make([]driver.Value, len(named))
	for i, nv := range named {
		if nv.Name != "" {
			return nil, errors.New("sql: driver does not support the use of Named Parameters")
		}
		out[i] = nv.Value
	}
	return out, nil
}

func (s *stmt) ExecContext(ctx context.Context, args []driver.NamedValue) (driver.Result, error) {
	span := start(ctx, s.system, s.query)
	var (
		r   driver.Result
		err error
	)
	if e, ok := s.base.(driver.StmtExecContext); ok {
		r, err = e.ExecContext(ctx, args)
	} else if err = ctx.Err(); err == nil {
		var vals []driver.Value
		if vals, err = values(args); err == nil {
			r, err = s.base.Exec(vals)
		}
	}
	finish(span, err)
	return r, err
}

func (s *stmt) QueryContext(ctx context.Context, args []driver.NamedValue) (driver.Rows, error) {
	span := start(ctx, s.system, s.query)
	var (
		r   driver.Rows
		err error
	)
	if q, ok := s.base.(driver.StmtQueryContext); ok {
		r, err = q.QueryContext(ctx, args)
	} else if err = ctx.Err(); err == nil {
		var vals []driver.Value
		if vals, err = values(args); err == nil {
			r, err = s.base.Query(vals)
		}
	}
	finish(span, err)
	return r, err
}

// CheckNamedValue is the driver stmt's, or the connection's: database/sql only asks the connection if the
// stmt does not have it, and the one here always does.
func (s *stmt) CheckNamedValue(nv *driver.NamedValue) error {
	if n, ok := s.base.(driver.NamedValueChecker); ok {
		return n.CheckNamedValue(nv)
	}
	if n, ok := s.conn.(driver.NamedValueChecker); ok {
		return n.CheckNamedValue(nv)
	}
	return driver.ErrSkip
}

// stmtWithConverter is the stmt of a driver that has ColumnConverter.
type stmtWithConverter struct{ *stmt }

func (s *stmtWithConverter) ColumnConverter(idx int) driver.ValueConverter {
	return s.base.(driver.ColumnConverter).ColumnConverter(idx)
}
