#ifndef MUMBO_ATOMICS_H
#define MUMBO_ATOMICS_H

#include <stdatomic.h>
#include <stdint.h>
#include <time.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    _Atomic uint32_t value;
} mumbo_atomic_u32_t;

typedef struct {
    _Atomic uint64_t value;
} mumbo_atomic_u64_t;

static inline void mumbo_atomic_u32_init(mumbo_atomic_u32_t *a, uint32_t v) {
    atomic_init(&a->value, v);
}

static inline uint32_t mumbo_atomic_u32_load_relaxed(const mumbo_atomic_u32_t *a) {
    return atomic_load_explicit(&a->value, memory_order_relaxed);
}

static inline uint32_t mumbo_atomic_u32_load_acquire(const mumbo_atomic_u32_t *a) {
    return atomic_load_explicit(&a->value, memory_order_acquire);
}

static inline void mumbo_atomic_u32_store_relaxed(mumbo_atomic_u32_t *a, uint32_t v) {
    atomic_store_explicit(&a->value, v, memory_order_relaxed);
}

static inline void mumbo_atomic_u32_store_release(mumbo_atomic_u32_t *a, uint32_t v) {
    atomic_store_explicit(&a->value, v, memory_order_release);
}

static inline uint32_t mumbo_atomic_u32_exchange_acq_rel(mumbo_atomic_u32_t *a, uint32_t desired) {
    return atomic_exchange_explicit(&a->value, desired, memory_order_acq_rel);
}

static inline void mumbo_atomic_u64_init(mumbo_atomic_u64_t *a, uint64_t v) {
    atomic_init(&a->value, v);
}

static inline uint64_t mumbo_atomic_u64_load_relaxed(const mumbo_atomic_u64_t *a) {
    return atomic_load_explicit(&a->value, memory_order_relaxed);
}

static inline uint64_t mumbo_atomic_u64_load_acquire(const mumbo_atomic_u64_t *a) {
    return atomic_load_explicit(&a->value, memory_order_acquire);
}

static inline void mumbo_atomic_u64_store_relaxed(mumbo_atomic_u64_t *a, uint64_t v) {
    atomic_store_explicit(&a->value, v, memory_order_relaxed);
}

static inline void mumbo_atomic_u64_store_release(mumbo_atomic_u64_t *a, uint64_t v) {
    atomic_store_explicit(&a->value, v, memory_order_release);
}

static inline uint64_t mumbo_atomic_u64_fetch_add_relaxed(mumbo_atomic_u64_t *a, uint64_t delta) {
    return atomic_fetch_add_explicit(&a->value, delta, memory_order_relaxed);
}

static inline void mumbo_atomic_u64_fetch_max_relaxed(mumbo_atomic_u64_t *a, uint64_t candidate) {
    uint64_t current = atomic_load_explicit(&a->value, memory_order_relaxed);
    while (candidate > current) {
        if (atomic_compare_exchange_weak_explicit(
                &a->value,
                &current,
                candidate,
                memory_order_relaxed,
                memory_order_relaxed)) {
            break;
        }
    }
}

static inline uint64_t mumbo_monotonic_now_ns(void) {
#if defined(__APPLE__)
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return ((uint64_t)ts.tv_sec * 1000000000ULL) + (uint64_t)ts.tv_nsec;
#endif
}

#ifdef __cplusplus
}
#endif

#endif /* MUMBO_ATOMICS_H */
