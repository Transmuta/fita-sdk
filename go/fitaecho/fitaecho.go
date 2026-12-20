// Package fitaecho connects echo v5 (github.com/labstack/echo/v5) to Fita: a middleware that, on each
// request, puts the place of the user and the flags in the ctx, sends the panic and the error that becomes
// a 5xx, measures the duration by route (the http.server.request.duration metric), and makes the request a
// span, when the traces are on (fita.sh/go/tracing).
//
//	e := echo.New()
//	e.Use(middleware.Recover()) // echo's own, which turns the panic into a 500
//	e.Use(fitaecho.Middleware())
//
// It does not change what echo does: the error the handler returns goes on to the HTTPErrorHandler, and the
// panic goes on to middleware.Recover (or to net/http, without it). An error that becomes a 5xx goes to
// Errors only once: if the app already sent the same error with fita.CaptureError, it does not go again.
//
// Inside the handler, use the request's ctx so that the user and the flags hold for the whole request:
//
//	ctx := fita.WithUser(c.Request().Context(), user.ID)
package fitaecho

import (
	"errors"
	"net/http"

	"github.com/labstack/echo/v5"

	_ "fita.sh/go" // connects the integrations' door
	"fita.sh/go/internal/hook"
	"fita.sh/go/internal/serve"
)

// Version is the version of this module. The tag in the fita-go mirror is fitaecho/vX.Y.Z.
const Version = "0.1.0"

// Middleware returns Fita's middleware for echo.
func Middleware() echo.MiddlewareFunc {
	return func(next echo.HandlerFunc) echo.HandlerFunc {
		return func(c *echo.Context) (err error) {
			r := c.Request()
			ctx, measure := serve.Time(hook.Request(r.Context()))
			ctx, span := serve.Start(ctx, r)
			c.SetRequest(r.WithContext(ctx))
			defer func() {
				if v := recover(); v != nil {
					if v != http.ErrAbortHandler {
						hook.Panic(ctx, v, "echo")
					}
					measure.End(r.Method, c.Path(), serve.Received(r.Context(), http.StatusInternalServerError, committed(c)))
					serve.End(span, r.Method, c.Path(), http.StatusInternalServerError, hook.PanicText(v))
					panic(v)
				}
				status, problem := statusOf(c, err)
				if err != nil && status >= 500 {
					hook.Error(ctx, err, "echo")
				}
				measure.End(r.Method, c.Path(), serve.Received(r.Context(), status, committed(c)))
				serve.End(span, r.Method, c.Path(), status, problem)
			}()
			return next(c)
		}
	}
}

// committed says whether the response already started going out.
func committed(c *echo.Context) bool {
	resp, _ := echo.UnwrapResponse(c.Response())
	return resp != nil && resp.Committed
}

// statusOf is the code the response had, or will have: with an error, the one echo's HTTPErrorHandler
// chooses (the error's, or 500), unless the response already went out.
func statusOf(c *echo.Context, err error) (int, string) {
	resp, _ := echo.UnwrapResponse(c.Response())
	if resp != nil && resp.Committed {
		return resp.Status, ""
	}
	if err == nil {
		if resp != nil {
			return resp.Status, ""
		}
		return http.StatusOK, ""
	}
	code := http.StatusInternalServerError
	var sc echo.HTTPStatusCoder
	if errors.As(err, &sc) {
		if s := sc.StatusCode(); s != 0 {
			code = s
		}
	}
	return code, err.Error()
}
