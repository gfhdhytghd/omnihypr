// SPDX-License-Identifier: GPL-2.0-only
// Scripting addition architecture adapted from yabai (MIT).
// Copyright (c) 2019 Åsmund Vikane. See Resources/Licenses/yabai-LICENSE.txt.

#include "../include/OmniHyprDockProtocol.h"

#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/thread_status.h>
#include <pthread/pthread_spis.h>
#include <pwd.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#if defined(__arm64e__)
#include <ptrauth.h>
#endif

#define DOCK_EXECUTABLE_PATH "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
#define CSR_ALLOW_UNRESTRICTED_FS 0x00000002u
#define CSR_ALLOW_TASK_FOR_PID 0x00000004u
#define CSR_ALLOW_UNRESTRICTED_NVRAM 0x00000040u

typedef struct {
    uint64_t pthread_create_from_mach_thread_addr;
    uint64_t dlopen_addr;
    uint64_t dlerror_addr;
    uint64_t mach_thread_self_addr;
    uint64_t thread_suspend_addr;
    uint64_t pthread_handle;
    uint64_t dlopen_handle;
    uint32_t mach_done;
    uint32_t pthread_done;
    int32_t pthread_rc;
    int32_t reserved;
    char payload_path[1024];
    char error_buf[512];
} OmniHyprDockBootstrap;

_Static_assert(offsetof(OmniHyprDockBootstrap, pthread_create_from_mach_thread_addr) == 0, "offset 0");
_Static_assert(offsetof(OmniHyprDockBootstrap, dlopen_addr) == 8, "offset 8");
_Static_assert(offsetof(OmniHyprDockBootstrap, dlerror_addr) == 16, "offset 16");
_Static_assert(offsetof(OmniHyprDockBootstrap, mach_thread_self_addr) == 24, "offset 24");
_Static_assert(offsetof(OmniHyprDockBootstrap, thread_suspend_addr) == 32, "offset 32");
_Static_assert(offsetof(OmniHyprDockBootstrap, pthread_handle) == 40, "offset 40");
_Static_assert(offsetof(OmniHyprDockBootstrap, dlopen_handle) == 48, "offset 48");
_Static_assert(offsetof(OmniHyprDockBootstrap, mach_done) == 56, "offset 56");
_Static_assert(offsetof(OmniHyprDockBootstrap, pthread_done) == 60, "offset 60");
_Static_assert(offsetof(OmniHyprDockBootstrap, pthread_rc) == 64, "offset 64");
_Static_assert(offsetof(OmniHyprDockBootstrap, payload_path) == 72, "offset 72");
_Static_assert(offsetof(OmniHyprDockBootstrap, error_buf) == 1096, "offset 1096");

extern void omni_hypr_mach_entry(void);
extern void omni_hypr_stub_end(void);

typedef int (*csr_get_active_config_fn)(uint32_t *config);

static bool query_csr_config(uint32_t *out_config) {
    csr_get_active_config_fn fn = (csr_get_active_config_fn)dlsym(RTLD_DEFAULT, "csr_get_active_config");
    if (!fn) return false;
    return fn(out_config) == 0;
}

static bool query_boot_args(char *buf, size_t size) {
    if (size == 0) return false;
    buf[0] = '\0';
    size_t len = size - 1;
    if (sysctlbyname("kern.bootargs", buf, &len, NULL, 0) != 0) {
        return false;
    }
    buf[len < size ? len : size - 1] = '\0';
    return true;
}

static uid_t resolve_target_uid(bool has_explicit_uid, uid_t explicit_uid) {
    if (has_explicit_uid) return explicit_uid;
    const char *sudo_uid = getenv("SUDO_UID");
    if (sudo_uid && sudo_uid[0] != '\0') {
        char *end = NULL;
        unsigned long parsed = strtoul(sudo_uid, &end, 10);
        if (end && *end == '\0' && parsed > 0) {
            return (uid_t)parsed;
        }
    }
    return getuid();
}

static pid_t find_dock_pid(uid_t target_uid) {
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return -1;

    size_t cap = (size_t)count + 64;
    pid_t *pids = (pid_t *)calloc(cap, sizeof(pid_t));
    if (!pids) return -1;

    int filled = proc_listallpids(pids, (int)(cap * sizeof(pid_t)));
    pid_t found = -1;
    for (int i = 0; i < filled; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pid, path, sizeof(path)) <= 0) continue;
        if (strcmp(path, DOCK_EXECUTABLE_PATH) != 0) continue;
        if (target_uid != 0) {
            struct proc_bsdinfo info;
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
                continue;
            }
            if (info.pbi_uid != target_uid) continue;
        }
        found = pid;
        break;
    }
    free(pids);
    return found;
}

static bool write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t n = send(fd, p, rem, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        rem -= (size_t)n;
    }
    return true;
}

static bool read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t n = recv(fd, p, rem, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        rem -= (size_t)n;
    }
    return true;
}

static int connect_dock_socket(const char *socket_path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = {.tv_sec = 1, .tv_usec = 0};
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(socket_path) >= sizeof(addr.sun_path)) {
        close(fd);
        return -1;
    }
    strncpy(addr.sun_path, socket_path, sizeof(addr.sun_path) - 1);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool ping_payload(const char *socket_path, OmniHyprDockReplyHeader *out_reply) {
    int fd = connect_dock_socket(socket_path);
    if (fd < 0) return false;

    OmniHyprDockRequestHeader req;
    memset(&req, 0, sizeof(req));
    req.magic = OMNIHYPR_DOCK_MAGIC;
    req.version = OMNIHYPR_DOCK_PROTOCOL_VERSION;
    req.opcode = OMNIHYPR_DOCK_OP_PING;

    OmniHyprDockReplyHeader reply;
    bool ok = write_all(fd, &req, sizeof(req)) && read_all(fd, &reply, sizeof(reply));
    close(fd);
    if (!ok) return false;
    if (reply.magic != OMNIHYPR_DOCK_MAGIC ||
        reply.version != OMNIHYPR_DOCK_PROTOCOL_VERSION ||
        reply.status != OMNIHYPR_DOCK_STATUS_OK) {
        return false;
    }
    if (out_reply) *out_reply = reply;
    return true;
}

static uint32_t swap32(uint32_t v) {
    return __builtin_bswap32(v);
}

static bool file_has_arm64e_slice(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;

    uint32_t magic = 0;
    bool ok = false;
    if (pread(fd, &magic, sizeof(magic), 0) == (ssize_t)sizeof(magic)) {
        if (magic == MH_MAGIC_64) {
            struct mach_header_64 hdr;
            if (pread(fd, &hdr, sizeof(hdr), 0) == (ssize_t)sizeof(hdr)) {
                ok = (hdr.cputype == CPU_TYPE_ARM64) &&
                     ((hdr.cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E);
            }
        } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
            struct fat_header fhdr;
            if (pread(fd, &fhdr, sizeof(fhdr), 0) == (ssize_t)sizeof(fhdr)) {
                bool swap = (magic == FAT_CIGAM);
                uint32_t nfat = swap ? swap32(fhdr.nfat_arch) : fhdr.nfat_arch;
                if (nfat > 32) nfat = 32;
                for (uint32_t i = 0; i < nfat; i++) {
                    struct fat_arch arch;
                    off_t off = (off_t)(sizeof(fhdr) + i * sizeof(arch));
                    if (pread(fd, &arch, sizeof(arch), off) != (ssize_t)sizeof(arch)) break;
                    cpu_type_t ct = (cpu_type_t)(swap ? swap32((uint32_t)arch.cputype) : (uint32_t)arch.cputype);
                    cpu_subtype_t cst = (cpu_subtype_t)(swap ? swap32((uint32_t)arch.cpusubtype) : (uint32_t)arch.cpusubtype);
                    if (ct == CPU_TYPE_ARM64 && ((cst & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E)) {
                        ok = true;
                        break;
                    }
                }
            }
        }
    }
    close(fd);
    return ok;
}

static bool resolve_default_payload_path(char *out_path, size_t out_size) {
    char exe_buf[PATH_MAX];
    uint32_t exe_size = (uint32_t)sizeof(exe_buf);
    if (_NSGetExecutablePath(exe_buf, &exe_size) != 0) {
        return false;
    }
    char resolved_exe[PATH_MAX];
    if (!realpath(exe_buf, resolved_exe)) {
        return false;
    }
    char *slash = strrchr(resolved_exe, '/');
    if (!slash) return false;
    *slash = '\0';

    /* Candidate 1: <app>/Contents/MacOS/../Frameworks/libOmniHyprDockPayload.dylib */
    char candidate[PATH_MAX];
    int n = snprintf(candidate, sizeof(candidate), "%s/../Frameworks/libOmniHyprDockPayload.dylib", resolved_exe);
    if (n > 0 && (size_t)n < sizeof(candidate)) {
        char real_cand[PATH_MAX];
        if (realpath(candidate, real_cand) && strlen(real_cand) < out_size) {
            strcpy(out_path, real_cand);
            return true;
        }
    }

    /* Candidate 2: sibling libOmniHyprDockPayload.dylib (dev build directory) */
    n = snprintf(candidate, sizeof(candidate), "%s/libOmniHyprDockPayload.dylib", resolved_exe);
    if (n > 0 && (size_t)n < sizeof(candidate)) {
        char real_cand[PATH_MAX];
        if (realpath(candidate, real_cand) && strlen(real_cand) < out_size) {
            strcpy(out_path, real_cand);
            return true;
        }
    }
    return false;
}

static void print_sip_guidance(void) {
    fprintf(stderr,
        "Hint: Loading the Dock scripting addition on Apple Silicon requires:\n"
        "  1. Boot into macOS Recovery Mode and run:\n"
        "       csrutil enable --without fs --without debug --without nvram\n"
        "  2. Reboot into macOS and enable arm64e third-party ABI if needed:\n"
        "       sudo nvram boot-args=-arm64e_preview_abi\n"
        "  3. Reboot and run:\n"
        "       sudo omnihypr-dock-sa load\n");
}

static int cmd_status(uid_t target_uid) {
    uint32_t csr = 0;
    bool has_csr = query_csr_config(&csr);
    char boot_args[256];
    bool has_boot_args = query_boot_args(boot_args, sizeof(boot_args));
    pid_t dock_pid = find_dock_pid(target_uid);

    char socket_path[104];
    snprintf(socket_path, sizeof(socket_path), OMNIHYPR_DOCK_SOCKET_FORMAT, (unsigned)target_uid);

    OmniHyprDockReplyHeader reply;
    memset(&reply, 0, sizeof(reply));
    bool live = ping_payload(socket_path, &reply);

#if defined(__arm64e__)
    const char *slice = "arm64e";
#else
    const char *slice = "arm64";
#endif

    printf("slice=%s\n", slice);
    printf("uid=%u\n", (unsigned)target_uid);
    printf("dock_pid=%d\n", (int)dock_pid);
    if (has_csr) {
        printf("csr_config=0x%x\n", csr);
        printf("sip_task_for_pid=%s\n", (csr & CSR_ALLOW_TASK_FOR_PID) ? "allowed" : "blocked");
        printf("sip_unrestricted_fs=%s\n", (csr & CSR_ALLOW_UNRESTRICTED_FS) ? "allowed" : "blocked");
        printf("sip_unrestricted_nvram=%s\n", (csr & CSR_ALLOW_UNRESTRICTED_NVRAM) ? "allowed" : "blocked");
    } else {
        printf("csr_config=unknown\n");
    }
    printf("boot_args=%s\n", has_boot_args ? (boot_args[0] ? boot_args : "(empty)") : "unknown");
    printf("socket=%s\n", socket_path);
    if (live) {
        bool pid_matches = (dock_pid <= 0) || (reply.dock_pid == (int32_t)dock_pid);
        printf("payload=loaded\n");
        printf("payload_dock_pid=%d\n", reply.dock_pid);
        printf("payload_version=%u\n", (unsigned)reply.version);
        printf("payload_matches_dock=%s\n", pid_matches ? "true" : "false");
        return pid_matches ? 0 : 2;
    } else {
        printf("payload=unloaded\n");
        return 1;
    }
}

static int cmd_print_sudoers(uid_t target_uid) {
    char exe_buf[PATH_MAX];
    uint32_t exe_size = (uint32_t)sizeof(exe_buf);
    if (_NSGetExecutablePath(exe_buf, &exe_size) != 0) {
        fprintf(stderr, "error: failed to locate executable path\n");
        return 1;
    }
    char resolved_exe[PATH_MAX];
    if (!realpath(exe_buf, resolved_exe)) {
        fprintf(stderr, "error: realpath failed: %s\n", strerror(errno));
        return 1;
    }

    int fd = open(resolved_exe, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "error: failed to open %s: %s\n", resolved_exe, strerror(errno));
        return 1;
    }

    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    uint8_t buf[16384];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        CC_SHA256_Update(&sha, buf, (CC_LONG)n);
    }
    close(fd);
    if (n < 0) {
        fprintf(stderr, "error: failed to hash %s: %s\n", resolved_exe, strerror(errno));
        return 1;
    }

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &sha);

    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        snprintf(hex + i * 2, 3, "%02x", digest[i]);
    }

    struct passwd *pw = getpwuid(target_uid);
    const char *user = (pw && pw->pw_name) ? pw->pw_name : "<user>";

    char escaped_exe[PATH_MAX * 2];
    size_t out_idx = 0;
    for (size_t i = 0; resolved_exe[i] != '\0' && out_idx + 2 < sizeof(escaped_exe); i++) {
        char ch = resolved_exe[i];
        if (ch == ' ' || ch == '\t' || ch == '\\' || ch == ',' || ch == ':' || ch == '=') {
            escaped_exe[out_idx++] = '\\';
        }
        escaped_exe[out_idx++] = ch;
    }
    escaped_exe[out_idx] = '\0';

    printf("%s ALL=(root) NOPASSWD: sha256:%s %s load\n", user, hex, escaped_exe);
    return 0;
}

static int cmd_window_op(uid_t target_uid, uint8_t opcode, uint32_t wid, int32_t sublevel, bool persist) {
    char socket_path[104];
    snprintf(socket_path, sizeof(socket_path), OMNIHYPR_DOCK_SOCKET_FORMAT, (unsigned)target_uid);

    int fd = connect_dock_socket(socket_path);
    if (fd < 0) {
        fprintf(stderr, "error: Dock scripting addition is not loaded (%s: %s)\n", socket_path, strerror(errno));
        return 1;
    }

    OmniHyprDockRequestHeader req;
    memset(&req, 0, sizeof(req));
    req.magic = OMNIHYPR_DOCK_MAGIC;
    req.version = OMNIHYPR_DOCK_PROTOCOL_VERSION;
    req.opcode = opcode;
    req.flags = persist ? OMNIHYPR_DOCK_FLAG_PERSIST : 0;
    req.count = 1;

    OmniHyprDockWindowOp op;
    op.window_id = wid;
    op.sublevel = sublevel;

    OmniHyprDockReplyHeader reply;
    OmniHyprDockWindowResult result;
    bool ok = write_all(fd, &req, sizeof(req)) &&
              write_all(fd, &op, sizeof(op)) &&
              read_all(fd, &reply, sizeof(reply)) &&
              reply.count == 1 &&
              read_all(fd, &result, sizeof(result));
    close(fd);

    if (!ok) {
        fprintf(stderr, "error: IPC failed\n");
        return 1;
    }
    printf("window=%u sublevel=%d sls_error=%d status=%u dock_pid=%d\n",
           result.window_id, result.sublevel, result.sls_error,
           (unsigned)reply.status, reply.dock_pid);
    return (reply.status == OMNIHYPR_DOCK_STATUS_OK && result.sls_error == 0) ? 0 : 1;
}

#if defined(__arm64e__)
static uint64_t strip_code_ptr(void *fn) {
    return (uint64_t)(uintptr_t)ptrauth_strip(fn, ptrauth_key_asia);
}
#endif

static int cmd_load(uid_t target_uid, const char *explicit_payload) {
    if (geteuid() != 0) {
        fprintf(stderr, "error: 'load' must be executed as root (use sudo).\n");
        return 1;
    }

#if !defined(__arm64e__)
    (void)target_uid;
    (void)explicit_payload;
    (void)file_has_arm64e_slice;
    (void)resolve_default_payload_path;
    fprintf(stderr,
        "error: loader is running as arm64 instead of arm64e. Dock.app runs as arm64e.\n");
    print_sip_guidance();
    return 1;
#else
    pid_t dock_pid = find_dock_pid(target_uid);
    if (dock_pid <= 0) {
        fprintf(stderr, "error: could not find Dock.app for uid %u\n", (unsigned)target_uid);
        return 1;
    }

    char socket_path[104];
    snprintf(socket_path, sizeof(socket_path), OMNIHYPR_DOCK_SOCKET_FORMAT, (unsigned)target_uid);

    OmniHyprDockReplyHeader existing;
    if (ping_payload(socket_path, &existing) && existing.dock_pid == (int32_t)dock_pid) {
        printf("OmniHypr Dock scripting addition already loaded (dock_pid=%d, version=%u)\n",
               existing.dock_pid, (unsigned)existing.version);
        return 0;
    }

    char payload_path[PATH_MAX];
    if (explicit_payload && explicit_payload[0] != '\0') {
        if (!realpath(explicit_payload, payload_path)) {
            fprintf(stderr, "error: payload path not found: %s (%s)\n", explicit_payload, strerror(errno));
            return 1;
        }
    } else if (!resolve_default_payload_path(payload_path, sizeof(payload_path))) {
        fprintf(stderr, "error: could not locate libOmniHyprDockPayload.dylib (pass --payload <path>)\n");
        return 1;
    }

    if (strlen(payload_path) >= sizeof(((OmniHyprDockBootstrap *)0)->payload_path)) {
        fprintf(stderr, "error: payload path exceeds maximum length\n");
        return 1;
    }
    if (!file_has_arm64e_slice(payload_path)) {
        fprintf(stderr, "error: payload does not contain an arm64e slice: %s\n", payload_path);
        return 1;
    }

    mach_port_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), dock_pid, &task);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: task_for_pid(Dock=%d) failed: %s (0x%x)\n",
                (int)dock_pid, mach_error_string(kr), (unsigned)kr);
        print_sip_guidance();
        return 1;
    }

    const uint8_t *stub_start = (const uint8_t *)(uintptr_t)strip_code_ptr((void *)omni_hypr_mach_entry);
    const uint8_t *stub_end = (const uint8_t *)(uintptr_t)strip_code_ptr((void *)omni_hypr_stub_end);
    size_t stub_size = (size_t)(stub_end - stub_start);

    vm_size_t page_size = (vm_size_t)getpagesize();
    if (stub_size == 0 || stub_size > page_size) {
        fprintf(stderr, "error: invalid bootstrap stub size (%zu)\n", stub_size);
        mach_port_deallocate(mach_task_self(), task);
        return 1;
    }

    const mach_vm_size_t stack_size = 64 * 1024;
    const mach_vm_size_t data_size = page_size;
    const mach_vm_size_t code_size = page_size;

    mach_vm_address_t remote_stack = 0;
    mach_vm_address_t remote_data = 0;
    mach_vm_address_t remote_code = 0;
    thread_act_t remote_thread = MACH_PORT_NULL;
    int exit_code = 1;

    kr = mach_vm_allocate(task, &remote_stack, stack_size, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_allocate(stack) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }
    kr = mach_vm_allocate(task, &remote_data, data_size, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_allocate(data) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }
    kr = mach_vm_allocate(task, &remote_code, code_size, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_allocate(code) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }

    OmniHyprDockBootstrap ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.pthread_create_from_mach_thread_addr = strip_code_ptr((void *)pthread_create_from_mach_thread);
    ctx.dlopen_addr = strip_code_ptr((void *)dlopen);
    ctx.dlerror_addr = strip_code_ptr((void *)dlerror);
    ctx.mach_thread_self_addr = strip_code_ptr((void *)mach_thread_self);
    ctx.thread_suspend_addr = strip_code_ptr((void *)thread_suspend);
    strncpy(ctx.payload_path, payload_path, sizeof(ctx.payload_path) - 1);

    kr = mach_vm_write(task, remote_data, (vm_offset_t)&ctx, (mach_msg_type_number_t)sizeof(ctx));
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_write(data) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }
    kr = mach_vm_write(task, remote_code, (vm_offset_t)stub_start, (mach_msg_type_number_t)stub_size);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_write(code) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }

    kr = mach_vm_protect(task, remote_stack, stack_size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_protect(stack) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }
    kr = mach_vm_protect(task, remote_data, data_size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_protect(data) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }
    kr = mach_vm_protect(task, remote_code, code_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: mach_vm_protect(code) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }

    thread_act_t conv_thread = MACH_PORT_NULL;
    kr = thread_create(task, &conv_thread);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: thread_create(convert) failed: %s\n", mach_error_string(kr));
        goto cleanup;
    }

    arm_thread_state64_t state;
    memset(&state, 0, sizeof(state));
    mach_vm_address_t stack_top = (remote_stack + stack_size - 16) & ~(mach_vm_address_t)0xF;
    state.__x[0] = (uint64_t)remote_data;
    arm_thread_state64_set_sp(state, (void *)(uintptr_t)stack_top);
    arm_thread_state64_set_fp(state, (void *)(uintptr_t)stack_top);

    void *signed_entry = ptrauth_sign_unauthenticated(
        (void *)(uintptr_t)remote_code,
        ptrauth_key_function_pointer,
        0
    );
    arm_thread_state64_set_pc_fptr(state, signed_entry);

    arm_thread_state64_t target_state;
    memset(&target_state, 0, sizeof(target_state));
    mach_msg_type_number_t target_count = ARM_THREAD_STATE64_COUNT;
    kr = thread_convert_thread_state(
        conv_thread,
        THREAD_CONVERT_THREAD_STATE_FROM_SELF,
        ARM_THREAD_STATE64,
        (thread_state_t)&state,
        ARM_THREAD_STATE64_COUNT,
        (thread_state_t)&target_state,
        &target_count
    );
    (void)thread_terminate(conv_thread);
    (void)mach_port_deallocate(mach_task_self(), conv_thread);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: thread_convert_thread_state failed: %s (0x%x)\n",
                mach_error_string(kr), (unsigned)kr);
        goto cleanup;
    }

    /* Use thread_create_running instead of thread_set_state to avoid macOS 14.4+ EXC_GUARD. */
    kr = thread_create_running(
        task,
        ARM_THREAD_STATE64,
        (thread_state_t)&target_state,
        target_count,
        &remote_thread
    );
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "error: thread_create_running failed: %s (0x%x)\n",
                mach_error_string(kr), (unsigned)kr);
        goto cleanup;
    }

    /* Wait up to 3 seconds for remote bootstrap + dlopen to complete. */
    OmniHyprDockBootstrap observed;
    memset(&observed, 0, sizeof(observed));
    bool completed = false;
    for (int i = 0; i < 300; i++) {
        mach_vm_size_t out_size = 0;
        kr = mach_vm_read_overwrite(
            task,
            remote_data,
            sizeof(observed),
            (mach_vm_address_t)&observed,
            &out_size
        );
        if (kr == KERN_SUCCESS && out_size == sizeof(observed)) {
            if (observed.mach_done && (observed.pthread_rc != 0 || observed.pthread_done)) {
                completed = true;
                break;
            }
        }
        usleep(10000);
    }

    /* Allow the pthread epilogue to exit remote_code cleanly before deallocation. */
    usleep(50000);

    if (!completed) {
        fprintf(stderr, "error: timed out waiting for Dock.app payload bootstrap\n");
        goto cleanup;
    }
    if (observed.pthread_rc != 0) {
        fprintf(stderr, "error: pthread_create_from_mach_thread failed inside Dock.app (rc=%d)\n",
                observed.pthread_rc);
        goto cleanup;
    }
    if (observed.dlopen_handle == 0) {
        observed.error_buf[sizeof(observed.error_buf) - 1] = '\0';
        fprintf(stderr, "error: dlopen(%s) failed inside Dock.app: %s\n",
                payload_path,
                observed.error_buf[0] ? observed.error_buf : "(no dlerror message)");
        goto cleanup;
    }

    /* Verify that the payload socket server is responding. */
    OmniHyprDockReplyHeader verified;
    bool ready = false;
    for (int i = 0; i < 100; i++) {
        if (ping_payload(socket_path, &verified) && verified.dock_pid == (int32_t)dock_pid) {
            ready = true;
            break;
        }
        usleep(20000);
    }
    if (!ready) {
        fprintf(stderr, "error: payload loaded into Dock.app (pid=%d) but socket %s did not respond\n",
                (int)dock_pid, socket_path);
        goto cleanup;
    }

    printf("Loaded OmniHypr Dock scripting addition (dock_pid=%d, version=%u, socket=%s)\n",
           verified.dock_pid, (unsigned)verified.version, socket_path);
    exit_code = 0;

cleanup:
    if (remote_thread != MACH_PORT_NULL) {
        (void)thread_terminate(remote_thread);
        (void)mach_port_deallocate(mach_task_self(), remote_thread);
    }
    if (remote_code != 0) (void)mach_vm_deallocate(task, remote_code, code_size);
    if (remote_data != 0) (void)mach_vm_deallocate(task, remote_data, data_size);
    if (remote_stack != 0) (void)mach_vm_deallocate(task, remote_stack, stack_size);
    if (task != MACH_PORT_NULL) (void)mach_port_deallocate(mach_task_self(), task);
    return exit_code;
#endif
}

static void print_usage(void) {
    fprintf(stderr,
        "Usage:\n"
        "  omnihypr-dock-sa status [--uid <uid>]\n"
        "  sudo omnihypr-dock-sa load [--payload <dylib>] [--uid <uid>]\n"
        "  omnihypr-dock-sa print-sudoers [--uid <uid>]\n"
        "  omnihypr-dock-sa get <window-id> [--uid <uid>]\n"
        "  omnihypr-dock-sa set <window-id> <sublevel> [--persist] [--uid <uid>]\n");
}

int main(int argc, char **argv) {
    if (argc < 2) {
        print_usage();
        return 64;
    }

    const char *cmd = argv[1];
    bool has_uid = false;
    uid_t explicit_uid = 0;
    const char *payload_path = NULL;
    bool persist = false;

    const char *pos[4] = {0};
    int pos_count = 0;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--uid") == 0 && i + 1 < argc) {
            char *end = NULL;
            unsigned long v = strtoul(argv[++i], &end, 10);
            if (!end || *end != '\0') {
                fprintf(stderr, "error: invalid --uid\n");
                return 64;
            }
            has_uid = true;
            explicit_uid = (uid_t)v;
        } else if (strcmp(argv[i], "--payload") == 0 && i + 1 < argc) {
            payload_path = argv[++i];
        } else if (strcmp(argv[i], "--persist") == 0) {
            persist = true;
        } else if (argv[i][0] == '-') {
            print_usage();
            return 64;
        } else if (pos_count < 4) {
            pos[pos_count++] = argv[i];
        } else {
            print_usage();
            return 64;
        }
    }

    uid_t target_uid = resolve_target_uid(has_uid, explicit_uid);

    if (strcmp(cmd, "status") == 0) {
        return cmd_status(target_uid);
    }
    if (strcmp(cmd, "load") == 0) {
        return cmd_load(target_uid, payload_path);
    }
    if (strcmp(cmd, "print-sudoers") == 0) {
        return cmd_print_sudoers(target_uid);
    }
    if (strcmp(cmd, "get") == 0 && pos_count == 1) {
        uint32_t wid = (uint32_t)strtoul(pos[0], NULL, 10);
        return cmd_window_op(target_uid, OMNIHYPR_DOCK_OP_GET_SUBLEVEL, wid, 0, false);
    }
    if (strcmp(cmd, "set") == 0 && pos_count == 2) {
        uint32_t wid = (uint32_t)strtoul(pos[0], NULL, 10);
        int32_t level = (int32_t)strtol(pos[1], NULL, 10);
        return cmd_window_op(target_uid, OMNIHYPR_DOCK_OP_SET_SUBLEVEL, wid, level, persist);
    }

    print_usage();
    return 64;
}
