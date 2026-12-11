// SPDX-License-Identifier: GPL-3.0-only
// C port of Mochy-Music's CrossmixBars.kt (GPL-3.0); see bfl_bars.h for attribution and what was changed.

#include "bfl_bars.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

// Constants of the original, kept as they were.
#define HARMONY_WEIGHT 1.0f
// chords change on the three now and then, never as often as on the one
#define THREE_SHARE 0.35f
#define BACKBEAT_WEIGHT 0.6f
#define TEXTURE_WEIGHT 0.5f
#define ACCENT_WEIGHT 0.3f
// roughly two clear bars of contrary evidence before the count is allowed to jump
#define JUMP_COST 8.0f
// a section start has to change at least this much, summed over the series in their own spreads
#define MIN_SECTION_CHANGE 2.5f
// the smallest spread each series is measured in (db, bass share, brightness in hz, busyness)
static const float kSpreadFloors[4] = {1.0f, 0.02f, 150.0f, 0.02f};

typedef struct {
	int size;
	float *kick, *snap, *accent, *power, *low, *bright, *density, *chroma;
} beat_sound;

static int clampi(int x, int lo, int hi) { return x < lo ? lo : (x > hi ? hi : x); }

static float peak_near(const float *values, int n, int at) {
	float best = 0.f;
	for (int f = at - 2 < 0 ? 0 : at - 2; f <= (at + 2 > n - 1 ? n - 1 : at + 2); f++) if (values[f] > best) best = values[f];
	return best;
}

static void beat_sound_free(beat_sound *b) {
	free(b->kick); free(b->snap); free(b->accent); free(b->power); free(b->low); free(b->bright); free(b->density); free(b->chroma);
	memset(b, 0, sizeof(*b));
}

static int beat_sound_init(beat_sound *b, const int *beat_frames, int size, float period, const bfl_frames *fr) {
	memset(b, 0, sizeof(*b));
	b->size = size;
	b->kick = calloc(size, sizeof(float)); b->snap = calloc(size, sizeof(float)); b->accent = calloc(size, sizeof(float));
	b->power = calloc(size, sizeof(float)); b->low = calloc(size, sizeof(float)); b->bright = calloc(size, sizeof(float));
	b->density = calloc(size, sizeof(float)); b->chroma = calloc((size_t)size * 12, sizeof(float));
	if (!b->kick || !b->snap || !b->accent || !b->power || !b->low || !b->bright || !b->density || !b->chroma) { beat_sound_free(b); return -1; }
	int last = fr->n - 1;
	for (int i = 0; i < size; i++) {
		int at = clampi(beat_frames[i], 0, last);
		b->kick[i] = peak_near(fr->kick, fr->n, at);
		b->snap[i] = peak_near(fr->snap, fr->n, at);
		// how hard the beat lands in the bass, on a straight scale
		for (int f = at - 1 < 0 ? 0 : at - 1; f <= (at + 4 > last ? last : at + 4); f++) {
			float v = fr->rms[f] * sqrtf(fr->low_share[f]);
			if (v > b->accent[i]) b->accent[i] = v;
		}
		int until = i + 1 < size ? beat_frames[i + 1] : (int)lroundf((float)at + period);
		until = clampi(until, at + 1, last + 1);
		for (int f = at; f < until; f++) {
			b->power[i] += fr->rms[f] * fr->rms[f];
			b->low[i] += fr->low_share[f];
			b->bright[i] += fr->centroid_hz[f];
			b->density[i] += fr->onset[f];
			for (int k = 0; k < 12; k++) b->chroma[(size_t)i * 12 + k] += fr->chroma[(size_t)f * 12 + k];
		}
		float count = (float)(until - at);
		b->power[i] /= count; b->low[i] /= count; b->bright[i] /= count; b->density[i] /= count;
	}
	return 0;
}

static float cosine(const float *a, const float *b, int n) {
	float dot = 0.f, aa = 0.f, bb = 0.f;
	for (int k = 0; k < n; k++) { dot += a[k] * b[k]; aa += a[k] * a[k]; bb += b[k] * b[k]; }
	return (aa <= 0.f || bb <= 0.f) ? 1.f : dot / sqrtf(aa * bb);
}

static float std_dev(const float *v, int n) {
	if (n <= 0) return 0.f;
	double mean = 0.0, var = 0.0;
	for (int i = 0; i < n; i++) mean += v[i];
	mean /= n;
	for (int i = 0; i < n; i++) var += (v[i] - mean) * (v[i] - mean);
	return (float)sqrt(var / n);
}

static int is_peak(const float *v, int n, int at, int reach) {
	for (int i = at - reach < 0 ? 0 : at - reach; i <= (at + reach > n - 1 ? n - 1 : at + reach); i++) if (v[i] > v[at]) return 0;
	return 1;
}

// At each point, how far the average of each series moves between the window before and the window after, in that
// series' own spread.
static float *sound_change(const float *const *series, int n_series, int n, int window) {
	float *change = calloc(n > 0 ? n : 1, sizeof(float));
	double *prefix = malloc(sizeof(double) * (n + 1));
	if (!change || !prefix) { free(change); free(prefix); return NULL; }
	for (int s = 0; s < n_series; s++) {
		const float *values = series[s];
		float spread = std_dev(values, n);
		if (spread < kSpreadFloors[s]) spread = kSpreadFloors[s];
		prefix[0] = 0.0;
		for (int i = 0; i < n; i++) prefix[i + 1] = prefix[i] + values[i];
		for (int i = 0; i < n; i++) {
			int w = window < (i < n - i ? i : n - i) ? window : (i < n - i ? i : n - i);
			if (w < 2) continue;
			double before = (prefix[i] - prefix[i - w]) / w;
			double after = (prefix[i + w] - prefix[i]) / w;
			change[i] += (float)(fabs(after - before) / spread);
		}
	}
	free(prefix);
	return change;
}

// How far the chords move at each beat, the two beats before against the two after.
static float *harmony_change(const beat_sound *b) {
	int n = b->size;
	float *rooted = malloc(sizeof(float) * (size_t)n * 12);
	float *change = calloc(n, sizeof(float));
	if (!rooted || !change) { free(rooted); free(change); return NULL; }
	for (size_t i = 0; i < (size_t)n * 12; i++) rooted[i] = sqrtf(b->chroma[i]);   // so one loud note can't outweigh a chord
	float before[12], after[12];
	for (int i = 2; i < n - 1; i++) {
		for (int k = 0; k < 12; k++) {
			before[k] = rooted[(size_t)(i - 2) * 12 + k] + rooted[(size_t)(i - 1) * 12 + k];
			after[k] = rooted[(size_t)i * 12 + k] + rooted[(size_t)(i + 1) * 12 + k];
		}
		change[i] = 1.f - cosine(before, after, 12);
	}
	double sum = 0.0;
	for (int i = 0; i < n; i++) sum += change[i];
	float usual = (float)(sum / n);
	if (usual < 0.03f) usual = 0.03f;
	for (int i = 0; i < n; i++) change[i] /= usual;
	free(rooted);
	return change;
}

static float *texture_change(const beat_sound *b) {
	int n = b->size;
	float *decibels = malloc(sizeof(float) * n);
	float *out = calloc(n, sizeof(float));
	if (!decibels || !out) { free(decibels); free(out); return NULL; }
	for (int i = 0; i < n; i++) decibels[i] = (float)(10.0 * log10(b->power[i] + 1e-12));
	const float *series[4] = {decibels, b->low, b->bright, b->density};
	float *change = sound_change(series, 4, n, 4);
	if (!change) { free(decibels); free(out); return NULL; }
	for (int i = 0; i < n; i++) {
		if (change[i] >= MIN_SECTION_CHANGE && is_peak(change, n, i, 2)) {
			float v = change[i] - 1.5f;
			out[i] = v > 6.f ? 6.f : v;
		}
	}
	free(change); free(decibels);
	return out;
}

static const float *g_sort_key;
static int cmp_desc(const void *a, const void *b) {
	float x = g_sort_key[*(const int *)a], y = g_sort_key[*(const int *)b];
	return (x < y) - (x > y);
}
static int cmp_int(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

// Bars where a new section begins: the sound clearly changes between the four bars before and the four after.
static int section_starts(const int *bars, int count, const beat_sound *b, int **out_sections) {
	*out_sections = NULL;
	if (count < 8) return 0;
	float *power = calloc(count, sizeof(float)), *low = calloc(count, sizeof(float));
	float *bright = calloc(count, sizeof(float)), *density = calloc(count, sizeof(float)), *decibels = calloc(count, sizeof(float));
	int *order = malloc(sizeof(int) * count), *picked = malloc(sizeof(int) * count);
	int n_picked = 0;
	if (!power || !low || !bright || !density || !decibels || !order || !picked) goto fail;
	for (int bar = 0; bar < count; bar++) {
		int from = bars[bar];
		int to = bar + 1 < count ? bars[bar + 1] : (b->size < from + 4 ? b->size : from + 4);
		for (int i = from; i < to; i++) { power[bar] += b->power[i]; low[bar] += b->low[i]; bright[bar] += b->bright[i]; density[bar] += b->density[i]; }
		float beats_in_bar = (float)(to - from < 1 ? 1 : to - from);
		power[bar] /= beats_in_bar; low[bar] /= beats_in_bar; bright[bar] /= beats_in_bar; density[bar] /= beats_in_bar;
		decibels[bar] = (float)(10.0 * log10(power[bar] + 1e-12));
	}
	const float *series[4] = {decibels, low, bright, density};
	float *change = sound_change(series, 4, count, 4);
	if (!change) goto fail;
	int n_order = 0;
	for (int i = 2; i <= count - 2; i++) order[n_order++] = i;
	g_sort_key = change;
	qsort(order, n_order, sizeof(int), cmp_desc);
	for (int j = 0; j < n_order; j++) {
		int bar = order[j];
		if (change[bar] < MIN_SECTION_CHANGE) break;
		if (!is_peak(change, count, bar, 2)) continue;
		int near = 0;
		for (int k = 0; k < n_picked; k++) if (abs(picked[k] - bar) < 4) { near = 1; break; }
		if (!near) picked[n_picked++] = bar;
	}
	qsort(picked, n_picked, sizeof(int), cmp_int);
	free(change); free(power); free(low); free(bright); free(density); free(decibels); free(order);
	*out_sections = picked;
	return n_picked;
fail:
	free(power); free(low); free(bright); free(density); free(decibels); free(order); free(picked);
	return 0;
}

static int cmp_int_sorted(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

int bfl_find_bars(const int *beat_frames, int n_beats, const bfl_frames *fr, bfl_bar_result *out) {
	memset(out, 0, sizeof(*out));
	out->n_beats = n_beats;
	if (n_beats < 8 || fr->n <= 0) return 0;

	// median gap between beats
	int *gaps = malloc(sizeof(int) * (n_beats - 1));
	if (!gaps) return -1;
	for (int i = 0; i + 1 < n_beats; i++) gaps[i] = beat_frames[i + 1] - beat_frames[i];
	qsort(gaps, n_beats - 1, sizeof(int), cmp_int_sorted);
	float period = (float)(gaps[(n_beats - 1) / 2] < 1 ? 1 : gaps[(n_beats - 1) / 2]);
	free(gaps);

	beat_sound beats;
	if (beat_sound_init(&beats, beat_frames, n_beats, period, fr) != 0) return -1;
	int rc = -1;
	float *harmony = harmony_change(&beats), *texture = texture_change(&beats);
	float *fit = malloc(sizeof(float) * (size_t)n_beats * 4);
	// per-cue evidence for every position, for the diagnostics: [cue][beat*4 + position]
	float *cue_fit[4] = {NULL, NULL, NULL, NULL};
	for (int c = 0; c < 4; c++) cue_fit[c] = calloc((size_t)n_beats * 4, sizeof(float));
	float *back_score = malloc(sizeof(float) * 4);
	int *back = malloc(sizeof(int) * (size_t)n_beats * 4);
	if (!harmony || !texture || !fit || !cue_fit[0] || !cue_fit[1] || !cue_fit[2] || !cue_fit[3] || !back_score || !back) goto done;

	// kick and snare on one shared scale, so a song with no snare doesn't get its hiss blown up into a backbeat
	double kick_avg = 0.0, snap_avg = 0.0, accent_avg = 0.0;
	for (int i = 0; i < n_beats; i++) { kick_avg += beats.kick[i]; snap_avg += beats.snap[i]; accent_avg += beats.accent[i]; }
	kick_avg /= n_beats; snap_avg /= n_beats; accent_avg /= n_beats;
	float drum_scale = 2.f / (float)fmax(1e-6, kick_avg + snap_avg);
	float accent_scale = 1.f / (float)fmax(1e-9, accent_avg);
	for (int i = 0; i < n_beats; i++) {
		float bb = (beats.kick[i] - beats.snap[i]) * drum_scale;
		bb = (bb < -2.f ? -2.f : (bb > 2.f ? 2.f : bb)) * BACKBEAT_WEIGHT;
		float one_h = HARMONY_WEIGHT * harmony[i], one_t = TEXTURE_WEIGHT * texture[i], one_a = ACCENT_WEIGHT * beats.accent[i] * accent_scale;
		float one = one_h + one_t + one_a;
		fit[i * 4] = one + bb;
		fit[i * 4 + 1] = -bb;
		fit[i * 4 + 2] = HARMONY_WEIGHT * THREE_SHARE * harmony[i] + bb;
		fit[i * 4 + 3] = -bb;
		cue_fit[0][i * 4] = bb; cue_fit[0][i * 4 + 1] = -bb; cue_fit[0][i * 4 + 2] = bb; cue_fit[0][i * 4 + 3] = -bb;
		cue_fit[1][i * 4] = one_h; cue_fit[1][i * 4 + 2] = HARMONY_WEIGHT * THREE_SHARE * harmony[i];
		cue_fit[2][i * 4] = one_t;
		cue_fit[3][i * 4] = one_a;
	}

	// four-state Viterbi: each beat's place in its bar; the count only jumps once the evidence has built up
	float score[4], next[4];
	for (int k = 0; k < 4; k++) score[k] = fit[k];
	for (int i = 1; i < n_beats; i++) {
		int step = (int)lroundf((float)(beat_frames[i] - beat_frames[i - 1]) / period);
		if (step < 1) step = 1;
		int leader = 0;
		for (int k = 1; k < 4; k++) if (score[k] > score[leader]) leader = k;
		float jump = score[leader] - JUMP_COST;
		for (int k = 0; k < 4; k++) {
			int from = (((k - step) % 4) + 4) % 4;
			int kept = score[from] >= jump;
			next[k] = (kept ? score[from] : jump) + fit[i * 4 + k];
			back[i * 4 + k] = kept ? from : leader;
		}
		memcpy(score, next, sizeof(score));
	}
	out->position = malloc(n_beats);
	if (!out->position) goto done;
	int state = 0;
	for (int k = 1; k < 4; k++) if (score[k] > score[state]) state = k;
	for (int i = n_beats - 1; i >= 0; i--) {
		out->position[i] = (unsigned char)state;
		if (i > 0) state = back[i * 4 + state];
	}

	out->bars = malloc(sizeof(int) * n_beats);
	if (!out->bars) goto done;
	for (int i = 0; i < n_beats; i++) if (out->position[i] == 0) out->bars[out->n_bars++] = i;
	out->n_sections = section_starts(out->bars, out->n_bars, &beats, &out->sections);

	// diagnostics: the evidence for "the first bar starts on beat g" overall and per cue
	for (int g = 0; g < 4; g++) {
		for (int i = 0; i < n_beats; i++) {
			int pos = (((i - g) % 4) + 4) % 4;
			out->phase_total[g] += fit[i * 4 + pos];
			for (int c = 0; c < 4; c++) out->cue_total[c][g] += cue_fit[c][i * 4 + pos];
		}
	}
	rc = 0;
done:
	free(harmony); free(texture); free(fit); free(back_score); free(back);
	for (int c = 0; c < 4; c++) free(cue_fit[c]);
	beat_sound_free(&beats);
	if (rc != 0) bfl_bar_result_free(out);
	return rc;
}

void bfl_bar_result_free(bfl_bar_result *r) {
	free(r->position); free(r->bars); free(r->sections);
	memset(r, 0, sizeof(*r));
}
