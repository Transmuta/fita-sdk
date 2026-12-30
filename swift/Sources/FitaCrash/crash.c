// The crash caught by the signal, and what only Apple exposes in C (FitaCrash.h).
//
// Inside the signal, only what is safe there: no malloc, no printf, no Objective-C and no Swift. The file has been
// open since `fita_crash_install`, and the record goes out through `write` in pieces built on the stack. After the
// record, the signal goes back to whoever had it before (another crash SDK, the runtime or the system's default),
// and the app ends as it would end without Fita.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "FitaCrash.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__) || defined(__linux__)
#include <execinfo.h>
#endif

#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/ucontext.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#if TARGET_OS_IPHONE && !TARGET_OS_WATCH
#include <CoreFoundation/CoreFoundation.h>
#define FITA_HEARS_LAUNCH 1
#endif
#elif defined(__linux__)
#include <ucontext.h>
#endif

static const int k_signals[] = {SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP, SIGSYS};
#define K_COUNT (sizeof(k_signals) / sizeof(k_signals[0]))
#define K_FRAMES 128
#define K_MESSAGE 1024

static struct sigaction g_previous[K_COUNT];
static volatile int g_fd = -1;
static volatile sig_atomic_t g_installed = 0;
static volatile sig_atomic_t g_handling = 0;
static stack_t g_altstack;

#if defined(__APPLE__)
// libswiftCore's `gCRAnnotations`: where Swift leaves the `fatalError` message before stopping.
static const volatile uint64_t *g_crash_info = NULL;
#endif

// ── writing without allocating ──────────────────────────────────────────

static void put_bytes(int fd, const char *s, size_t n) {
    while (n > 0) {
        ssize_t w = write(fd, s, n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return;
        s += w;
        n -= (size_t)w;
    }
}

static void put(int fd, const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    put_bytes(fd, s, n);
}

static void put_dec(int fd, long long value) {
    char buf[24];
    int i = (int)sizeof(buf);
    unsigned long long u = value < 0 ? (unsigned long long)(-(value + 1)) + 1 : (unsigned long long)value;
    do {
        buf[--i] = (char)('0' + (u % 10));
        u /= 10;
    } while (u != 0 && i > 1);
    if (value < 0) buf[--i] = '-';
    put_bytes(fd, buf + i, sizeof(buf) - (size_t)i);
}

static void put_hex(int fd, uintptr_t value) {
    char buf[2 + 2 * sizeof(uintptr_t)];
    int i = (int)sizeof(buf);
    do {
        buf[--i] = "0123456789abcdef"[value & 0xf];
        value >>= 4;
    } while (value != 0 && i > 2);
    buf[--i] = 'x';
    buf[--i] = '0';
    put_bytes(fd, buf + i, sizeof(buf) - (size_t)i);
}

// ── the stack ───────────────────────────────────────────────────────────

size_t fita_stack(uintptr_t *out, size_t max) {
#if defined(__APPLE__) || defined(__linux__)
    if (max == 0) return 0;
    int n = backtrace((void **)out, (int)max);
    return n > 0 ? (size_t)n : 0;
#else
    (void)out;
    (void)max;
    return 0;
#endif
}

static uintptr_t context_pc(void *uap) {
    if (!uap) return 0;
#if defined(__APPLE__) && defined(__arm64__)
    ucontext_t *uc = (ucontext_t *)uap;
    return uc->uc_mcontext ? (uintptr_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss) : 0;
#elif defined(__APPLE__) && defined(__x86_64__)
    ucontext_t *uc = (ucontext_t *)uap;
    return uc->uc_mcontext ? (uintptr_t)uc->uc_mcontext->__ss.__rip : 0;
#elif defined(__linux__) && defined(__x86_64__)
    return (uintptr_t)((ucontext_t *)uap)->uc_mcontext.gregs[REG_RIP];
#elif defined(__linux__) && defined(__aarch64__)
    return (uintptr_t)((ucontext_t *)uap)->uc_mcontext.pc;
#else
    return 0;
#endif
}

#if defined(__APPLE__)
static void put_crash_message(int fd) {
    const volatile uint64_t *info = g_crash_info;
    if (!info) return;
    // version, message, signature_string, backtrace, message2
    const char *message = (const char *)(uintptr_t)info[1];
    if (!message) message = (const char *)(uintptr_t)info[4];
    if (!message) return;
    char buf[K_MESSAGE];
    size_t n = 0;
    while (n < sizeof(buf) && message[n]) {
        char c = message[n];
        buf[n++] = (c == '\n' || c == '\r') ? ' ' : c;
    }
    if (n == 0) return;
    put(fd, "message ");
    put_bytes(fd, buf, n);
    put(fd, "\n");
}

static int ends_with(const char *text, const char *suffix) {
    size_t a = strlen(text), b = strlen(suffix);
    return a >= b && strcmp(text + a - b, suffix) == 0;
}

static void find_crash_info(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !ends_with(name, "/libswiftCore.dylib")) continue;
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!header) return;
        const char *segments[] = {"__DATA", "__DATA_DIRTY"};
        for (size_t s = 0; s < 2; s++) {
            unsigned long size = 0;
            uint8_t *data = getsectiondata(header, segments[s], "__crash_info", &size);
            if (data && size >= 5 * sizeof(uint64_t)) {
                g_crash_info = (const volatile uint64_t *)data;
                return;
            }
        }
        return;
    }
}
#endif

void fita_crash_write_record(int fd, int signal, int code, uintptr_t address, uintptr_t pc) {
    if (fd < 0) return;
    put(fd, "fita-crash 1\nsignal ");
    put_dec(fd, signal);
    put(fd, "\ncode ");
    put_dec(fd, code);
    put(fd, "\naddr ");
    put_hex(fd, address);
    put(fd, "\ntime ");
    put_dec(fd, (long long)time(NULL));
    put(fd, "\n");
    if (pc) {
        put(fd, "frame ");
        put_hex(fd, pc);
        put(fd, "\n");
    }
    uintptr_t frames[K_FRAMES];
    size_t n = fita_stack(frames, K_FRAMES);
    for (size_t i = 0; i < n; i++) {
        put(fd, "frame ");
        put_hex(fd, frames[i]);
        put(fd, "\n");
    }
#if defined(__APPLE__)
    // last: reading the message means following a pointer from the runtime, and if it is corrupted the record
    // already has the signal and the stack
    put_crash_message(fd);
#endif
    put(fd, "end\n");
}

// ── the signal ──────────────────────────────────────────────────────────

static void restore_previous(void) {
    for (size_t i = 0; i < K_COUNT; i++) sigaction(k_signals[i], &g_previous[i], NULL);
    g_installed = 0;
}

// The error the processor itself raised (an invalid access, a trap instruction) happens again when the signal
// returns, and reaches whoever had the signal before with the real information. What came from `raise`, `abort` or
// `kill` has to be raised again.
static int from_fault(const siginfo_t *info) {
    if (!info) return 0;
#if defined(__APPLE__)
    return info->si_code > 0 && info->si_code < 0x10000;
#else
    return info->si_code > 0;
#endif
}

static void handler(int signal, siginfo_t *info, void *uap) {
    int saved = errno;
    if (!g_handling) {
        g_handling = 1;
        fita_crash_write_record(g_fd, signal, info ? info->si_code : 0,
                                info ? (uintptr_t)info->si_addr : 0, context_pc(uap));
    }
    restore_previous();
    errno = saved;
    if (!from_fault(info)) raise(signal);
}

int fita_crash_install(const char *path) {
    if (g_installed) return 0;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    g_fd = fd;
    g_handling = 0;

    // the first call to backtrace loads what it uses; inside the signal, it cannot
    uintptr_t warm[4];
    fita_stack(warm, 4);
#if defined(__APPLE__)
    find_crash_info();
#endif

    // a separate stack for the signal, so that a stack overflow of the main thread is recorded too
    stack_t current;
    if (sigaltstack(NULL, &current) == 0 && (current.ss_flags & SS_DISABLE)) {
        if (!g_altstack.ss_sp) {
            size_t size = 64 * 1024;
            g_altstack.ss_sp = malloc(size);
            g_altstack.ss_size = g_altstack.ss_sp ? size : 0;
            g_altstack.ss_flags = 0;
        }
        if (g_altstack.ss_sp) sigaltstack(&g_altstack, NULL);
    }

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    sigemptyset(&action.sa_mask);
    action.sa_sigaction = handler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    for (size_t i = 0; i < K_COUNT; i++) sigaction(k_signals[i], &action, &g_previous[i]);
    g_installed = 1;
    return 0;
}

void fita_crash_uninstall(void) {
    if (g_installed) restore_previous();
    int fd = g_fd;
    g_fd = -1;
    if (fd >= 0) close(fd);
}

// ── the process ─────────────────────────────────────────────────────────

int fita_debugger_attached(void) {
#if defined(__APPLE__)
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return 0;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
#else
    return 0;
#endif
}

double fita_process_start(void) {
#if defined(__APPLE__)
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return 0;
    struct timeval start = info.kp_proc.p_starttime;
    return (double)start.tv_sec + (double)start.tv_usec / 1e6;
#else
    return 0;
#endif
}

// ── how the app opened ──────────────────────────────────────────────────

double fita_ticks(void) {
#if defined(__APPLE__)
    return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e6;
#else
    struct timespec now = {0, 0};
    clock_gettime(CLOCK_BOOTTIME, &now);
    return (double)now.tv_sec * 1e3 + (double)now.tv_nsec / 1e6;
#endif
}

double fita_thread_ms(void) {
    struct timespec now = {0, 0};
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
    return (double)now.tv_sec * 1e3 + (double)now.tv_nsec / 1e6;
}

static fita_launch g_launch = {0, -1, -1, -1, 0};

void fita_launch_read(fita_launch *out) {
    *out = g_launch;
}

#if defined(FITA_HEARS_LAUNCH)
static void on_launched(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef info) {
    (void)center, (void)observer, (void)name, (void)object, (void)info;
    if (g_launch.launched < 0) g_launch.launched = fita_ticks();
}

static void on_foreground(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef info) {
    (void)center, (void)observer, (void)name, (void)object, (void)info;
    if (g_launch.foreground < 0) g_launch.foreground = fita_ticks();
    g_launch.in_background = 0;
}

static void on_background(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef info) {
    (void)center, (void)observer, (void)name, (void)object, (void)info;
    g_launch.in_background = 1;
}

// Before main. Only takes note: nothing is measured, stored or sent without the SDK on. The local center is the one
// UIKit posts to (`NSNotificationCenter`'s default one), and the names go as text so as not to need UIKit here.
__attribute__((constructor)) static void hear_the_launch(void) {
    const char *prewarm = getenv("ActivePrewarm");
    g_launch.prewarmed = prewarm != NULL && strcmp(prewarm, "1") == 0;
    double start = fita_process_start();
    struct timeval now;
    if (start > 0 && gettimeofday(&now, NULL) == 0) {
        double age = ((double)now.tv_sec + (double)now.tv_usec / 1e6 - start) * 1e3;
        // the device's clock changed in between
        if (age >= 0 && age <= 60000) g_launch.born = fita_ticks() - age;
    }
    CFNotificationCenterRef center = CFNotificationCenterGetLocalCenter();
    CFNotificationSuspensionBehavior right_away = CFNotificationSuspensionBehaviorDeliverImmediately;
    CFNotificationCenterAddObserver(center, &g_launch, on_launched, CFSTR("UIApplicationDidFinishLaunchingNotification"), NULL, right_away);
    // an app with scenes and one without them say it in different ways
    CFNotificationCenterAddObserver(center, &g_launch, on_foreground, CFSTR("UISceneWillEnterForegroundNotification"), NULL, right_away);
    CFNotificationCenterAddObserver(center, &g_launch, on_foreground, CFSTR("UIApplicationWillEnterForegroundNotification"), NULL, right_away);
    CFNotificationCenterAddObserver(center, &g_launch, on_foreground, CFSTR("UIApplicationDidBecomeActiveNotification"), NULL, right_away);
    CFNotificationCenterAddObserver(center, &g_launch, on_background, CFSTR("UIApplicationDidEnterBackgroundNotification"), NULL, right_away);
}
#endif

// ── the loaded images ───────────────────────────────────────────────────

uint32_t fita_image_count(void) {
#if defined(__APPLE__)
    return _dyld_image_count();
#else
    return 0;
#endif
}

int fita_image_at(uint32_t index, fita_image *out) {
#if defined(__APPLE__)
    if (!out) return -1;
    const struct mach_header *header = _dyld_get_image_header(index);
    if (!header) return -1;
    memset(out, 0, sizeof(*out));
    out->name = _dyld_get_image_name(index);
    out->address = (uint64_t)(uintptr_t)header;
    int wide = header->magic == MH_MAGIC_64 || header->magic == MH_CIGAM_64;
    uintptr_t cursor = (uintptr_t)header + (wide ? sizeof(struct mach_header_64) : sizeof(struct mach_header));
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (strcmp(segment->segname, "__TEXT") == 0) {
                out->size = segment->vmsize;
                out->vmaddr = segment->vmaddr;
            }
        } else if (command->cmd == LC_UUID) {
            const struct uuid_command *uuid = (const struct uuid_command *)command;
            memcpy(out->uuid, uuid->uuid, 16);
            out->has_uuid = 1;
        }
        if (command->cmdsize == 0) break;
        cursor += command->cmdsize;
    }
    return 0;
#else
    (void)index;
    (void)out;
    return -1;
#endif
}

// ── the main thread, seen by the watchdog ───────────────────────────────

#if defined(__APPLE__)
static mach_port_t g_main_thread = MACH_PORT_NULL;

static uintptr_t strip(uintptr_t address) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip((void *)address, ptrauth_key_return_address);
#else
    return address;
#endif
}

// Follows the chain of frames through the frame pointer, reading memory through the kernel: a corrupted pointer
// becomes a refused read, not a crash.
static size_t walk(uintptr_t fp, uintptr_t *out, size_t n, size_t max) {
    while (fp != 0 && n < max) {
        uintptr_t frame[2] = {0, 0};
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof(frame), (vm_address_t)frame, &got) != KERN_SUCCESS ||
            got != sizeof(frame))
            break;
        uintptr_t back = strip(frame[1]);
        if (back == 0) break;
        out[n++] = back;
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    return n;
}
#endif

void fita_remember_main_thread(void) {
#if defined(__APPLE__)
    g_main_thread = pthread_mach_thread_np(pthread_self());
#endif
}

size_t fita_main_thread_stack(uintptr_t *out, size_t max) {
#if defined(__APPLE__)
    mach_port_t thread = g_main_thread;
    if (thread == MACH_PORT_NULL || max == 0) return 0;
    if (pthread_mach_thread_np(pthread_self()) == thread) return fita_stack(out, max);
    if (thread_suspend(thread) != KERN_SUCCESS) return 0;
    size_t n = 0;
#if defined(__arm64__)
    arm_thread_state64_t state;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count) == KERN_SUCCESS) {
        out[n++] = strip((uintptr_t)arm_thread_state64_get_pc(state));
        n = walk((uintptr_t)arm_thread_state64_get_fp(state), out, n, max);
    }
#elif defined(__x86_64__)
    x86_thread_state64_t state;
    mach_msg_type_number_t count = x86_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, x86_THREAD_STATE64, (thread_state_t)&state, &count) == KERN_SUCCESS) {
        out[n++] = (uintptr_t)state.__rip;
        n = walk((uintptr_t)state.__rbp, out, n, max);
    }
#endif
    thread_resume(thread);
    return n;
#else
    (void)out;
    (void)max;
    return 0;
#endif
}
