#pragma once

/* Jitter buffer between the network thread (one writer) and PipeWire (one reader). */
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define TR_MIC_RATE     16000u
#define TR_MIC_SLOTS    32768u                   /* 2 s */
#define TR_MIC_START    (TR_MIC_RATE * 60 / 1000)  /* collect this much before playing */
#define TR_MIC_TARGET   (TR_MIC_RATE * 120 / 1000) /* above this, leave out silence */
#define TR_MIC_MAX      (TR_MIC_RATE * 600 / 1000) /* above this, skip ahead */
#define TR_MIC_BLOCK    160u
#define TR_MIC_QUIET    300

typedef struct {
    _Atomic int16_t slot[TR_MIC_SLOTS];
    atomic_uint_fast64_t written;
    uint64_t read;
    bool playing;
} tr_mic_buffer_t;

/* Only while nothing reads. */
static inline void tr_mic_buffer_reset(tr_mic_buffer_t *b) {
    atomic_store(&b->written, 0);
    b->read = 0;
    b->playing = false;
}

static inline void tr_mic_buffer_write(tr_mic_buffer_t *b, const uint8_t *pcm_le, size_t n) {
    uint64_t w = atomic_load_explicit(&b->written, memory_order_relaxed);
    for (size_t i = 0; i < n; i++) {
        const int16_t v = (int16_t)(uint16_t)(pcm_le[i * 2] | (pcm_le[i * 2 + 1] << 8));
        atomic_store_explicit(&b->slot[(w + i) % TR_MIC_SLOTS], v, memory_order_relaxed);
    }
    atomic_store_explicit(&b->written, w + n, memory_order_release);
}

static inline int16_t tr_mic_buffer_at(tr_mic_buffer_t *b, uint64_t pos) {
    return atomic_load_explicit(&b->slot[pos % TR_MIC_SLOTS], memory_order_relaxed);
}

static inline bool tr_mic_buffer_quiet(tr_mic_buffer_t *b) {
    for (uint64_t i = 0; i < TR_MIC_BLOCK; i++) {
        const int v = tr_mic_buffer_at(b, b->read + i);
        if (v > TR_MIC_QUIET || v < -TR_MIC_QUIET) return false;
    }
    return true;
}

/* Always fills `out`; silence stands in for sound that has not arrived. */
static inline void tr_mic_buffer_read(tr_mic_buffer_t *b, int16_t *out, size_t n) {
    const uint64_t w = atomic_load_explicit(&b->written, memory_order_acquire);
    if (w - b->read > TR_MIC_MAX) b->read = w - TR_MIC_TARGET;
    if (w - b->read > TR_MIC_TARGET + n && tr_mic_buffer_quiet(b)) b->read += TR_MIC_BLOCK;

    if (!b->playing && w - b->read >= TR_MIC_START) b->playing = true;
    size_t have = b->playing ? (size_t)(w - b->read) : 0;
    if (have > n) have = n;
    for (size_t i = 0; i < have; i++) out[i] = tr_mic_buffer_at(b, b->read + i);
    b->read += have;
    if (have < n) {
        memset(out + have, 0, (n - have) * sizeof(*out));
        b->playing = false;
    }
}
