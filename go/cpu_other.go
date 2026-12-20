//go:build !unix

package fita

import "time"

// Outside Unix, the standard library has no portable way to read the process's CPU: the metric is not sent.
func processCPU() (time.Duration, bool) { return 0, false }
