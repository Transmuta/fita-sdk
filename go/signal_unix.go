//go:build unix

package fita

import (
	"os"
	"os/signal"
	"syscall"
)

// hookSIGTERM: with HandleSIGTERM, the signal belongs to the SDK. It waits up to 2 s for the sending and gives the
// signal back, so that the process ends as it would without the SDK (killed by SIGTERM). That is why it is an option:
// with the app's signal.Notify, both would hear the same signal, and the SDK would cut the app's shutdown short.
func (c *Client) hookSIGTERM() {
	ch := make(chan os.Signal, 1)
	signal.Notify(ch, syscall.SIGTERM)
	stop := c.stop
	go func() {
		select {
		case <-stop:
			return
		case <-ch:
		}
		func() {
			defer func() { _ = recover() }()
			c.flushAll(exitWait, true)
		}()
		signal.Reset(syscall.SIGTERM)
		_ = syscall.Kill(os.Getpid(), syscall.SIGTERM)
	}()
	c.cleanups = append(c.cleanups, func() { signal.Stop(ch) })
}
