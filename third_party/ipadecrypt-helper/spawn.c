#include "spawn.h"
#include "exc.h"
#include "fs.h"
#include "log.h"
#include "mach_compat.h"
#include "target.h"

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/arm/thread_status.h>
#include <signal.h>
#include <spawn.h>
#include <stddef.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// ----- SBS launch via dlopen ------------------------------------------------

typedef const void *cf_string_t;
typedef const void *cf_type_t;
static cf_string_t (*CFStringCreateWithCString_)(void *, const char *, unsigned) = NULL;
static void (*CFRelease_)(cf_type_t) = NULL;
static int (*SBSLaunch_)(cf_string_t, unsigned char) = NULL;

static int load_sbs(void) {
    static int tried = 0;
    if (tried) return SBSLaunch_ ? 0 : -1;
    tried = 1;
    void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW);
    void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    if (!cf || !sbs) {
        dbg("SBS unavailable (cf=%p sbs=%p)", cf, sbs);
        return -1;
    }
    CFStringCreateWithCString_ = dlsym(cf, "CFStringCreateWithCString");
    CFRelease_                 = dlsym(cf, "CFRelease");
    SBSLaunch_                 = dlsym(sbs, "SBSLaunchApplicationWithIdentifier");
    if (!CFStringCreateWithCString_ || !CFRelease_ || !SBSLaunch_) {
        wrn("SBS missing symbols");
        return -1;
    }
    return 0;
}

static pid_t find_pid_by_path(const char *exec_path, int ms_budget) {
    for (int slept = 0; slept < ms_budget; slept += 50) {
        int n = proc_listallpids(NULL, 0);
        if (n <= 0) { usleep(50 * 1000); continue; }
        pid_t *buf = malloc(n * sizeof(pid_t));
        if (!buf) return 0;
        int got = proc_listallpids(buf, n * sizeof(pid_t)) / sizeof(pid_t);
        for (int i = 0; i < got; i++) {
            char p[4096];
            if (proc_pidpath(buf[i], p, sizeof(p)) > 0 && fs_path_equiv(p, exec_path)) {
                pid_t pid = buf[i];
                free(buf);
                return pid;
            }
        }
        free(buf);
        usleep(50 * 1000);
    }
    return 0;
}

// SBSLaunchApplicationWithIdentifier on a thread of its own, so that the new process is seen while SpringBoard still starts it.
// Not every jailbreak keeps a suspended launch suspended (RootHide on A16): there the app runs, misses a library iOS 16 lacks and
// is gone after 45 ms.
typedef struct { cf_string_t bundle_id; _Atomic int rc, done; } launch_t;

static void *launch_main(void *context) {
    launch_t *l = context;
    l->rc = SBSLaunch_(l->bundle_id, 1);
    l->done = 1;
    return NULL;
}

static int list_pids(pid_t *pids, int capacity) {
    int n = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    return n < 0 ? 0 : n > capacity ? capacity : n;
}

// The process of `exec_path` that was not among `before`, as soon as it exists. 0 when the launch failed or shows nothing in time.
static pid_t catch_launch(launch_t *l, const char *exec_path, const pid_t *before, int count) {
    enum { CAPACITY = 8192 };
    pid_t *now = malloc(CAPACITY * sizeof(pid_t)), found = 0;
    // SpringBoard may answer before the process exists, on a busy phone long before. The whole wait is bounded in case it never does.
    time_t answered = 0;
    for (int round = 0; now && !found && round < 60000 && (!answered || time(NULL) - answered < 5); round++) {
        if (l->done) { if (l->rc != 0) break; if (!answered) answered = time(NULL); }
        int n = list_pids(now, CAPACITY);
        for (int i = n - 1; i >= 0 && !found; i--) {
            int old = 0;
            for (int k = 0; k < count && !old; k++) old = before[k] == now[i];
            char p[4096];
            if (!old && proc_pidpath(now[i], p, sizeof(p)) > 0 && fs_path_equiv(p, exec_path)) found = now[i];
        }
        if (!found) usleep(300);
    }
    free(now);
    return found;
}

extern int csops(pid_t, unsigned int, void *, size_t);

static void emit_csflags(pid_t pid) {
    uint32_t csflags = 0;
    if (csops(pid, 0, &csflags, sizeof(csflags)) != 0) {
        attrs_t a; attrs_init(&a);
        attrs_int(&a, "pid", pid);
        attrs_int(&a, "err", errno);
        emit(LOG_DEBUG, "target.csflags", &a, NULL);
        return;
    }
    uint8_t cdh[20] = {0};
    csops(pid, 5, cdh, sizeof(cdh));
    char cdh_hex[41];
    for (int i = 0; i < 20; i++) snprintf(cdh_hex + i * 2, 3, "%02x", cdh[i]);
    attrs_t a; attrs_init(&a);
    attrs_int(&a, "pid", pid);
    attrs_hex(&a, "csflags", csflags);
    attrs_int(&a, "platform", !!(csflags & 0x04000000u));
    attrs_str(&a, "cdhash", cdh_hex);
    emit(LOG_DEBUG, "target.csflags", &a, NULL);
}

// On iOS 17 a debugger attach leaves CS_DEBUGGED unset. RootHide's jailbreak service sets it on request, through its tool jbctl,
// which is in the folder of the jailbreak this helper was installed to.
static void ask_jailbreak_to_mark(pid_t pid) {
    char own[4096], path[4096], number[16];
    if (proc_pidpath(getpid(), own, sizeof(own)) <= 0) return;
    char *root = strstr(own, "/.jbroot-"), *end = root ? strchr(root + 1, '/') : NULL;
    if (!end) return;
    *end = '\0';                // its /var is elsewhere, under the same name
    snprintf(path, sizeof(path), "/var/containers/Bundle/Application%s/basebin/jbctl", root);
    snprintf(number, sizeof(number), "%d", pid);
    char *argv[] = { path, "proc_set_debugged", number, NULL };
    pid_t child; int status = 0, e = posix_spawn(&child, path, NULL, NULL, argv, environ);
    if (e) { dbg("cannot run %s: %s", path, strerror(e)); return; }
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    dbg("jbctl proc_set_debugged %d: status 0x%x", pid, status);
}

// Flip CS_DEBUGGED on an SBS-launched target via a debugger attach, so the
// cross-task writes dyld_patch makes to the target's (signed) dyld __TEXT
// pages don't trip code-signing enforcement when dyld later executes them.
//
// On strict-CS jailbreaks (checkm8 / rootless iOS 15.x) SBS apps run with
// CS_HARD|CS_KILL and no CS_DEBUGGED. target_patch_bytes does
// mprotect(RW|COPY)+write, which COW-forks an UNSIGNED copy of the page;
// the moment dyld executes any instruction on that page (e.g.
// mremap_encrypted during normal dependent loading) the kernel kills the
// process: SIGKILL CODESIGNING, "(Instruction Abort) Permission fault".
//
// PT_ATTACHEXC runs cs_allow_invalid() in the kernel: sets CS_DEBUGGED and
// clears CS_KILL/CS_HARD. The flag is sticky, so we attach, reap the stop,
// Mach-freeze, then detach - the target stays frozen (suspend count) while
// CS_DEBUGGED persists for the rest of the decrypt. No-op effect on
// Dopamine (iOS 16), which bypasses AMFI wholesale; failure here is
// non-fatal (we just keep the prior behavior).
static void cs_mark_debugged(task_t task, pid_t pid) {
    // Only strict-CS jailbreaks need this. When CS_HARD/CS_KILL are set
    // (checkm8 / palera1n iOS 15.x) executing a COW-modified dyld page is a
    // fatal CODESIGNING kill unless CS_DEBUGGED is set first. AMFI-bypass
    // jailbreaks (Dopamine iOS 16) leave those bits clear, so patched pages
    // run fine and the attach is pure risk: an SBS target is not our child
    // (its PT_ATTACHEXC stop is never reaped via waitpid) and the detach can
    // break xpcproxy's launch hand-off, killing the target before it runs a
    // single instruction - with no crash report. So skip it when CS
    // enforcement is lax.
    uint32_t pre = 0;
    if (csops(pid, 0 /*CS_OPS_STATUS*/, &pre, sizeof(pre)) == 0 &&
        !(pre & (CS_HARD | CS_KILL))) {
        attrs_t a; attrs_init(&a);
        attrs_hex(&a, "csflags", pre);
        attrs_int(&a, "debugged", !!(pre & CS_DEBUGGED));
        emit(LOG_DEBUG, "target.cs_debugged", &a,
             "CS enforcement lax (csflags=0x%x); debugger attach not needed",
             pre);
        return;
    }

    if (ptrace(PT_ATTACHEXC, pid, 0, 0) != 0) {
        dbg("PT_ATTACHEXC(%d): %s (CS_DEBUGGED unset; dyld patches may "
            "SIGKILL on strict-CS jailbreaks)", pid, strerror(errno));
        return;
    }
    // Reap the attach-stop. PT_ATTACHEXC's *initial* stop is signal-
    // delivered (only later exceptions go Mach), so waitpid sees it - but
    // bound the wait (~1s) with WNOHANG so a jailbreak that delivers it
    // differently can never hang the helper. CS_DEBUGGED is already set the
    // instant PT_ATTACHEXC returns, so timing out here is still safe.
    for (int i = 0; i < 100; i++) {
        pid_t w = waitpid(pid, NULL, WUNTRACED | WNOHANG);
        if (w == pid) break;
        if (w < 0 && errno != EINTR) break;
        usleep(10 * 1000);
    }
    // Freeze at the Mach level while still ptrace-stopped, then detach.
    // The suspend count keeps the target frozen after PT_DETACH would
    // otherwise let it run; CS_DEBUGGED survives the detach.
    task_suspend(task);
    ptrace(PT_DETACH, pid, 0, 0);

    uint32_t now = 0;
    if (csops(pid, 0 /*CS_OPS_STATUS*/, &now, sizeof(now)) == 0 && !(now & CS_DEBUGGED)) ask_jailbreak_to_mark(pid);

    // Confirm the flag actually flipped (CS_DEBUGGED = 0x10000000). This is
    // the per-jailbreak ground truth: "set" => dyld patching is safe here;
    // "NOT set" + a strict-CS jb => expect SIGKILL CODESIGNING (Dopamine
    // bypasses AMFI so it works regardless).
    uint32_t csflags = 0;
    int debugged = csops(pid, 0 /*CS_OPS_STATUS*/, &csflags, sizeof(csflags)) == 0 &&
                   (csflags & CS_DEBUGGED);
    attrs_t a; attrs_init(&a);
    attrs_int(&a, "pid", pid);
    attrs_hex(&a, "csflags", csflags);
    attrs_int(&a, "debugged", debugged);
    emit(LOG_DEBUG, "target.cs_debugged", &a,
         "CS_DEBUGGED %s (pid=%d csflags=0x%x)",
         debugged ? "set" : "NOT-set", pid, csflags);
}

static int sbs_launch(const char *bundle_id, const char *exec_path,
                      pid_t *out_pid, task_t *out_task) {
    if (load_sbs() != 0) return -1;
    cf_string_t bid = CFStringCreateWithCString_(NULL, bundle_id, 0x08000100);
    if (!bid) return -1;
    static pid_t before[8192];
    const int count = list_pids(before, 8192);
    launch_t *launch = calloc(1, sizeof(*launch));      // the thread may outlive this function: never freed
    if (!launch) { CFRelease_(bid); return -1; }
    launch->bundle_id = bid;
    pthread_t thread;
    if (pthread_create(&thread, NULL, launch_main, launch) != 0) launch_main(launch);
    else pthread_detach(thread);
    pid_t pid = catch_launch(launch, exec_path, before, count);
    if (pid == 0 && launch->done && launch->rc != 0) {
        dbg("SBSLaunch(%s)=%d", bundle_id, launch->rc);
        return -1;
    }
    if (pid == 0) pid = find_pid_by_path(exec_path, 100);        // one that was running before
    if (pid == 0) {
        attrs_t a; attrs_init(&a);
        attrs_str(&a, "bundle_id", bundle_id);
        emit(LOG_WARN, "target.vanished", &a, "SpringBoard launched %s, but its process was gone or never seen", bundle_id);
        return -1;
    }
    task_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr != KERN_SUCCESS) {
        attrs_t a; attrs_init(&a);
        attrs_int(&a, "pid", pid);
        attrs_int(&a, "err", kr);
        emit(LOG_WARN, "target.no_task", &a, "task_for_pid(%d) after SpringBoard's launch: %d", pid, kr);
        kill(pid, SIGKILL);
        return -1;
    }
    task_suspend(task);         // first of all: nothing else may be holding it
    // Attach as debugger to flip CS_DEBUGGED (lets us patch dyld __TEXT
    // without a CODESIGNING kill on strict-CS jailbreaks). This also
    // Mach-suspends the task while stopped; SBS's suspended:1 relies on
    // xpcproxy's "not ready" signal, not an observable task_suspend, so we
    // freeze the task ourselves anyway for a stable address space.
    cs_mark_debugged(task, pid);
    task_suspend(task);
    *out_pid = pid;
    *out_task = task;
    emit_csflags(pid);
    return 0;
}

// ----- PT_TRACE_ME spawn ----------------------------------------------------

// Used for .appex bundles (SBS won't launch them by id) and as a
// fallback when SBS rejects a main app (e.g. cross-SDK reject on
// iOS 16 for iOS 18-SDK binaries). The caller (decrypt_bundle) vm_reads
// the main exec at the PT_ATTACHEXC stop and terminates without ever
// resuming, so we don't need to mark the target debugged  it never
// runs a single instruction past exec.
static int do_ptrace_spawn(const char *exec_path, pid_t *out_pid) {
    pid_t pid = fork();
    if (pid < 0) { er("fork: %s", strerror(errno)); return -1; }
    if (pid == 0) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0) _exit(127);
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); close(dn); }
        char *argv[] = { (char *)exec_path, NULL };
        execve(exec_path, argv, environ);
        _exit(127);
    }
    int status;
    pid_t w;
    do { w = waitpid(pid, &status, WUNTRACED); } while (w < 0 && errno == EINTR);
    if (w < 0 || WIFEXITED(status) || WIFSIGNALED(status)) {
        er("child died during exec of %s (status=0x%x)", exec_path, status);
        return -1;
    }
    *out_pid = pid;
    return 0;
}

// ----- Main entry points -----------------------------------------------------

int spawn_find_main_name(const char *bundle, char *out, size_t cap) {
    char base[1024];
    strncpy(base, bundle, sizeof(base) - 1); base[sizeof(base) - 1] = '\0';
    char *slash = strrchr(base, '/');
    const char *name = slash ? slash + 1 : base;
    char cand[4096];
    snprintf(cand, sizeof(cand), "%s/%s", bundle, name);
    char *dot = strrchr(cand, '.');
    if (dot && (strcmp(dot, ".app") == 0 || strcmp(dot, ".appex") == 0)) *dot = '\0';
    if (fs_is_macho(cand)) {
        const char *bn = strrchr(cand, '/'); bn = bn ? bn + 1 : cand;
        strncpy(out, bn, cap - 1); out[cap - 1] = '\0';
        return 0;
    }
    DIR *d = opendir(bundle);
    if (!d) return -1;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        char p[4096]; snprintf(p, sizeof(p), "%s/%s", bundle, e->d_name);
        struct stat st;
        if (lstat(p, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (fs_is_macho(p)) {
            strncpy(out, e->d_name, cap - 1); out[cap - 1] = '\0';
            closedir(d);
            return 0;
        }
    }
    closedir(d);
    return -1;
}

int spawn_suspended(const char *bundle_id, const char *exec_path,
                    pid_t *out_pid, task_t *out_task, int *out_ptrace) {
    *out_ptrace = 0;
    fs_ensure_executable(exec_path);

    if (bundle_id && bundle_id[0]) {
        if (sbs_launch(bundle_id, exec_path, out_pid, out_task) == 0) {
            attrs_t a; attrs_init(&a);
            attrs_str(&a, "method", "sbs");
            attrs_str(&a, "bundle_id", bundle_id);
            attrs_int(&a, "pid", *out_pid);
            emit(LOG_INFO, "target.spawned", &a,
                 "spawned %s via SBS (pid=%d)", bundle_id, *out_pid);
            return 0;
        }
        attrs_t a; attrs_init(&a);
        attrs_str(&a, "bundle_id", bundle_id);
        emit(LOG_WARN, "target.spawn.fallback", &a,
             "SBS rejected %s, trying ptrace", bundle_id);
    }

    pid_t pid = 0;
    if (do_ptrace_spawn(exec_path, &pid) != 0) {
        attrs_t a; attrs_init(&a);
        attrs_str(&a, "exec", exec_path);
        emit(LOG_ERROR, "target.spawn.failed", &a,
             "ptrace spawn of %s failed", exec_path);
        return -1;
    }
    task_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr != KERN_SUCCESS) {
        er("task_for_pid(%d) after PT_TRACE_ME: %d", pid, kr);
        kill(pid, SIGKILL);
        return -1;
    }
    task_suspend(task);         // a jailbreak's exec hook may continue the stopped child
    *out_ptrace = 1;
    *out_pid = pid;
    *out_task = task;
    attrs_t a; attrs_init(&a);
    attrs_str(&a, "method", "ptrace");
    attrs_str(&a, "exec", exec_path);
    attrs_int(&a, "pid", pid);
    emit(LOG_INFO, "target.spawned", &a,
         "spawned %s via ptrace (pid=%d)", exec_path, pid);
    return 0;
}

// ----- run + suspend with fault recovery -------------------------------------

static int dyld_pac_strip_or_skip(task_t task,
                                  arm_thread_state64_t *fs,
                                  mach_msg_type_number_t fsc,
                                  mach_msg_header_t *exc_hdr,
                                  int *skips_done,
                                  int *pac_strips_done,
                                  uint64_t fault_va) {
    // T8030 user space is 47-bit; any bit above is PAC residue from a
    // failed BLRAA/BRAA/RETAB authentication. XPACI inverts the
    // auth-fail XOR and strips PAC, recovering the bare target VA.
    int is_pac_trap = (fs->__pc >> 47) != 0;
    if (is_pac_trap) {
        register uint64_t xpaci_in asm("x0") = (uint64_t)fs->__pc;
        __asm__ volatile(".inst 0xDAC143E0" : "+r"(xpaci_in));
        uint64_t stripped = xpaci_in;
        attrs_t a; attrs_init(&a);
        attrs_int(&a, "n", *pac_strips_done);
        attrs_hex(&a, "pc", (unsigned long long)fs->__pc);
        attrs_hex(&a, "stripped", (unsigned long long)stripped);
        attrs_hex(&a, "fault", (unsigned long long)fault_va);
        emit(LOG_DEBUG, "dyld.pac_stripped", &a, NULL);
        fs->__pc = stripped;
        if (thread_set_state(g_pending_exc_thread, ARM_THREAD_STATE64,
                (thread_state_t)fs, fsc) != KERN_SUCCESS) return -1;
        if (exc_reply_with_state(exc_hdr, fs) != MACH_MSG_SUCCESS) return -1;
        exc_clear_pending();
        (*pac_strips_done)++;
        (*skips_done)++;
        return 0;
    }
    // Non-PAC: NOP the faulting insn, advance PC.
    static const uint32_t nop_op = 0xd503201fu;
    char tag[64];
    snprintf(tag, sizeof(tag), "dyld_fault_skip_%d", *skips_done);
    target_patch_bytes(task, fs->__pc, &nop_op, sizeof(nop_op), tag);
    fs->__pc += 4;
    if (thread_set_state(g_pending_exc_thread, ARM_THREAD_STATE64,
            (thread_state_t)fs, fsc) != KERN_SUCCESS) return -1;
    if (exc_reply_with_state(exc_hdr, fs) != MACH_MSG_SUCCESS) return -1;
    exc_clear_pending();
    (*skips_done)++;
    attrs_t a; attrs_init(&a);
    attrs_int(&a, "n", *skips_done);
    attrs_hex(&a, "pc", (unsigned long long)(fs->__pc - 4));
    attrs_hex(&a, "fault", (unsigned long long)fault_va);
    emit(LOG_DEBUG, "dyld.fault_skip", &a, NULL);
    return 0;
}

// Images dyld has announced so far, or 0.
static uint32_t image_count(task_t task) {
    struct task_dyld_info tdi;
    mach_msg_type_number_t cnt = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&tdi, &cnt) != KERN_SUCCESS) return 0;
    struct dyld_all_image_infos aii;
    mach_vm_size_t n = 0;
    if (mach_vm_read_overwrite(task, tdi.all_image_info_addr, offsetof(struct dyld_all_image_infos, notification),
            (mach_vm_address_t)(uintptr_t)&aii, &n) != KERN_SUCCESS) return 0;
    return aii.infoArray ? aii.infoArrayCount : 0;
}

void spawn_run_and_suspend(task_t task, mach_port_t exc_port, int ms,
                           void (*mapped)(void *context), void *context) {
    exc_clear_pending();
    {
        attrs_t a; attrs_init(&a);
        attrs_int(&a, "ms", ms);
        emit(LOG_DEBUG, "dyld.resuming", &a, "resuming target (wait ≤%dms)", ms);
    }
    while (task_resume(task) == KERN_SUCCESS) { /* drain */ }

    struct { mach_msg_header_t hdr; char body[2048]; } msg;
    int waited = 0;
    int trapped = 0;
    uint32_t seen = 1;      // the program itself
    int exc = 0, sig = 0;
    int64_t c0 = 0, c1 = 0;

    while (waited < ms) {
        memset(&msg, 0, sizeof(msg));
        mach_msg_return_t mr = mach_msg(&msg.hdr,
            MACH_RCV_MSG | MACH_RCV_TIMEOUT,
            0, sizeof(msg), exc_port, 5, MACH_PORT_NULL);
        if (mr == MACH_MSG_SUCCESS) {
            trapped = 1;
            exc_decode(&msg, msg.hdr.msgh_size, &exc, &c0, &c1, &sig, NULL);
            exc_clear_pending();
            g_pending_exc_hdr = msg.hdr;
            g_pending_exc_valid = 1;
            g_pending_exc_thread = exc_extract_thread(&msg, msg.hdr.msgh_size);
            exc_release_msg_ports(&msg, msg.hdr.msgh_size);
            break;
        }
        waited += 5;
        // The target runs its own code from here on and may quit at any moment, taking the decrypted pages along.
        // So look at new images right when dyld announces them, not only at the end.
        uint32_t now = image_count(task);
        if (now > seen && task_suspend(task) == KERN_SUCCESS) {
            seen = now;
            if (mapped) mapped(context);
            task_resume(task);
        }
    }

    if (trapped) {
        // Fault-skip + PAC-strip recovery loop. Only enabled when our
        // resolveSymbol force-weak patch fired (iOS 15+ cross-OS).
        int skips_done = 0, pac_strips_done = 0;
        uint64_t last_skip_pc = 0;
        while (g_dyld_force_weak_active && exc == EXC_BAD_ACCESS && skips_done < 64) {
            arm_thread_state64_t fs = {0};
            mach_msg_type_number_t fsc = ARM_THREAD_STATE64_COUNT;
            if (g_pending_exc_thread == MACH_PORT_NULL) break;
            if (thread_get_state(g_pending_exc_thread, ARM_THREAD_STATE64,
                    (thread_state_t)&fs, &fsc) != KERN_SUCCESS) break;
            if (fs.__pc == 0 || fs.__pc == last_skip_pc) break;
            last_skip_pc = fs.__pc;

            if (dyld_pac_strip_or_skip(task, &fs, fsc, &msg.hdr,
                                       &skips_done, &pac_strips_done,
                                       (uint64_t)c1) != 0) break;

            memset(&msg, 0, sizeof(msg));
            mach_msg_return_t mr2 = mach_msg(&msg.hdr,
                MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(msg),
                exc_port, 5000, MACH_PORT_NULL);
            if (mr2 != MACH_MSG_SUCCESS) { exc = 0; break; }
            exc_decode(&msg, msg.hdr.msgh_size, &exc, &c0, &c1, &sig, NULL);
            exc_clear_pending();
            g_pending_exc_hdr = msg.hdr;
            g_pending_exc_valid = 1;
            g_pending_exc_thread = exc_extract_thread(&msg, msg.hdr.msgh_size);
            exc_release_msg_ports(&msg, msg.hdr.msgh_size);
        }

        uint64_t fault_pc = 0;
        if (g_pending_exc_thread != MACH_PORT_NULL) {
            arm_thread_state64_t fs = {0};
            mach_msg_type_number_t fsc = ARM_THREAD_STATE64_COUNT;
            if (thread_get_state(g_pending_exc_thread, ARM_THREAD_STATE64,
                    (thread_state_t)&fs, &fsc) == KERN_SUCCESS) {
                fault_pc = (uint64_t)fs.__pc;
            }
        }

        attrs_t a; attrs_init(&a);
        attrs_str(&a, "exception", exc_tag(exc));
        attrs_hex(&a, "code0", (unsigned long long)c0);
        attrs_hex(&a, "code1", (unsigned long long)c1);
        attrs_int(&a, "signal", sig);
        attrs_hex(&a, "pc", (unsigned long long)fault_pc);
        attrs_int(&a, "fault_skips", skips_done);
        attrs_int(&a, "pac_strips", pac_strips_done);
        emit(LOG_INFO, "dyld.trapped", &a,
             "target trapped: %s (skips=%d pac_strips=%d)",
             exc_tag(exc), skips_done, pac_strips_done);

        // Leave brk unreplied so kernel keeps the thread paused with
        // full task memory mapped for vm_read.
    } else {
        // Say what the target is doing: "settled" with no threads means that it is gone.
        struct mach_task_basic_info bi = {0};
        mach_msg_type_number_t bc = MACH_TASK_BASIC_INFO_COUNT, count = 0;
        task_info(task, MACH_TASK_BASIC_INFO, (task_info_t)&bi, &bc);
        thread_act_array_t threads = NULL;
        arm_thread_state64_t ts = {0};
        struct thread_basic_info tb = {0};
        if (task_threads(task, &threads, &count) == KERN_SUCCESS && count) {
            mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT, m = THREAD_BASIC_INFO_COUNT;
            thread_get_state(threads[0], ARM_THREAD_STATE64, (thread_state_t)&ts, &n);
            thread_info(threads[0], THREAD_BASIC_INFO, (thread_info_t)&tb, &m);
            for (mach_msg_type_number_t i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), threads[i]);
            vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(*threads));
        }
        uint32_t images = 0;
        char *paths = NULL;
        struct dyld_image_info *list = target_list_images(task, &images, &paths);
        free(paths); free(list);
        attrs_t a; attrs_init(&a);
        attrs_int(&a, "suspend_count", bi.suspend_count);
        attrs_int(&a, "threads", (int)count);
        attrs_int(&a, "run_state", tb.run_state);
        attrs_int(&a, "thread_suspend", tb.suspend_count);
        attrs_int(&a, "cpu_us", tb.user_time.seconds * 1000000 + tb.user_time.microseconds);
        attrs_hex(&a, "pc", (unsigned long long)ts.__pc);
        attrs_hex(&a, "lr", (unsigned long long)ts.__lr);
        attrs_int(&a, "images", (int)images);
        emit(LOG_DEBUG, "dyld.settled", &a, NULL);
    }
    task_suspend(task);
}
