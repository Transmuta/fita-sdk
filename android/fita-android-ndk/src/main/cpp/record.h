// The record of a crash (record.c), for whoever handles the signal (crash.c).
#pragma once

#include <signal.h>
#include <stddef.h>
#include <stdint.h>

// the longest file path, with the trailing zero
#define K_PATH 512

typedef struct {
    uintptr_t pc, fp, sp, lr;
} regs_t;

// ── inside the signal ──

// Where the thread was: the context the kernel gives to the handler.
regs_t registers(const void *context);

// Writes the current thread's crash to the file. One thread at a time.
void record_crash(const char *path, int signal, const siginfo_t *info, const void *context);

// ── outside the signal ──

// Opens what reading memory needs. 0 if it failed, and then there is no way to record.
int record_prepare(void);

// Where to write the next scope, or NULL if it does not fit. It only counts after record_scope_use.
char *record_scope_draft(size_t length);
void record_scope_use(size_t length);
