// The test app's native code: each case closes the app in a different way (e2e/android.sh native and symbols).
#include <jni.h>
#include <setjmp.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <ucontext.h>
#include <unistd.h>

#define KEEP __attribute__((noinline, used))

static volatile int g_total;
static int *volatile g_nothing = NULL;
static void (*volatile g_nowhere)(void) = NULL;

// it calls nobody: its caller is only in the register
KEEP static void add_installment(int amount) { *g_nothing = amount; }

KEEP static void approve(int amount) {
    g_total += amount;
    *g_nothing = g_total;
    g_total++;
}

KEEP static void charge_card(int amount) {
    approve(amount + 1);
    g_total++;
}

KEEP static void charge_in_installments(int amount) {
    add_installment(amount);
    g_total++;
}

KEEP static void give_up(void) {
    abort();
}

KEEP static void call_nobody(void) {
    g_nowhere();
    g_total++;
}

KEEP static int sink(int n) {
    volatile char stack[1024];
    memset((void *)stack, n, sizeof(stack));
    return sink(n + 1) + stack[n % 1024];
}

// ── code that fixes its own error, as a runtime does with null access ──

extern char after_fix[] __attribute__((visibility("hidden")));

static void fixes(int signal, siginfo_t *info, void *context) {
    (void)signal;
    (void)info;
    ucontext_t *uc = (ucontext_t *)context;
#if defined(__x86_64__)
    uc->uc_mcontext.gregs[REG_RIP] = (greg_t)(uintptr_t)after_fix;
#elif defined(__aarch64__)
    uc->uc_mcontext.pc = (uintptr_t)after_fix;
#endif
}

KEEP static void fixed_error(void) {
#if defined(__x86_64__)
    __asm__ volatile("xorq %%rax, %%rax\nmovq $0, (%%rax)\n.hidden after_fix\n.globl after_fix\nafter_fix:\n" ::: "rax", "memory");
#elif defined(__aarch64__)
    __asm__ volatile("mov x9, #0\nstr xzr, [x9]\n.hidden after_fix\n.globl after_fix\nafter_fix:\n" ::: "x9", "memory");
#endif
}

static sigjmp_buf g_back;

static void skips(int signal, siginfo_t *info, void *context) {
    (void)signal;
    (void)info;
    (void)context;
    siglongjmp(g_back, 1);
}

static void opens(int signal, siginfo_t *info, void *context) {
    (void)signal;
    (void)context;
    uintptr_t page = (uintptr_t)sysconf(_SC_PAGESIZE);
    mprotect((void *)((uintptr_t)info->si_addr & ~(page - 1)), page, PROT_READ | PROT_WRITE);
}

KEEP static void skipped_error(void) {
    if (sigsetjmp(g_back, 1) == 0) *g_nothing = 1;
}

KEEP static void opened_error(void) {
    volatile char *page = mmap(NULL, (size_t)sysconf(_SC_PAGESIZE), PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    *page = 1;
}

JNIEXPORT void JNICALL Java_com_shop_checkout_Native_prepare(JNIEnv *env, jclass type, jstring how) {
    (void)type;
    const char *name = (*env)->GetStringUTFChars(env, how, NULL);
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_sigaction = strcmp(name, "skipped") == 0 ? skips : strcmp(name, "open") == 0 ? opens : fixes;
    (*env)->ReleaseStringUTFChars(env, how, name);
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &action, NULL);
}

JNIEXPORT void JNICALL Java_com_shop_checkout_Native_charge(JNIEnv *env, jclass type, jstring how) {
    (void)type;
    const char *name = (*env)->GetStringUTFChars(env, how, NULL);
    if (strcmp(name, "null") == 0) charge_card(129);
    else if (strcmp(name, "leaf") == 0) charge_in_installments(129);
    else if (strcmp(name, "abort") == 0) give_up();
    else if (strcmp(name, "pointer") == 0) call_nobody();
    else if (strcmp(name, "overflow") == 0) g_total = sink(1);
    else if (strcmp(name, "fixed") == 0) fixed_error();
    else if (strcmp(name, "skipped") == 0) skipped_error();
    else if (strcmp(name, "open") == 0) opened_error();
    (*env)->ReleaseStringUTFChars(env, how, name);
}
