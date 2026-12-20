// Package contracterr has the error types with the names contract/errors.json uses, for the contract
// test to build the chain. Only the tests import it.
package contracterr

// TypeError is an error with a cause, named TypeError.
type TypeError struct {
	Msg   string
	Cause error
}

func (e *TypeError) Error() string { return e.Msg }
func (e *TypeError) Unwrap() error { return e.Cause }

// Error is an error with a cause, named Error.
type Error struct {
	Msg   string
	Cause error
}

func (e *Error) Error() string { return e.Msg }
func (e *Error) Unwrap() error { return e.Cause }
