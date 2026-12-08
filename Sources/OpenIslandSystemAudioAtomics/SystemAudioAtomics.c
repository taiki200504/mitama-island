#include <SystemAudioAtomics.h>

#include <stdatomic.h>

void sa_atomic_u64_init(uint64_t *value, uint64_t initial) {
    atomic_init((_Atomic uint64_t *)value, initial);
}

uint64_t sa_atomic_u64_load(const uint64_t *value) {
    return atomic_load_explicit((_Atomic const uint64_t *)value, memory_order_acquire);
}

void sa_atomic_u64_store(uint64_t *value, uint64_t new_value) {
    atomic_store_explicit((_Atomic uint64_t *)value, new_value, memory_order_release);
}

bool sa_atomic_u64_compare_exchange_weak(uint64_t *value, uint64_t *expected, uint64_t desired) {
    return atomic_compare_exchange_weak_explicit(
        (_Atomic uint64_t *)value,
        expected,
        desired,
        memory_order_release,
        memory_order_relaxed
    );
}

void sa_atomic_bool_init(bool *value, bool initial) {
    atomic_init((_Atomic bool *)value, initial);
}

bool sa_atomic_bool_load(const bool *value) {
    return atomic_load_explicit((_Atomic const bool *)value, memory_order_relaxed);
}

void sa_atomic_bool_store(bool *value, bool new_value) {
    atomic_store_explicit((_Atomic bool *)value, new_value, memory_order_relaxed);
}