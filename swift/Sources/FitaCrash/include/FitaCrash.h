// What the Fita SDK does in C: what has to run inside a signal (the crash), without allocating memory or calling
// what is not safe there, and what only Apple exposes in C (the loaded images, the main thread's stack, the
// debugger, and the time the process started and how the app opened).
//
// The crash record is text, one line per field, written to a file opened beforehand, and read on the app's next
// launch:
//
//   fita-crash 1
//   signal 11
//   code 1
//   addr 0x10
//   time 1765850000
//   frame 0x1045a3f10      (from the newest to the oldest)
//   message <the fatalError message, when Swift left one>
//   end
#ifndef FITA_CRASH_H
#define FITA_CRASH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opens (and empties) the crash file and turns on the signals. 0 if it did.
int fita_crash_install(const char *path);

/// Gives the signals back to whoever had them before and closes the file.
void fita_crash_uninstall(void);

/// Writes a record like the signal's, without dying: only for the tests of the format.
void fita_crash_write_record(int fd, int signal, int code, uintptr_t address, uintptr_t pc);

/// The current thread's stack, from the newest frame to the oldest. How many frames.
size_t fita_stack(uintptr_t *out, size_t max);

/// 1 if a debugger is attached to the process (Xcode), 0 if not or if there is no way to know.
int fita_debugger_attached(void);

/// The time the process started, in seconds since 1970, or 0 if there is no way to know.
double fita_process_start(void);

/// Milliseconds of a clock that never goes back, and that counts while the device sleeps.
double fita_ticks(void);

/// Milliseconds of processor the current thread has used.
double fita_thread_ms(void);

/// How the process was born and what has happened to the app since, heard from before `main`. The times are in
/// `fita_ticks`; -1, it has not happened, or cannot be known (outside iOS, everything).
typedef struct {
    /// iOS started the process ahead of time (`ActivePrewarm`, which it takes out of the environment in the launch).
    int prewarmed;
    double born;
    /// The end of the launch.
    double launched;
    /// The first time in the foreground.
    double foreground;
    int in_background;
} fita_launch;

/// Read from the main thread, where UIKit says these things.
void fita_launch_read(fita_launch *out);

/// A loaded image (the app, the frameworks), for the stack to be translated later.
typedef struct {
    const char *name;
    uint64_t address;
    uint64_t size;
    uint64_t vmaddr;
    uint8_t uuid[16];
    int has_uuid;
} fita_image;

/// How many images are loaded (0 outside Apple).
uint32_t fita_image_count(void);

/// The image at `index`. 0 if it was read.
int fita_image_at(uint32_t index, fita_image *out);

/// Remembers which one is the main thread. Called from the main thread itself.
void fita_remember_main_thread(void);

/// The main thread's stack, read from another thread (the app hang watchdog). How many frames.
size_t fita_main_thread_stack(uintptr_t *out, size_t max);

#ifdef __cplusplus
}
#endif

#endif
