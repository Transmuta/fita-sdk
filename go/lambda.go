package fita

// Function handlers: AWS Lambda, and any platform that freezes the process between calls.

import (
	"context"
	"time"
)

// WrapHandler puts Fita around a function handler, such as AWS Lambda's:
//
//	lambda.Start(fita.WrapHandler(handle)) // func handle(ctx context.Context, e events.SQSEvent) (string, error)
//
// Each call is a request of its own: its logs and steps go with its error. The error it returns, or its panic, is sent
// as not handled and goes on as it would without Fita. The process may be frozen as soon as the handler answers, with
// the queue still in memory: the wrapped one waits up to 2 s (and never past the ctx's deadline) for what the call sent.
func WrapHandler[In, Out any](handler func(context.Context, In) (Out, error)) func(context.Context, In) (Out, error) {
	return func(ctx context.Context, in In) (out Out, err error) {
		ctx = invocation(ctx)
		defer func() {
			v := recover()
			endInvocation(ctx, v, err)
			if v != nil {
				panic(v)
			}
		}()
		return handler(ctx, in)
	}
}

// invocation opens the context of a call.
func invocation(ctx context.Context) (out context.Context) {
	out = orBackground(ctx)
	defer std.guard("WrapHandler")
	return openRequest(out, &request{})
}

// endInvocation sends the panic or the error of a call and waits for what it sent.
func endInvocation(ctx context.Context, v any, err error) {
	defer std.guard("WrapHandler")
	if v != nil {
		std.capturePanic(ctx, v, "aws-lambda")
	} else {
		std.captureUnhandled(ctx, err, "aws-lambda")
	}
	wait := exitWait
	if deadline, ok := ctx.Deadline(); ok {
		wait = min(wait, time.Until(deadline))
	}
	std.Flush(wait)
}
