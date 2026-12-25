// Functions of the system library that came after iOS 16. Unreal Engine (Tesla) takes every lock with the first one, without asking
// whether it is there.
#include <errno.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stddef.h>
#include <stdint.h>

#define EXPORT __attribute__((visibility("default")))

// The flag asks a waiting thread to spin first. It changes how long the wait takes, not what it does.
EXPORT void os_unfair_lock_lock_with_flags(os_unfair_lock_t lock, uint32_t flags) {
    (void)flags;
    os_unfair_lock_lock(lock);
}

// os_sync_wait_on_address and its kind (iOS 17.4) are a public face of these calls.
extern int __ulock_wait2(uint32_t operation, void *address, uint64_t value, uint64_t timeout, uint64_t value2);
extern int __ulock_wake(uint32_t operation, void *address, uint64_t value);
enum { WAIT = 1, WAIT_SHARED = 3, WAIT64 = 5, WAIT64_SHARED = 6, WAKE_ALL = 0x100, CLOCK_MACH = 32 };

static uint32_t operationFor(void *address, size_t size, uint32_t flags) {
    if (!address || (size != 4 && size != 8) || ((uintptr_t)address & (size - 1)) || (flags & ~1u)) { errno = EINVAL; return 0; }
    return size == 4 ? (flags ? WAIT_SHARED : WAIT) : flags ? WAIT64_SHARED : WAIT64;
}

EXPORT int os_sync_wait_on_address(void *address, uint64_t value, size_t size, uint32_t flags) {
    const uint32_t operation = operationFor(address, size, flags);
    return operation ? __ulock_wait2(operation, address, value, 0, 0) : -1;
}
EXPORT int os_sync_wait_on_address_with_deadline(void *address, uint64_t value, size_t size, uint32_t flags, uint32_t clock, uint64_t deadline) {
    const uint32_t operation = operationFor(address, size, flags);
    if (!operation) return -1;
    if (clock != CLOCK_MACH || !deadline) { errno = EINVAL; return -1; }
    const uint64_t now = mach_absolute_time();
    if (now >= deadline) { errno = ETIMEDOUT; return -1; }
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    const uint64_t left = (uint64_t)((__uint128_t)(deadline - now) * base.numer / base.denom);
    return __ulock_wait2(operation, address, value, left ? left : 1, 0);
}
EXPORT int os_sync_wait_on_address_with_timeout(void *address, uint64_t value, size_t size, uint32_t flags, uint32_t clock, uint64_t nanoseconds) {
    const uint32_t operation = operationFor(address, size, flags);
    if (!operation) return -1;
    if (clock != CLOCK_MACH || !nanoseconds) { errno = EINVAL; return -1; }
    return __ulock_wait2(operation, address, value, nanoseconds, 0);
}
EXPORT int os_sync_wake_by_address_any(void *address, size_t size, uint32_t flags) {
    const uint32_t operation = operationFor(address, size, flags);
    return operation ? __ulock_wake(operation, address, 0) : -1;
}
EXPORT int os_sync_wake_by_address_all(void *address, size_t size, uint32_t flags) {
    const uint32_t operation = operationFor(address, size, flags);
    return operation ? __ulock_wake(operation | WAKE_ALL, address, 0) : -1;
}
