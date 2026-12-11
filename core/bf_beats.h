// SPDX-License-Identifier: GPL-3.0-only
// Beat This! around the model: the piece is cut into 30 s chunks (1500 frames, 6-frame borders discarded, earlier
// chunks win overlaps), and the "minimal" postprocessor turns the logits into beat and downbeat times.
// A transition only uses the start of a song (as the incoming one) and its end (as the outgoing one), so a long song is
// run through the model only over its first and last BF_WINDOW_CHUNKS chunks (about 89 s each).
#pragma once
#include <stddef.h>

#define BF_CHUNK 1500
#define BF_BORDER 6
#define BF_WINDOW_CHUNKS 3

#ifdef __cplusplus
extern "C" {
#endif

// Runs the model on `count` chunks at once: spect is count x BF_CHUNK x 128 (frame-major); fills count x BF_CHUNK
// beat and downbeat logits. Returns 0 on success.
typedef int (*bf_model_fn)(void *ctx, const float *spect, int count, float *beat, float *downbeat);

// Logits (frames entries each, caller allocates; frames the model did not see get -1000). windowed: only the first and
// last BF_WINDOW_CHUNKS chunks of a longer piece. *head_end / *tail_start (seconds) bound what was analysed: beats
// exist in [0, head_end) and [tail_start, end); a whole piece gives head_end = its length, tail_start = 0.
// Returns 0 on success.
int bf_beats_logits(const float *mel, size_t frames, int windowed, bf_model_fn model, void *ctx, float *beat, float *downbeat,
                     double *head_end, double *tail_start);

// Minimal postprocessing. *beats / *downbeats are malloc'ed (seconds, ascending); caller frees. Returns 0 on success.
int bf_beats_peaks(const float *beat, const float *downbeat, size_t frames,
                    double **beats, size_t *nbeats, double **downbeats, size_t *ndownbeats);

#ifdef __cplusplus
}
#endif
