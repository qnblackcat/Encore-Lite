#include "direct.h"
#include "fs.h"
#include "log.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/loader.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern int mremap_encrypted(void *addr, size_t len, uint32_t cryptid, uint32_t cputype, uint32_t cpusubtype);

enum { CHUNK = 1 << 20, PAGE = 0x4000 };

typedef struct {
    struct mach_header_64 header;
    uint32_t cryptoff, cryptsize, cryptid;
    off_t    cryptid_at;
    uint32_t signature, signature_size;
} program_t;

// 1: a thin arm64 program that is encrypted. Anything else is left to the launches.
static int read_program(int fd, program_t *p) {
    memset(p, 0, sizeof(*p));
    if (pread(fd, &p->header, sizeof(p->header), 0) != (ssize_t)sizeof(p->header)) return 0;
    if (p->header.magic != MH_MAGIC_64 || p->header.cputype != CPU_TYPE_ARM64 || p->header.sizeofcmds > (16u << 20)) return 0;
    char *commands = malloc(p->header.sizeofcmds + 1);
    if (!commands) return 0;
    if (pread(fd, commands, p->header.sizeofcmds, sizeof(p->header)) == (ssize_t)p->header.sizeofcmds) {
        uint32_t at = 0;
        for (uint32_t i = 0; i < p->header.ncmds && at + sizeof(struct load_command) <= p->header.sizeofcmds; i++) {
            const struct load_command *lc = (const void *)(commands + at);
            if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > p->header.sizeofcmds - at) break;
            if (lc->cmd == LC_ENCRYPTION_INFO_64 && lc->cmdsize >= sizeof(struct encryption_info_command_64)) {
                const struct encryption_info_command_64 *e = (const void *)lc;
                p->cryptoff = e->cryptoff; p->cryptsize = e->cryptsize; p->cryptid = e->cryptid;
                p->cryptid_at = (off_t)(sizeof(p->header) + at + offsetof(struct encryption_info_command_64, cryptid));
            } else if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof(struct linkedit_data_command)) {
                const struct linkedit_data_command *s = (const void *)lc;
                p->signature = s->dataoff; p->signature_size = s->datasize;
            }
            at += lc->cmdsize;
        }
    }
    free(commands);
    return p->cryptid != 0 && p->cryptsize != 0 && p->signature != 0;
}

static int copy_range(int in, int out, char *buffer, off_t from, off_t to) {
    if (lseek(in, from, SEEK_SET) != from) return -1;
    while (from < to) {
        size_t want = to - from < CHUNK ? (size_t)(to - from) : CHUNK;
        ssize_t n = read(in, buffer, want);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || fs_write_all(out, buffer, (size_t)n) != 0) return -1;
        from += n;
    }
    return 0;
}

// Runs in a process of its own: a page the kernel cannot decrypt ends it. The exit code says how far it came.
enum { OK, FAIL_LAYOUT, FAIL_OPEN, FAIL_SIGNATURE, FAIL_MAP, FAIL_REMAP, FAIL_WRITE, FAIL_SAME };
static const char *const kReasons[] = {"ok", "layout", "open", "signature", "map", "remap", "write", "still_encrypted"};

static int decrypt_program(const char *src, const char *dst, const char *part, volatile int *error) {
    int in = open(src, O_RDONLY);
    struct stat st;
    program_t p;
    if (in < 0 || fstat(in, &st) != 0 || !read_program(in, &p)) return FAIL_OPEN;
    if ((p.cryptoff & (PAGE - 1)) || (off_t)p.cryptoff + p.cryptsize > st.st_size) return FAIL_LAYOUT;

    fsignatures_t signature = { .fs_file_start = 0, .fs_blob_start = (void *)(uintptr_t)p.signature, .fs_blob_size = p.signature_size };
    if (fcntl(in, F_ADDFILESIGS_RETURN, &signature) == -1) { *error = errno; return FAIL_SIGNATURE; }
    char *plain = mmap(NULL, p.cryptsize, PROT_READ | PROT_EXEC, MAP_PRIVATE, in, p.cryptoff);
    if (plain == MAP_FAILED) {
        // Refused on some phones with RootHide (issue 9). The kernel wants the pages executable, but not from the start.
        *error = errno;
        plain = mmap(NULL, p.cryptsize, PROT_READ, MAP_PRIVATE, in, p.cryptoff);
        if (plain == MAP_FAILED || mprotect(plain, p.cryptsize, PROT_READ | PROT_EXEC) != 0) return FAIL_MAP;
    }
    if (mremap_encrypted(plain, p.cryptsize, p.cryptid, (uint32_t)p.header.cputype, (uint32_t)p.header.cpusubtype) != 0) { *error = errno; return FAIL_REMAP; }

    char *buffer = malloc(CHUNK);
    int out = open(part, O_CREAT | O_TRUNC | O_WRONLY, 0755);
    if (!buffer || out < 0 || copy_range(in, out, buffer, 0, p.cryptoff) != 0) return FAIL_WRITE;
    int changed = 0;
    for (size_t at = 0; at < p.cryptsize; ) {
        size_t n = p.cryptsize - at < CHUNK ? p.cryptsize - at : CHUNK;
        if (!changed) {         // what comes out must not be what is in the file
            if (pread(in, buffer, n, (off_t)(p.cryptoff + at)) != (ssize_t)n) return FAIL_WRITE;
            changed = memcmp(buffer, plain + at, n) != 0;
        }
        if (fs_write_all(out, plain + at, n) != 0) return FAIL_WRITE;
        at += n;
    }
    if (!changed) return FAIL_SAME;
    if (copy_range(in, out, buffer, (off_t)p.cryptoff + p.cryptsize, st.st_size) != 0) return FAIL_WRITE;
    const uint32_t zero = 0;
    if (pwrite(out, &zero, sizeof(zero), p.cryptid_at) != (ssize_t)sizeof(zero) || close(out) != 0) return FAIL_WRITE;
    return rename(part, dst) == 0 ? OK : FAIL_WRITE;        // the copy is a hard link to the installed app: never write into it
}

static int needs_work(const char *path) {
    program_t p;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    int found = read_program(fd, &p);
    close(fd);
    return found;
}

static int one(const char *src, const char *dst) {
    char part[4096];
    if (!needs_work(dst) || (size_t)snprintf(part, sizeof(part), "%s.plain", dst) >= sizeof(part)) return 0;
    volatile int *error = mmap(NULL, PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);      // what the child was told, for the log
    if (error == MAP_FAILED) return 0;
    pid_t pid = fork();
    if (pid < 0) { munmap((void *)error, PAGE); return 0; }
    if (pid == 0) {
        alarm(60);              // the system's decryption service may not answer
        _exit(decrypt_program(src, dst, part, error));
    }
    int status = 0;
    pid_t w;
    do { w = waitpid(pid, &status, 0); } while (w < 0 && errno == EINTR);
    int done = w == pid && WIFEXITED(status) && WEXITSTATUS(status) == OK;
    if (!done) unlink(part);
    attrs_t a; attrs_init(&a);
    attrs_str(&a, "name", strrchr(dst, '/') + 1);
    attrs_str(&a, "source", "direct");
    if (done) emit(LOG_INFO, "image.done", &a, "decrypted %s without a launch", strrchr(dst, '/') + 1);
    else {
        int code = WIFEXITED(status) ? WEXITSTATUS(status) : 0;
        attrs_str(&a, "reason", WIFSIGNALED(status) ? "signal" : code < (int)(sizeof(kReasons) / sizeof(*kReasons)) ? kReasons[code] : "unknown");
        attrs_int(&a, "signal", WIFSIGNALED(status) ? WTERMSIG(status) : 0);
        attrs_int(&a, "errno", *error);
        emit(LOG_WARN, "image.failed", &a, "cannot decrypt %s without a launch", strrchr(dst, '/') + 1);
    }
    munmap((void *)error, PAGE);
    return done;
}

int decrypt_direct(const char *src, const char *dst) {
    DIR *d = opendir(src);
    if (!d) return 0;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        // SC_Info holds the keys. A Watch app's programs are for another processor.
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || !strcmp(e->d_name, "SC_Info") || !strcmp(e->d_name, "Watch")) continue;
        char s[4096], t[4096];
        if ((size_t)snprintf(s, sizeof(s), "%s/%s", src, e->d_name) >= sizeof(s)) continue;
        if ((size_t)snprintf(t, sizeof(t), "%s/%s", dst, e->d_name) >= sizeof(t)) continue;
        struct stat st;
        if (lstat(s, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) n += decrypt_direct(s, t);
        else if (S_ISREG(st.st_mode) && st.st_size > PAGE) n += one(s, t);
    }
    closedir(d);
    return n;
}
