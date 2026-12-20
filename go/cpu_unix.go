//go:build unix

package fita

import (
	"syscall"
	"time"
)

// processCPU is the CPU time of the process so far, user and system.
func processCPU() (time.Duration, bool) {
	var u syscall.Rusage
	if syscall.Getrusage(syscall.RUSAGE_SELF, &u) != nil {
		return 0, false
	}
	return time.Duration(u.Utime.Nano() + u.Stime.Nano()), true
}
