// Package fitagin connects gin (github.com/gin-gonic/gin) to Fita: a middleware that, on each request, puts
// the place of the user and the flags in the ctx, sends the panic and the error that become a 5xx, measures
// the duration by route (the http.server.request.duration metric), and makes the request a span, when the
// traces are on (fita.sh/go/tracing).
//
//	r := gin.Default()        // with gin.Recovery, which answers 500 on a panic
//	r.Use(fitagin.Middleware()) // after it
//
// It does not change what gin does: the panic is sent and goes on to gin.Recovery (which answers 500 and
// writes the stack, as without Fita), and that is why the middleware comes after it. An error the handler
// records with c.Error in a 5xx response goes to Errors, only once: if the app already sent the same error
// with fita.CaptureError, it does not go again.
//
// Inside the handler, use the request's ctx so that the user and the flags hold for the whole request:
//
//	ctx := fita.WithUser(c.Request.Context(), user.ID)
package fitagin

import (
	"net/http"

	"github.com/gin-gonic/gin"

	_ "fita.sh/go" // connects the integrations' door
	"fita.sh/go/internal/hook"
	"fita.sh/go/internal/serve"
)

// Version is the version of this module. The tag in the fita-go mirror is fitagin/vX.Y.Z.
const Version = "0.1.0"

// Middleware returns Fita's middleware for gin.
func Middleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		request := c.Request.Context()
		ctx, measure := serve.Request(c.Request, c.FullPath)
		ctx, span := serve.Start(ctx, c.Request)
		c.Request = c.Request.WithContext(ctx)
		defer func() {
			if v := recover(); v != nil {
				if v != http.ErrAbortHandler {
					hook.Panic(ctx, v, "gin")
				}
				measure.End(c.Request.Method, c.FullPath(), serve.Received(request, http.StatusInternalServerError, c.Writer.Written()))
				serve.End(span, c.Request.Method, c.FullPath(), http.StatusInternalServerError, hook.PanicText(v))
				panic(v)
			}
			status := c.Writer.Status()
			if status >= 500 {
				for _, e := range c.Errors {
					if e != nil && e.Err != nil {
						hook.Error(ctx, e.Err, "gin")
					}
				}
			}
			problem := ""
			if last := c.Errors.Last(); last != nil && status >= 500 {
				problem = last.Error()
			}
			measure.End(c.Request.Method, c.FullPath(), serve.Received(request, status, c.Writer.Written()))
			serve.End(span, c.Request.Method, c.FullPath(), status, problem)
		}()
		c.Next()
	}
}
