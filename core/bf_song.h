// SPDX-License-Identifier: GPL-3.0-only
// What the analysis keeps per song (and what the cache stores): Beat This! beats/downbeats and a level envelope.
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
	double duration;          // seconds
	double *beats;            // seconds, ascending
	size_t nbeats;
	double *downbeats;        // seconds, ascending, each one also a beat
	size_t ndownbeats;
	float *energy;            // mean square of the 22050 Hz mono signal per 441-sample hop (50 per second)
	size_t nenergy;
	double head_end;          // beats are known in [0, head_end) and [tail_start, duration): the model saw only the start
	double tail_start;        // and the end of a long song (bf_beats.h); a whole song has duration and 0
	double *vocals;           // sung spans as start, end pairs (seconds, ascending): Apple's vocalActivity, "medium" or
	size_t nvocals;           // stronger; nvocals counts spans (2 values each)
	int vocals_known;         // 1 when the spans come from an analysis (none sung = an instrumental), 0 when unknown
} bf_song;

void bf_song_free(bf_song *s);   // frees the arrays, not s

// Mean-square level of [t0, t1) in dB (10 log10), from the energy envelope (20 ms resolution).
double bf_song_db(const bf_song *s, double t0, double t1);

#ifdef __cplusplus
}
#endif
