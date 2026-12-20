// The record of a crash: who the thread is, its stack and the files the code came from, written to a file
// from inside the signal itself. What decides whether something is a crash is crash.c.
//
// Nothing here allocates memory: it is already reserved. Only one thread records at a time (crash.c's g_writing).
//
// The stack follows the chain of frames: the frame pointer, which the NDK keeps by default on ARM (the one in
// phones), and on x86 (the emulator and the Chromebook) only with -fno-omit-frame-pointer.
//
// The format of the record, read by CrashFile.java:
//
//   fita-crash 1
//   signal 11            the signal number
//   code 1               the si_code
//   addr 0x0             the address that failed
//   time 1797000000.123
//   thread name
//   scope {...}          who the user is, the variants and the version, in JSON
//   frame 0x...          from newest to oldest
//   image 0x<start> 0x<size> <build id> <name> <path>
//   end
#define _GNU_SOURCE
#include "record.h"

#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/prctl.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

#define K_FRAMES 128
#define K_IMAGES 64
#define K_SCOPE (32 * 1024)

typedef struct {
    uintptr_t base;
    char path[K_PATH];
} image_t;

static int g_pipe[2] = {-1, -1};

// the scope has two places: Java writes to the one the signal is not reading, and swaps them
static char g_scope[2][K_SCOPE];
static size_t g_scope_len[2];
static atomic_int g_scope_at = 0;

// the signal's memory, reserved: the alternate stack is small
static uintptr_t g_frames[K_FRAMES];
static int g_frame_image[K_FRAMES];  // -1 outside code; -2 code without a file (the JIT)
static image_t g_images[K_IMAGES];
static image_t g_current;
static char g_line[1024];
static char g_buffer[4096];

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

static void put(int fd, const char *s) { put_bytes(fd, s, strlen(s)); }

static void put_dec(int fd, long long value, int width) {
    char buf[24];
    int i = (int)sizeof(buf);
    unsigned long long u = value < 0 ? (unsigned long long)(-(value + 1)) + 1 : (unsigned long long)value;
    do {
        buf[--i] = (char)('0' + (u % 10));
        u /= 10;
        width--;
    } while ((u != 0 || width > 0) && i > 1);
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

// ── reading memory without crashing ─────────────────────────────────────

// The write copies from the address through the kernel, which answers EFAULT when it does not exist. What goes
// into the pipe comes out right after; up to 512 bytes at a time, and only whoever is recording uses it.
static int peek(uintptr_t address, void *out, size_t n) {
    if (address == 0 || n > 512 || address + n < address) return 0;
    ssize_t w;
    do {
        w = write(g_pipe[1], (const void *)address, n);
    } while (w < 0 && errno == EINTR);
    if (w <= 0) return 0;
    size_t got = 0;
    while (got < (size_t)w) {
        ssize_t r = read(g_pipe[0], (char *)out + got, (size_t)w - got);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return 0;
        got += (size_t)r;
    }
    return got == n;
}

// ── the registers ───────────────────────────────────────────────────────

regs_t registers(const void *context) {
    const ucontext_t *uc = (const ucontext_t *)context;
    regs_t r = {0, 0, 0, 0};
#if defined(__aarch64__)
    r.pc = (uintptr_t)uc->uc_mcontext.pc;
    r.fp = (uintptr_t)uc->uc_mcontext.regs[29];
    r.lr = (uintptr_t)uc->uc_mcontext.regs[30];
    r.sp = (uintptr_t)uc->uc_mcontext.sp;
#elif defined(__arm__)
    r.pc = uc->uc_mcontext.arm_pc;
    // on Thumb, the frame pointer is r7; on ARM, r11
    r.fp = (uc->uc_mcontext.arm_cpsr & 0x20) ? uc->uc_mcontext.arm_r7 : uc->uc_mcontext.arm_fp;
    r.lr = uc->uc_mcontext.arm_lr;
    r.sp = uc->uc_mcontext.arm_sp;
#elif defined(__x86_64__)
    r.pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
    r.fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
    r.sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__i386__)
    r.pc = (uintptr_t)uc->uc_mcontext.gregs[REG_EIP];
    r.fp = (uintptr_t)uc->uc_mcontext.gregs[REG_EBP];
    r.sp = (uintptr_t)uc->uc_mcontext.gregs[REG_ESP];
#endif
    return r;
}

// The return address without the processor's signature (the PAC of 64-bit ARM) and without the Thumb bit.
static uintptr_t plain(uintptr_t address) {
#if defined(__aarch64__)
    register uintptr_t x30 __asm__("x30") = address;
    __asm__("hint #7" : "+r"(x30));  // xpaclri: on a processor without PAC, it does nothing
    return x30;
#elif defined(__arm__)
    return address & ~(uintptr_t)1;
#else
    return address;
#endif
}

// ── the loaded files ────────────────────────────────────────────────────

static int hex_value(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

static uintptr_t read_hex(const char **at) {
    uintptr_t v = 0;
    int d;
    while ((d = hex_value(**at)) >= 0) {
        v = (v << 4) | (uintptr_t)d;
        (*at)++;
    }
    return v;
}

static int keep_current(int *images) {
    for (int i = 0; i < *images; i++) {
        if (g_images[i].base == g_current.base) return i;
    }
    if (*images == K_IMAGES) return -2;
    g_images[*images] = g_current;
    return (*images)++;
}

// A line of /proc/self/maps: "start-end rwxp offset device inode   path".
static void map_line(char *line, int frames, int *images) {
    const char *at = line;
    uintptr_t start = read_hex(&at);
    if (*at++ != '-') return;
    uintptr_t end = read_hex(&at);
    if (*at++ != ' ' || strlen(at) < 4) return;
    int readable = at[0] == 'r', executable = at[2] == 'x';
    for (int spaces = 0; *at && spaces < 4; at++) {
        if (*at == ' ') spaces++;
    }
    while (*at == ' ') at++;

    // a stretch without a file in the middle of a library (the .bss, the "[page size compat]" of Android 16 and
    // later) does not end it: what ends it is the next file
    if (*at == '/') {
        char magic[4];
        if (readable && peek(start, magic, 4) && memcmp(magic, ELFMAG, 4) == 0) {
            // a library starts here; the one Android reads from inside the APK also has its own start
            g_current.base = start;
            strlcpy(g_current.path, at, sizeof(g_current.path));
        } else if (g_current.base && strncmp(g_current.path, at, sizeof(g_current.path) - 1) != 0) {
            g_current.base = 0;
        }
    }
    if (!executable) return;
    for (int i = 0; i < frames; i++) {
        if (g_frames[i] < start || g_frames[i] >= end) continue;
        g_frame_image[i] = *at == '/' && g_current.base ? keep_current(images) : -2;
    }
}

static int find_images(int frames) {
    int images = 0;
    for (int i = 0; i < frames; i++) g_frame_image[i] = -1;
    g_current.base = 0;
    int fd = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    size_t length = 0;
    for (;;) {
        ssize_t n = read(fd, g_buffer, sizeof(g_buffer));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        for (ssize_t i = 0; i < n; i++) {
            if (g_buffer[i] == '\n') {
                g_line[length] = 0;
                map_line(g_line, frames, &images);
                length = 0;
            } else if (length < sizeof(g_line) - 1) {
                g_line[length++] = g_buffer[i];
            }
        }
    }
    close(fd);
    return images;
}

typedef struct {
    uintptr_t bias;
    uintptr_t size;
    uintptr_t functions;  // the function table (.eh_frame_hdr, or .ARM.exidx)
    uintptr_t functions_size;
    uintptr_t dynamic;
    uintptr_t dynamic_size;
    uintptr_t notes[4];
    uintptr_t notes_size[4];
    int note_count;
} elf_t;

static int read_elf(uintptr_t base, elf_t *out) {
    memset(out, 0, sizeof(*out));
    ElfW(Ehdr) header;
    if (!peek(base, &header, sizeof(header)) || memcmp(header.e_ident, ELFMAG, SELFMAG) != 0) return 0;
    uintptr_t low = UINTPTR_MAX, high = 0;
    uintptr_t functions = 0, dynamic = 0;
    uintptr_t notes[4];
    for (int i = 0; i < header.e_phnum && i < 64; i++) {
        ElfW(Phdr) p;
        if (!peek(base + header.e_phoff + (uintptr_t)i * sizeof(p), &p, sizeof(p))) return 0;
        if (p.p_type == PT_LOAD) {
            if (p.p_vaddr < low) low = p.p_vaddr;
            if (p.p_vaddr + p.p_memsz > high) high = p.p_vaddr + p.p_memsz;
        } else if (p.p_type == PT_DYNAMIC) {
            dynamic = p.p_vaddr;
            out->dynamic_size = p.p_memsz;
        } else if (p.p_type == PT_NOTE && out->note_count < 4) {
            notes[out->note_count] = p.p_vaddr;
            out->notes_size[out->note_count++] = p.p_memsz;
#if defined(__arm__)
        } else if (p.p_type == PT_ARM_EXIDX) {
#else
        } else if (p.p_type == PT_GNU_EH_FRAME) {
#endif
            functions = p.p_vaddr;
            out->functions_size = p.p_memsz;
        }
    }
    if (high == 0) return 0;
    low &= ~(uintptr_t)0xfff;
    out->bias = base - low;
    out->size = high - low;
    if (functions) out->functions = out->bias + functions;
    if (dynamic) out->dynamic = out->bias + dynamic;
    for (int i = 0; i < out->note_count; i++) out->notes[i] = out->bias + notes[i];
    return 1;
}

static void put_build_id(int fd, const elf_t *elf) {
    for (int i = 0; i < elf->note_count; i++) {
        uintptr_t at = elf->notes[i], end = at + elf->notes_size[i];
        for (int guard = 0; guard < 32 && at + 12 <= end; guard++) {
            uint32_t note[3];
            if (!peek(at, note, sizeof(note))) break;
            uintptr_t name = at + 12, data = name + ((note[0] + 3u) & ~3u);
            char owner[4];
            uint8_t id[64];
            if (note[2] == NT_GNU_BUILD_ID && note[0] == 4 && note[1] > 0 && note[1] <= sizeof(id) && peek(name, owner, 4) &&
                memcmp(owner, "GNU", 4) == 0 && peek(data, id, note[1])) {
                char hex[128];
                for (uint32_t k = 0; k < note[1]; k++) {
                    hex[2 * k] = "0123456789abcdef"[id[k] >> 4];
                    hex[2 * k + 1] = "0123456789abcdef"[id[k] & 15];
                }
                put_bytes(fd, hex, 2 * note[1]);
                return;
            }
            at = data + ((note[1] + 3u) & ~3u);
        }
    }
    put(fd, "-");
}

// The name the library gives itself (DT_SONAME): the one that lives inside the APK has no other.
static void put_name(int fd, const elf_t *elf) {
    uintptr_t strings = 0, name = 0;
    int named = 0;
    for (uintptr_t i = 0; i < 128 && (i + 1) * sizeof(ElfW(Dyn)) <= elf->dynamic_size; i++) {
        ElfW(Dyn) d;
        if (!elf->dynamic || !peek(elf->dynamic + i * sizeof(d), &d, sizeof(d)) || d.d_tag == DT_NULL) break;
        if (d.d_tag == DT_STRTAB) strings = d.d_un.d_ptr;
        if (d.d_tag == DT_SONAME) {
            name = d.d_un.d_val;
            named = 1;
        }
    }
    char text[128];
    size_t n = 0;
    if (strings && named) {
        while (n < sizeof(text) && peek(elf->bias + strings + name + n, &text[n], 1) && text[n] > ' ' && text[n] < 127) n++;
    }
    if (n == 0) put(fd, "-");
    else put_bytes(fd, text, n);
}

#if defined(__aarch64__) || defined(__arm__)
// Where the address's function starts, by the table the binary itself carries for exceptions; 0 if it cannot be told.
static uintptr_t function_of(uintptr_t address, int image) {
    elf_t elf;
    if (image < 0 || !read_elf(g_images[image].base, &elf) || !elf.functions) return 0;
#if defined(__arm__)
    uintptr_t table = elf.functions;
    size_t count = elf.functions_size / 8;
#else
    uint8_t head[4];
    uint32_t n;
    // the form lld writes: the count in udata4 and the table in sdata4, relative to the header
    if (!peek(elf.functions, head, 4) || head[0] != 1 || head[2] != 0x03 || head[3] != 0x3b || !peek(elf.functions + 8, &n, 4)) return 0;
    uintptr_t table = elf.functions + 12;
    size_t count = n;
#endif
    uintptr_t found = 0;
    size_t low = 0, high = count;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        uintptr_t entry = table + middle * 8, start;
        int32_t offset;
        if (!peek(entry, &offset, 4)) return 0;
#if defined(__arm__)
        start = entry + (uintptr_t)((int32_t)((uint32_t)offset << 1) >> 1);
#else
        start = elf.functions + (uintptr_t)(intptr_t)offset;
#endif
        if (start <= address) {
            found = start;
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return found;
}
#endif

// ── the record ──────────────────────────────────────────────────────────

static void put_frame(int fd, uintptr_t address) {
    put(fd, "frame ");
    put_hex(fd, address);
    put(fd, "\n");
}

// g_frames[0] is where it stopped; g_frames[1], the caller according to the register (or the top of the stack);
// from 2 on, the chain of frames.
static void put_stack(int fd, regs_t r) {
    int n = 2;
    g_frames[0] = plain(r.pc);
    g_frames[1] = plain(r.lr);
#if defined(__x86_64__) || defined(__i386__)
    uintptr_t top = 0;
    if (peek(r.sp, &top, sizeof(top))) g_frames[1] = top;
#endif
    uintptr_t fp = r.fp;
    while (n < K_FRAMES && fp != 0 && (fp & (sizeof(uintptr_t) - 1)) == 0) {
        uintptr_t record[2];
        if (!peek(fp, record, sizeof(record)) || record[1] == 0) break;
        g_frames[n++] = plain(record[1]);
        if (record[0] <= fp) break;
        fp = record[0];
    }
    int images = find_images(n);
    put_frame(fd, g_frames[0]);

    // A function that does not call another does not keep the frame: its caller is only in the register. But
    // the register may also hold the return of a call that has already ended, and then it points inside the
    // function itself.
    int caller = 0;
    if (g_frame_image[1] >= 0 && (n == 2 || g_frames[1] != g_frames[2])) {
        if (g_frame_image[0] == -1) {
            caller = 1;  // it called a pointer that is not code
        }
#if defined(__aarch64__) || defined(__arm__)
        else {
            uintptr_t mine = function_of(g_frames[0], g_frame_image[0]);
            caller = mine != 0 && mine != function_of(g_frames[1] - 1, g_frame_image[1]);
        }
#endif
    }
    if (caller) put_frame(fd, g_frames[1]);
    for (int i = 2; i < n; i++) {
        if (g_frame_image[i] < 0) break;  // from there on it is Java, or the chain ended
        put_frame(fd, g_frames[i]);
    }
    for (int i = 0; i < images; i++) {
        elf_t elf;
        if (!read_elf(g_images[i].base, &elf)) continue;
        put(fd, "image ");
        put_hex(fd, g_images[i].base);
        put(fd, " ");
        put_hex(fd, elf.size);
        put(fd, " ");
        put_build_id(fd, &elf);
        put(fd, " ");
        put_name(fd, &elf);
        put(fd, " ");
        put(fd, g_images[i].path);
        put(fd, "\n");
    }
}

void record_crash(const char *path, int signal, const siginfo_t *info, const void *context) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return;
    put(fd, "fita-crash 1\nsignal ");
    put_dec(fd, signal, 1);
    put(fd, "\ncode ");
    put_dec(fd, info->si_code, 1);
    put(fd, "\naddr ");
    // only a processor error has an address; on abort, the field is the process that sent the signal
    put_hex(fd, info->si_code > 0 ? (uintptr_t)info->si_addr : 0);
    struct timespec now = {0, 0};
    clock_gettime(CLOCK_REALTIME, &now);
    put(fd, "\ntime ");
    put_dec(fd, (long long)now.tv_sec, 1);
    put(fd, ".");
    put_dec(fd, now.tv_nsec / 1000000, 3);
    char name[17] = {0};
    prctl(PR_GET_NAME, name, 0, 0, 0);
    for (char *c = name; *c; c++) {
        if (*c == '\n') *c = ' ';
    }
    put(fd, "\nthread ");
    put(fd, name);
    int scope = atomic_load(&g_scope_at);
    put(fd, "\nscope ");
    put_bytes(fd, g_scope[scope], g_scope_len[scope]);
    put(fd, "\n");
    put_stack(fd, registers(context));
    put(fd, "end\n");
    close(fd);
}

// ── outside the signal ──────────────────────────────────────────────────

int record_prepare(void) { return g_pipe[0] >= 0 || pipe2(g_pipe, O_CLOEXEC | O_NONBLOCK) == 0; }

char *record_scope_draft(size_t length) { return length <= K_SCOPE ? g_scope[1 - atomic_load(&g_scope_at)] : NULL; }

void record_scope_use(size_t length) {
    int next = 1 - atomic_load(&g_scope_at);
    g_scope_len[next] = length;
    atomic_store(&g_scope_at, next);
}
