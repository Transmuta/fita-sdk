// The crash of the app's native code (C, C++, Rust), recorded from inside the signal itself.
//
// Inside the signal, only what is safe there: no malloc, no printf, no dl_iterate_phdr (which takes the
// loader's lock, and whoever crashed may be holding it) and no Java. The record goes out through write, with
// memory already reserved, and every read of memory that is not ours goes through the kernel (a pipe): a bad
// pointer becomes a refused read, and not a second crash. After the record, the signal goes to whoever had it
// before (on Android, the one that writes the stack to Logcat and shows "the app has stopped"), with the same
// information, and the app ends as it would end without Fita.
//
// Not every signal closes the app: a runtime (ART, Unity, a JavaScript engine) handles its own invalid access
// and carries on, and the record of that scare cannot stay, nor take the place of the real crash that may come
// later. The kernel is the one that tells whether the thread came out alive: before passing the signal on, the
// thread sends itself a second signal, blocked. When it leaves the handler by any path (siglongjmp, or
// returning to where it stopped), the mask opens again, the second signal arrives and deletes the record. If
// the process ends, it does not arrive.
//
// What is recorded, and how, is in record.c.
#define _GNU_SOURCE
#include "record.h"

#include <errno.h>
#include <jni.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

static const int k_signals[] = {SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP, SIGSYS};
#define K_SIGNALS ((int)(sizeof(k_signals) / sizeof(k_signals[0])))
#define K_ALTSTACK (32 * 1024)
#define K_SLOTS 4

static struct sigaction g_previous[K_SIGNALS];
static int g_hooked = 0;
static atomic_int g_enabled = 0;
static atomic_int g_writing = 0;  // the thread that is recording
// the thread of each record that still counts; 0 is a free slot. More than one only when two crash together
static atomic_int g_slots[K_SLOTS];
static int g_probe = 0;  // the second signal; 0 if none is free
static char g_path[K_PATH];
static size_t g_digit;  // the character of the file name that changes with the slot

// ── the record that counts ──────────────────────────────────────────────

static int self(void) { return (int)syscall(__NR_gettid); }

static void slot_path(int slot, char *out) {
    memcpy(out, g_path, sizeof(g_path));
    out[g_digit] = (char)('0' + slot);
}

static int has_record(int thread) {
    for (int i = 0; i < K_SLOTS; i++) {
        if (atomic_load(&g_slots[i]) == thread) return 1;
    }
    return 0;
}

// The thread came out of the signal alive: what it recorded was not a crash.
static void forget(int thread) {
    for (int i = 0; i < K_SLOTS; i++) {
        if (atomic_load(&g_slots[i]) != thread) continue;
        char path[K_PATH];
        slot_path(i, path);
        unlink(path);
        atomic_store(&g_slots[i], 0);
    }
    int me = thread;
    atomic_compare_exchange_strong(&g_writing, &me, 0);
}

static void keep_record(int me, int signal, const siginfo_t *info, const void *context) {
    // one thread records at a time; the other waits, up to 2 s
    struct timespec pause = {0, 10 * 1000 * 1000};
    int nobody = 0;
    for (int i = 0; !atomic_compare_exchange_strong(&g_writing, &nobody, me); i++) {
        if (i == 200) return;
        nobody = 0;
        nanosleep(&pause, NULL);
    }
    int slot = 0;
    while (slot < K_SLOTS - 1 && atomic_load(&g_slots[slot]) != 0) slot++;
    atomic_store(&g_slots[slot], me);
    char path[K_PATH];
    slot_path(slot, path);
    record_crash(path, signal, info, context);
    atomic_store(&g_writing, 0);
}

// Did the error happen inside a signal handler (the stack is the alternate one)? If there is no way to know, yes.
static int inside_handler(const void *context) {
    stack_t stack;
    if (sigaltstack(NULL, &stack) != 0 || (stack.ss_flags & SS_DISABLE)) return 1;
    uintptr_t sp = registers(context).sp, start = (uintptr_t)stack.ss_sp;
    return sp >= start && sp < start + stack.ss_size;
}

// ── the second signal ───────────────────────────────────────────────────

// The kernel calls, with the mask of 64 signals: the sigset_t of 32-bit Android only has 32.
static uint64_t bit(int signal) { return (uint64_t)1 << (signal - 1); }

static void block(uint64_t mask) { syscall(__NR_rt_sigprocmask, SIG_BLOCK, &mask, NULL, sizeof(mask)); }

// The handler the kernel has now: debuggerd goes back to the default underneath the sigaction the app sees.
static uintptr_t installed(int signal) {
    uintptr_t action[8] = {0};  // the handler is the first field on all four architectures
    if (syscall(__NR_rt_sigaction, signal, NULL, action, sizeof(uint64_t)) != 0) return 0;
    return action[0];
}

static void survived(int signal, siginfo_t *info, void *context) {
    (void)signal;
    (void)context;
    int saved = errno;
    if (info && info->si_code == SI_TKILL && info->si_pid == getpid()) forget(self());
    errno = saved;
}

static void arm(int me) {
    // other code in the app may have taken the signal afterwards: then it goes without ours
    if (g_probe && installed(g_probe) == (uintptr_t)survived) syscall(__NR_tgkill, getpid(), me, g_probe);
}

static void disarm(void) {
    if (!g_probe) return;
    uint64_t mask = bit(g_probe);
    struct timespec now = {0, 0};
    while (syscall(__NR_rt_sigtimedwait, &mask, NULL, &now, sizeof(mask)) == g_probe) {
    }
}

static void choose_probe(void) {
    // a real-time signal nobody owns: they are delivered after the ones that close the process
    for (int s = SIGRTMAX; s >= SIGRTMIN && !g_probe; s--) {
        struct sigaction action;
        if (sigaction(s, NULL, &action) != 0 || action.sa_handler != SIG_DFL) continue;
        memset(&action, 0, sizeof(action));
        sigemptyset(&action.sa_mask);
        action.sa_sigaction = survived;
        action.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESTART;
        if (sigaction(s, &action, NULL) == 0) g_probe = s;
    }
}

// ── the signal ──────────────────────────────────────────────────────────

static void handler(int signal, siginfo_t *info, void *context) {
    int saved = errno;
    const struct sigaction *previous = NULL;
    for (int i = 0; i < K_SIGNALS; i++) {
        if (k_signals[i] == signal) previous = &g_previous[i];
    }
    if (!previous || !info) return;
    // what the processor raised happens again when the signal returns; abort and kill do not
    int fault = info->si_code > 0;
    int function = previous->sa_handler != SIG_DFL && previous->sa_handler != SIG_IGN;
    if (previous->sa_handler == SIG_IGN && !fault) return;

    int me = self(), mine = 0;
    if (atomic_load(&g_enabled)) {
        mine = atomic_load(&g_writing) == me || has_record(me);
        if (mine && !inside_handler(context)) {
            // it left the previous signal without opening the mask again, and the second signal did not arrive
            forget(me);
            mine = 0;
        }
        // an error inside the handler of whoever had the signal does not take the place of the first one
        if (!mine) {
            keep_record(me, signal, info, context);
            mine = has_record(me);
        }
    }

    if (!function) {
        sigaction(signal, previous, NULL);
        errno = saved;
        if (!fault) syscall(__NR_rt_tgsigqueueinfo, getpid(), me, signal, info);
        return;
    }
    // whoever had the signal before runs with what the kernel would give them: the same information and their own mask
    uintptr_t before = registers(context).pc;
    uint64_t mask = 0;
    memcpy(&mask, &previous->sa_mask, sizeof(previous->sa_mask) < sizeof(mask) ? sizeof(previous->sa_mask) : sizeof(mask));
    if (!(previous->sa_flags & SA_NODEFER)) mask |= bit(signal);
    if (mine && g_probe) mask |= bit(g_probe);
    block(mask);
    if (mine) arm(me);
    errno = saved;
    if (previous->sa_flags & SA_SIGINFO) previous->sa_sigaction(signal, info, context);
    else previous->sa_handler(signal);
    if (mine && fault) {
        // It came back here, and it can be decided without the second signal. With the signal at the system's
        // default, the instruction repeats and the process ends. Otherwise, the handler fixed the error; and if
        // it did not, the repetition gets here again and is recorded again.
        disarm();
        if (installed(signal) != (uintptr_t)SIG_DFL || registers(context).pc != before) forget(me);
    }
    // Coming back from an abort closes the app anyway (abort removes the handler and raises the signal again,
    // without going through here): the record stays. For the other signals that are sent, the second signal
    // decides: with the process ending, the kernel first delivers the one that ends it.
    if (mine && signal == SIGABRT) disarm();
    errno = saved;
}

static void alternate_stack(void) {
    // Android already gives each thread an alternate stack; this one is for when there is none
    stack_t current;
    if (sigaltstack(NULL, &current) != 0 || !(current.ss_flags & SS_DISABLE)) return;
    void *memory = mmap(NULL, K_ALTSTACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (memory == MAP_FAILED) return;
    stack_t mine = {.ss_sp = memory, .ss_flags = 0, .ss_size = K_ALTSTACK};
    sigaltstack(&mine, NULL);
}

JNIEXPORT jboolean JNICALL Java_sh_fita_android_ndk_Native_install(JNIEnv *env, jclass type, jbyteArray path) {
    (void)type;
    jsize n = (*env)->GetArrayLength(env, path);
    if (n <= 5 || n >= (jsize)sizeof(g_path)) return JNI_FALSE;
    atomic_store(&g_enabled, 0);
    (*env)->GetByteArrayRegion(env, path, 0, n, (jbyte *)g_path);
    g_path[n] = 0;
    g_digit = (size_t)n - 5;  // the last character before ".txt"
    for (int i = 0; i < K_SLOTS; i++) atomic_store(&g_slots[i], 0);
    if (!record_prepare()) return JNI_FALSE;
    if (!g_hooked) {
        alternate_stack();
        choose_probe();
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        sigemptyset(&action.sa_mask);
        action.sa_sigaction = handler;
        // SA_NODEFER: an error inside the recording itself still reaches whoever had the signal before
        action.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER;
        for (int i = 0; i < K_SIGNALS; i++) {
            if (sigaction(k_signals[i], NULL, &g_previous[i]) == 0) sigaction(k_signals[i], &action, &g_previous[i]);
        }
        g_hooked = 1;
    }
    atomic_store(&g_enabled, 1);
    return JNI_TRUE;
}

// Turned off, the signal is only passed on: taking ours out of the middle of the chain would take along whoever
// came in later.
JNIEXPORT void JNICALL Java_sh_fita_android_ndk_Native_disable(JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    atomic_store(&g_enabled, 0);
}

JNIEXPORT void JNICALL Java_sh_fita_android_ndk_Native_scope(JNIEnv *env, jclass type, jbyteArray json) {
    (void)type;
    // whoever calls the SDK is alive: what this thread recorded was not a crash
    int me = self();
    if (has_record(me)) forget(me);
    jsize n = (*env)->GetArrayLength(env, json);
    char *draft = n < 0 ? NULL : record_scope_draft((size_t)n);
    if (!draft) return;
    (*env)->GetByteArrayRegion(env, json, 0, n, (jbyte *)draft);
    record_scope_use((size_t)n);
}
