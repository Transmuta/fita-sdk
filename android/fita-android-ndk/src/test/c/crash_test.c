// The signal handler (crash.c) on an ordinary Linux, without a device: each case runs in a child process, which
// crashes or carries on, and the test reads the record that was left, as the app's next launch would. Compiled
// and run by scripts/native.sh. The code comes in whole here, and the JNI is a fake one.
#include "../../main/cpp/record.c"
#include "../../main/cpp/crash.c"

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <dirent.h>
#include <pthread.h>

static char g_dir[256];
static int g_failed = 0;

// ── the fake JNI: a byte array is a pointer to {size, text} ──

typedef struct {
    jsize n;
    const char *text;
} bytes_t;

static jsize fake_length(JNIEnv *env, jarray a) {
    (void)env;
    return ((bytes_t *)a)->n;
}

static void fake_region(JNIEnv *env, jbyteArray a, jsize from, jsize n, jbyte *out) {
    (void)env;
    memcpy(out, ((bytes_t *)a)->text + from, (size_t)n);
}

static struct JNINativeInterface g_jni = {.GetArrayLength = fake_length, .GetByteArrayRegion = fake_region};
static JNIEnv g_env = &g_jni;

static void scope(const char *person) {
    bytes_t b = {(jsize)strlen(person), person};
    Java_sh_fita_android_ndk_Native_scope(&g_env, NULL, (jbyteArray)&b);
}

static void install(void) {
    char path[300];
    snprintf(path, sizeof(path), "%s/0123456789abcdef0123456789abcdef.txt", g_dir);
    bytes_t b = {(jsize)strlen(path), path};
    if (!Java_sh_fita_android_ndk_Native_install(&g_env, NULL, (jbyteArray)&b)) _exit(99);
    scope("user-1");
}

// ── whoever had the signal before ───────────────────────────────────────

static sigjmp_buf g_back;
static int g_save_mask = 1;
static char *g_page;

static void jumps(int s, siginfo_t *i, void *c) {
    (void)s, (void)i, (void)c;
    siglongjmp(g_back, 1);
}

static void opens(int s, siginfo_t *i, void *c) {
    (void)s, (void)c;
    mprotect((void *)((uintptr_t)i->si_addr & ~(uintptr_t)4095), 4096, PROT_READ | PROT_WRITE);
}

static void returns(int s, siginfo_t *i, void *c) { (void)s, (void)i, (void)c; }

// like debuggerd from Android 8 on: writes the stack, goes back to the default and raises the signal again
static void dumps_and_resends(int s, siginfo_t *i, void *c) {
    (void)c;
    struct timespec t = {0, 50 * 1000 * 1000};
    nanosleep(&t, NULL);
    signal(s, SIG_DFL);
    syscall(__NR_rt_tgsigqueueinfo, getpid(), (int)syscall(__NR_gettid), s, i);
}

// like that of older Androids: goes back to the default, and the processor error happens again
static void dumps_and_returns(int s, siginfo_t *i, void *c) {
    (void)i, (void)c;
    signal(s, SIG_DFL);
}

static void before(void (*h)(int, siginfo_t *, void *), int flags) {
    struct sigaction a;
    memset(&a, 0, sizeof(a));
    a.sa_sigaction = h;
    a.sa_flags = SA_SIGINFO | SA_ONSTACK | flags;
    for (int i = 0; i < K_SIGNALS; i++) sigaction(k_signals[i], &a, NULL);
}

static volatile int *volatile g_null = NULL;
static void fault(void) { *g_null = 1; }

static void recover_by_jump(void) {
    if (sigsetjmp(g_back, g_save_mask) == 0) fault();
}

static void recover_by_mprotect(void) {
    g_page = mmap(NULL, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    *(volatile char *)g_page = 1;
}

static void *in_thread(void *f) {
    ((void (*)(void))f)();
    return NULL;
}

static void other_thread(void (*f)(void)) {
    pthread_t t;
    pthread_create(&t, NULL, in_thread, (void *)f);
    pthread_join(t, NULL);
}

// ── the cases ───────────────────────────────────────────────────────────

static void dies_null(void) { before(dumps_and_resends, 0); install(); fault(); }
static void dies_null_old(void) { before(dumps_and_returns, 0); install(); fault(); }
static void dies_default(void) { install(); fault(); }
static void dies_abort(void) { before(dumps_and_resends, 0); install(); abort(); }
static void dies_abort_caught(void) { before(returns, 0); install(); abort(); }
static void dies_killed(void) { before(dumps_and_resends, 0); install(); raise(SIGBUS); }

static void jump_lives(void) { before(jumps, 0); install(); for (int i = 0; i < 5; i++) recover_by_jump(); }
static void mprotect_lives(void) { before(opens, 0); install(); for (int i = 0; i < 5; i++) recover_by_mprotect(); }
static void raise_lives(void) { before(returns, 0); install(); raise(SIGTRAP); }

static void user_2(void) { scope("user-2"); }
static void rearm(void) { user_2(); before(dumps_and_resends, 0);
    struct sigaction ours; memset(&ours, 0, sizeof(ours)); ours.sa_sigaction = handler; ours.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER;
    for (int i = 0; i < K_SIGNALS; i++) sigaction(k_signals[i], &ours, &g_previous[i]); }
// after the scare, the signal becomes Android's: ours stays in front
static void jump_then_abort(void) { before(jumps, 0); install(); recover_by_jump(); rearm(); abort(); }
static void mprotect_then_abort(void) { before(opens, 0); install(); recover_by_mprotect(); rearm(); abort(); }
static void jump_in_thread_then_abort(void) { before(jumps, 0); install(); other_thread(recover_by_jump); rearm(); abort(); }
// whoever comes back without restoring the mask (sigsetjmp(..., 0) with SA_NODEFER)
static void jump_no_mask_then_abort(void) { g_save_mask = 0; before(jumps, SA_NODEFER); install(); recover_by_jump(); rearm(); abort(); }
static void jump_no_mask_then_java(void) { g_save_mask = 0; before(jumps, SA_NODEFER); install(); recover_by_jump(); user_2(); }

static void *hits_null(void *x) { (void)x; fault(); return NULL; }
static void two_threads(void) { before(dumps_and_resends, 0); install(); pthread_t a, b; pthread_create(&a, NULL, hits_null, NULL);
    pthread_create(&b, NULL, hits_null, NULL); pthread_join(a, NULL); pthread_join(b, NULL); }

// ── run and check ───────────────────────────────────────────────────────

static int records(char out[][4096], int max) {
    DIR *d = opendir(g_dir);
    int n = 0;
    for (struct dirent *e; (e = readdir(d)) && n < max;) {
        if (e->d_name[0] == '.') continue;
        char path[600];
        snprintf(path, sizeof(path), "%s/%s", g_dir, e->d_name);
        FILE *f = fopen(path, "r");
        size_t got = fread(out[n], 1, 4095, f);
        out[n][got] = 0;
        fclose(f);
        unlink(path);
        n++;
    }
    closedir(d);
    return n;
}

// signal 0: the process stays alive and no record is left
static void run(const char *name, void (*body)(void), int signal, const char *person) {
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        alarm(10);
        body();
        _exit(0);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    static char texts[8][4096];
    int n = records(texts, 8);
    char want[64], who[64];
    snprintf(want, sizeof(want), "\nsignal %d\n", signal);
    snprintf(who, sizeof(who), "\nscope %s\n", person ? person : "");
    int died = signal ? WIFSIGNALED(status) && WTERMSIG(status) == signal : WIFEXITED(status) && WEXITSTATUS(status) == 0;
    int ok = died && (signal ? n >= 1 : n == 0);
    for (int i = 0; i < n && signal; i++) {
        // more than one only when two threads crash together, and both are true
        if (!strstr(texts[i], want) || !strstr(texts[i], who) || !strstr(texts[i], "\nend\n")) ok = 0;
    }
    printf("  %s %s\n", ok ? "✓" : "✕", name);
    if (!ok) {
        g_failed++;
        printf("      status %s %d, records %d\n", WIFSIGNALED(status) ? "signal" : "exit", WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status), n);
        for (int i = 0; i < n; i++) printf("      %.60s… %s\n", texts[i], strstr(texts[i], "\nscope ") ? "" : "no scope");
    }
}

int main(void) {
    snprintf(g_dir, sizeof(g_dir), "/tmp/fita-ndk-XXXXXX");
    if (!mkdtemp(g_dir)) return 1;
    run("null access, with today's Android handler", dies_null, SIGSEGV, "user-1");
    run("null access, with the old Android handler", dies_null_old, SIGSEGV, "user-1");
    run("null access, with nobody before", dies_default, SIGSEGV, "user-1");
    run("abort", dies_abort, SIGABRT, "user-1");
    run("an abort someone catches and returns from: the app closes anyway", dies_abort_caught, SIGABRT, "user-1");
    run("a signal sent by someone else", dies_killed, SIGBUS, "user-1");
    run("two threads crash together", two_threads, SIGSEGV, "user-1");
    run("whoever had the signal leaves through siglongjmp: nothing is left", jump_lives, 0, NULL);
    run("whoever had the signal opens the page with mprotect: nothing is left", mprotect_lives, 0, NULL);
    run("a raise someone catches: nothing is left", raise_lives, 0, NULL);
    run("siglongjmp, and then user 2's abort", jump_then_abort, SIGABRT, "user-2");
    run("mprotect, and then user 2's abort", mprotect_then_abort, SIGABRT, "user-2");
    run("siglongjmp in another thread, and then user 2's abort", jump_in_thread_then_abort, SIGABRT, "user-2");
    run("siglongjmp without restoring the mask, and then user 2's abort", jump_no_mask_then_abort, SIGABRT, "user-2");
    run("siglongjmp without restoring the mask, and the thread calls the SDK", jump_no_mask_then_java, 0, NULL);
    rmdir(g_dir);
    printf(g_failed ? "%d failed.\n" : "the signal handler passed.\n", g_failed);
    return g_failed ? 1 : 0;
}
