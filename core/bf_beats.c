// SPDX-License-Identifier: GPL-3.0-only
#include "bf_beats.h"
#include "bf_mel.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

int bf_beats_logits(const float *mel, size_t frames, int windowed, bf_model_fn model, void *ctx, float *beat, float *downbeat,
                     double *head_end, double *tail_start) {
	if (!mel || !frames || !model || !beat || !downbeat) return -1;
	const long n = (long)frames, step = BF_CHUNK - 2 * BF_BORDER;
	// beat_this.inference.split_piece(avoid_short_end=True)
	long count = 0;
	for (long s = -BF_BORDER; s < n - BF_BORDER; s += step) count++;
	if (count < 2 * BF_WINDOW_CHUNKS + 1) windowed = 0;   // the windows would cover (nearly) all of it anyway
	if (windowed) count = 2 * BF_WINDOW_CHUNKS;
	long *starts = malloc(sizeof(long) * (size_t)count);
	float *in = calloc((size_t)count * BF_CHUNK * BF_NMELS, sizeof(float));   // zero padding: left border, short piece
	float *ob = malloc(sizeof(float) * (size_t)count * BF_CHUNK), *od = malloc(sizeof(float) * (size_t)count * BF_CHUNK);
	if (!starts || !in || !ob || !od) { free(starts); free(in); free(ob); free(od); return -1; }
	if (windowed) {   // the head on the usual grid, the tail on a grid ending at the last frame
		for (int k = 0; k < BF_WINDOW_CHUNKS; k++) {
			starts[k] = -BF_BORDER + k * step;
			starts[count - 1 - k] = n - (BF_CHUNK - BF_BORDER) - k * step;
		}
	} else {
		count = 0;
		for (long s = -BF_BORDER; s < n - BF_BORDER; s += step) starts[count++] = s;
		if (n > step) starts[count - 1] = n - (BF_CHUNK - BF_BORDER);
	}
	for (long c = 0; c < count; c++)
		for (long i = 0; i < BF_CHUNK; i++) {
			long f = starts[c] + i;
			if (f >= 0 && f < n) memcpy(in + ((size_t)c * BF_CHUNK + i) * BF_NMELS, mel + f * BF_NMELS, sizeof(float) * BF_NMELS);
		}
	for (size_t i = 0; i < frames; i++) beat[i] = downbeat[i] = -1000.0f;
	int rc = model(ctx, in, (int)count, ob, od);
	// keep_first: later chunks first, so earlier ones overwrite the overlaps
	for (long c = count - 1; c >= 0 && rc == 0; c--)
		for (long i = BF_BORDER; i < BF_CHUNK - BF_BORDER; i++) {
			long f = starts[c] + i;
			if (f >= 0 && f < n) { beat[f] = ob[(size_t)c * BF_CHUNK + i]; downbeat[f] = od[(size_t)c * BF_CHUNK + i]; }
		}
	double whole = (double)n / BF_FPS;
	if (head_end) *head_end = windowed ? (double)(starts[BF_WINDOW_CHUNKS - 1] + BF_CHUNK - BF_BORDER) / BF_FPS : whole;
	if (tail_start) *tail_start = windowed ? (double)(starts[count - BF_WINDOW_CHUNKS] + BF_BORDER) / BF_FPS : 0;
	free(starts); free(in); free(ob); free(od);
	return rc;
}

// frames that are the maximum of their +/- 3 frame neighbourhood and above logit 0, adjacent ones averaged
static size_t peaks(const float *x, long n, double *out) {
	size_t k = 0;
	double p = -1; int c = 0;
	for (long i = 0; i < n; i++) {
		if (!(x[i] > 0)) continue;
		int is_max = 1;
		for (long j = i - 3; j <= i + 3 && is_max; j++) if (j >= 0 && j < n && x[j] > x[i]) is_max = 0;
		if (!is_max) continue;
		// deduplicate_peaks(width=1): running mean over a group of frames each <= 1 apart
		if (c && i - p <= 1) { c++; p += (i - p) / c; }
		else { if (c) out[k++] = p; p = (double)i; c = 1; }
	}
	if (c) out[k++] = p;
	return k;
}

static int cmp_double(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}

int bf_beats_peaks(const float *beat, const float *downbeat, size_t frames,
                    double **beats, size_t *nbeats, double **downbeats, size_t *ndownbeats) {
	double *b = malloc(sizeof(double) * (frames + 1)), *d = malloc(sizeof(double) * (frames + 1));
	if (!b || !d) { free(b); free(d); return -1; }
	size_t nb = peaks(beat, (long)frames, b), nd = peaks(downbeat, (long)frames, d);
	for (size_t i = 0; i < nb; i++) b[i] /= BF_FPS;
	for (size_t i = 0; i < nd; i++) d[i] /= BF_FPS;
	if (nb) {   // each downbeat moves to the nearest beat (first one on a tie), duplicates removed
		for (size_t i = 0; i < nd; i++) {
			size_t best = 0;
			for (size_t j = 1; j < nb; j++) if (fabs(b[j] - d[i]) < fabs(b[best] - d[i])) best = j;
			d[i] = b[best];
		}
		qsort(d, nd, sizeof(double), cmp_double);
		size_t u = 0;
		for (size_t i = 0; i < nd; i++) if (u == 0 || d[i] != d[u - 1]) d[u++] = d[i];
		nd = u;
	}
	*beats = b; *nbeats = nb; *downbeats = d; *ndownbeats = nd;
	return 0;
}
