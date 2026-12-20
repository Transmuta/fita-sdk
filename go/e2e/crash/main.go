// The error that escapes unhandled (e2e/README.md): a panic in main, with the defer fita.Recover() that a
// customer's app adds. The error has to arrive, and the process has to exit as it would without the SDK: in Go,
// with 2 and the stack on stderr.
package main

import (
	"fmt"
	"os"
	"time"

	fita "fita.sh/go"
)

func processOrder() {
	panic(fmt.Errorf("unhandled crash %s", os.Getenv("FITA_RELEASE")))
}

func main() {
	fita.Init(fita.Options{})
	defer fita.Close(2 * time.Second)
	defer fita.Recover()
	processOrder()
}
