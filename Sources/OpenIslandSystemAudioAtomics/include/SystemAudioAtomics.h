#pragma once

#include <stdbool.h>
#include <stdint.h>

void sa_atomic_u64_init(uint64_t *value, uint64_t initial);
uint64_t sa_atomic_u64_load(const uint64_t *value);
void sa_atomic_u64_store(uint64_t *value, uint64_t new_value);
bool sa_atomic_u64_compare_exchange_weak(uint64_t *value, uint64_t *expected, uint64_t desired);

void sa_atomic_bool_init(bool *value, bool initial);
bool sa_atomic_bool_load(const bool *value);
void sa_atomic_bool_store(bool *value, bool new_value);