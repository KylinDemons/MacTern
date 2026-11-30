#pragma once

#include <stddef.h>
#include <stdint.h>
#include "BLAKE2/blake2.h"
#include "TinySHA3/sha3.h"

uint64_t mactern_crc64_update(uint64_t crc, const uint8_t *bytes, size_t length);

typedef struct {
    uint64_t lanes[4];
    uint64_t length;
    uint8_t tail[32];
    size_t tailLength;
} MacTernXXH64;

void mactern_xxh64_init(MacTernXXH64 *state);
void mactern_xxh64_update(MacTernXXH64 *state, const uint8_t *bytes, size_t length);
uint64_t mactern_xxh64_digest(const MacTernXXH64 *state);
