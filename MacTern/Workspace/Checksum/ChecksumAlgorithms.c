#include "ChecksumAlgorithms.h"
#include <dispatch/dispatch.h>
#include <libkern/OSByteOrder.h>
#include <string.h>

uint64_t mactern_crc64_update(uint64_t crc, const uint8_t *bytes, size_t length) {
    // Reflected CRC-64/XZ polynomial, also used by 7-Zip.
    static uint64_t table[256];
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        for (unsigned index = 0; index < 256; ++index) {
            uint64_t entry = index;
            for (unsigned bit = 0; bit < 8; ++bit) {
                entry = (entry >> 1) ^ ((entry & 1) ? UINT64_C(0xC96C5795D7870F42) : 0);
            }
            table[index] = entry;
        }
    });
    for (size_t index = 0; index < length; ++index) {
        crc = table[(uint8_t)(crc ^ bytes[index])] ^ (crc >> 8);
    }
    return crc;
}

// Seed-zero XXH64, as specified in https://github.com/Cyan4973/xxHash/blob/dev/doc/xxhash_spec.md
static const uint64_t prime1 = UINT64_C(0x9E3779B185EBCA87);
static const uint64_t prime2 = UINT64_C(0xC2B2AE3D27D4EB4F);
static const uint64_t prime3 = UINT64_C(0x165667B19E3779F9);
static const uint64_t prime4 = UINT64_C(0x85EBCA77C2B2AE63);
static const uint64_t prime5 = UINT64_C(0x27D4EB2F165667C5);

static uint64_t read64(const uint8_t *bytes) {
    uint64_t word;
    memcpy(&word, bytes, sizeof(word));
    return OSSwapLittleToHostInt64(word);
}

static uint32_t read32(const uint8_t *bytes) {
    uint32_t word;
    memcpy(&word, bytes, sizeof(word));
    return OSSwapLittleToHostInt32(word);
}

static uint64_t rotateLeft(uint64_t value, unsigned count) {
    return (value << count) | (value >> (64 - count));
}

static uint64_t xxhRound(uint64_t lane, uint64_t word) {
    return rotateLeft(lane + word * prime2, 31) * prime1;
}

static void xxhStripe(MacTernXXH64 *state, const uint8_t *bytes) {
    for (unsigned lane = 0; lane < 4; ++lane) {
        state->lanes[lane] = xxhRound(state->lanes[lane], read64(bytes + lane * 8));
    }
}

void mactern_xxh64_init(MacTernXXH64 *state) {
    *state = (MacTernXXH64){ .lanes = {prime1 + prime2, prime2, 0, 0 - prime1} };
}

void mactern_xxh64_update(MacTernXXH64 *state, const uint8_t *bytes, size_t length) {
    const size_t stripeSize = sizeof(state->tail);
    state->length += length;
    if (state->tailLength != 0) {
        size_t needed = stripeSize - state->tailLength;
        size_t copied = length < needed ? length : needed;
        memcpy(state->tail + state->tailLength, bytes, copied);
        state->tailLength += copied;
        if (state->tailLength < stripeSize) {
            return;
        }
        xxhStripe(state, state->tail);
        bytes += copied;
        length -= copied;
    }
    while (length >= stripeSize) {
        xxhStripe(state, bytes);
        bytes += stripeSize;
        length -= stripeSize;
    }
    memcpy(state->tail, bytes, length);
    state->tailLength = length;
}

uint64_t mactern_xxh64_digest(const MacTernXXH64 *state) {
    uint64_t hash = prime5;
    if (state->length >= sizeof(state->tail)) {
        hash = rotateLeft(state->lanes[0], 1) + rotateLeft(state->lanes[1], 7)
             + rotateLeft(state->lanes[2], 12) + rotateLeft(state->lanes[3], 18);
        for (unsigned lane = 0; lane < 4; ++lane) {
            hash = (hash ^ xxhRound(0, state->lanes[lane])) * prime1 + prime4;
        }
    }
    hash += state->length;
    const uint8_t *tail = state->tail;
    size_t length = state->tailLength;
    while (length >= 8) {
        hash = rotateLeft(hash ^ xxhRound(0, read64(tail)), 27) * prime1 + prime4;
        tail += 8;
        length -= 8;
    }
    if (length >= 4) {
        hash = rotateLeft(hash ^ (read32(tail) * prime1), 23) * prime2 + prime3;
        tail += 4;
        length -= 4;
    }
    while (length > 0) {
        hash = rotateLeft(hash ^ (*tail++ * prime5), 11) * prime1;
        --length;
    }
    hash = (hash ^ (hash >> 33)) * prime2;
    hash = (hash ^ (hash >> 29)) * prime3;
    return hash ^ (hash >> 32);
}
