#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* A microphone fed by the viewer (16 kHz, mono, signed 16-bit little endian).
 * `owner` identifies the session: while one is sending, others are ignored. */

/* False if this computer has no way to present the sound as a microphone. On macOS that
 * takes a loopback audio driver (BlackHole). */
bool tr_mic_available(void);
void tr_mic_write(const void *owner, const uint8_t *pcm_le, size_t samples);
void tr_mic_stop(const void *owner);
void tr_mic_shutdown(void);

#ifdef __cplusplus
}
#endif
