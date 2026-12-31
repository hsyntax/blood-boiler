// Best-effort Linux user keyring storage. No secrets in key descriptions,
// command lines, logs or files. Restricted containers may deny these syscalls.
#define _GNU_SOURCE
#include <linux/keyctl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/syscall.h>
#include <unistd.h>

// Only the owner can view, read, search and link the published entry.
#define USER_ONLY 0x001b0000U

uint64_t boiler_key_read(const char *name, unsigned char *body, size_t capacity) {
    long id = syscall(SYS_keyctl, KEYCTL_SEARCH, KEY_SPEC_USER_KEYRING, "user", name, 0);
    if (id < 0) return 0;
    char info[256];
    long size = syscall(SYS_keyctl, KEYCTL_DESCRIBE, id, info, sizeof info);
    unsigned uid, perm;
    if (size <= 0 || (size_t)size > sizeof info ||
        sscanf(info, "user;%u;%*u;%x;", &uid, &perm) != 2 ||
        uid != geteuid() || perm != USER_ONLY) return 0;
    long n = syscall(SYS_keyctl, KEYCTL_READ, id, body, capacity);
    return n > 0 && (size_t)n <= capacity ? (uint64_t)n : 0;
}

void boiler_key_store(const char *name, const unsigned char *body, size_t len, uint64_t ttl) {
    if (!ttl || ttl > 300) return;
    // Stage privately. Publish only after setting owner-only permissions
    // and an expiry, even if another wrapper is refreshing the same role.
    long id = syscall(SYS_add_key, "user", name, body, len, KEY_SPEC_PROCESS_KEYRING);
    if (id < 0) return;
    if (syscall(SYS_keyctl, KEYCTL_SET_TIMEOUT, id, ttl) == 0 &&
        syscall(SYS_keyctl, KEYCTL_SETPERM, id, USER_ONLY) == 0)
        syscall(SYS_keyctl, KEYCTL_LINK, id, KEY_SPEC_USER_KEYRING);
    syscall(SYS_keyctl, KEYCTL_UNLINK, id, KEY_SPEC_PROCESS_KEYRING);
}
