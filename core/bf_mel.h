// SPDX-License-Identifier: GPL-3.0-only
// Log-mel spectrogram exactly as Beat This! computes it (torchaudio MelSpectrogram + log1p(1000 x)):
// 22050 Hz mono, periodic Hann window 1024, hop 441 (50 fps), centred frames with reflect padding, STFT magnitude
// scaled by 1/sqrt(1024), 128 Slaney-scale triangular filters (no area norm) from 30 to 11000 Hz.
#pragma once
#include <stddef.h>

#define BF_SR 22050
#define BF_HOP 441
#define BF_FPS 50
#define BF_NMELS 128

#ifdef __cplusplus
extern "C" {
#endif

typedef struct bf_mel bf_mel;

bf_mel *bf_mel_create(void);
void bf_mel_destroy(bf_mel *m);

// Frames produced for n samples: 1 + n / 441.
size_t bf_mel_frames(size_t n);
// x: n mono samples at 22050 Hz. out: bf_mel_frames(n) * 128 floats, frame-major (the model's (time, bins) layout).
// Returns 0 on success.
int bf_mel_compute(bf_mel *m, const float *x, size_t n, float *out);

#ifdef __cplusplus
}
#endif
