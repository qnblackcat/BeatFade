// SPDX-License-Identifier: GPL-3.0-only
#include "bf_plan.h"
#include <math.h>
#include <stdlib.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#define MAX_SPEEDUP 1.10
#define MAX_SLOWDOWN 0.93
#define MAX_OVERLAP 30.0       // incoming-in to bass swap; the ring-out tail adds ~5 s -> seam <= 35 s
#define DEFAULT_OVERLAP 16.0   // when the incoming has no quiet intro to fill the overlap
#define LAST_BAR_DB -15.0      // last bar of the outgoing = last bar within 15 dB of its loud level
#define DROP_DB -4.0           // incoming drop = first point where the next 4 s are within 4 dB of its loud level
#define MIN_INTRO 8.0          // an intro shorter than this is treated as "no intro"
#define LOUD_END_DB -4.0       // beat-match: outgoing loud part = bars within 4 dB of its loud level
#define EASE_BARS 4            // beat-match: incoming eases back to its own tempo over its last 4 intro bars
#define GRID_AFTER_DROP 30.0   // beat-match: the incoming bar grid is fitted up to 30 s past its drop

static int cmp_double(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}

static double median(double *v, size_t n) {   // sorts v
	qsort(v, n, sizeof(double), cmp_double);
	return n % 2 ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

// numpy.percentile (linear)
static double percentile(double *v, size_t n, double q) {
	qsort(v, n, sizeof(double), cmp_double);
	double pos = q / 100.0 * (double)(n - 1);
	size_t i = (size_t)floor(pos);
	return i + 1 < n ? v[i] + (v[i + 1] - v[i]) * (pos - (double)i) : v[n - 1];
}

// Typical interval between events in [t0, t1]: median, then the mean of the intervals within 10 % of it.
static double robust_period(const double *t, size_t n, double t0, double t1) {
	size_t i0 = 0, i1 = 0;
	while (i0 < n && t[i0] < t0) i0++;
	i1 = i0;
	while (i1 < n && t[i1] <= t1) i1++;
	if (i1 - i0 < 6) { i0 = 0; i1 = n; }
	size_t m = i1 - i0 - 1;
	double *d = malloc(sizeof(double) * m), *s = malloc(sizeof(double) * m);
	for (size_t i = 0; i < m; i++) d[i] = s[i] = t[i0 + i + 1] - t[i0 + i];
	double med = median(s, m), acc = 0;
	size_t k = 0;
	for (size_t i = 0; i < m; i++) if (fabs(d[i] - med) < 0.1 * med) { acc += d[i]; k++; }
	free(d); free(s);
	return k ? acc / (double)k : med;
}

static double fold_bar(double bar) {   // 4/4 bar folded into 86..172 BPM
	while (bar > 240.0 / 86) bar /= 2;
	while (bar <= 240.0 / 172) bar *= 2;
	return bar;
}

static double beat_period(const double *beats, size_t n, double t0, double t1) {
	double ibi = robust_period(beats, n, t0, t1);
	while (60 / ibi < 86) ibi /= 2;
	while (60 / ibi >= 172) ibi *= 2;
	return ibi;
}

// Fit bar lines (phase + k * bar) to the downbeats in [t0, t1]; downbeats on every 2nd bar still fit.
static void bar_grid(const double *db, size_t n, double bar, double t0, double t1, double *bar_out, double *ph_out) {
	double c = 0, s = 0;
	size_t cnt = 0;
	for (size_t i = 0; i < n; i++) if (db[i] >= t0 && db[i] <= t1) { c += cos(2 * M_PI * db[i] / bar); s += sin(2 * M_PI * db[i] / bar); cnt++; }
	double ph = atan2(s / (cnt ? cnt : 1), c / (cnt ? cnt : 1)) / (2 * M_PI) * bar;   // circular mean phase
	for (int it = 0; it < 2; it++) {
		double sk = 0, sd = 0, skk = 0, skd = 0;
		size_t keep = 0;
		for (size_t i = 0; i < n; i++) {
			if (db[i] < t0 || db[i] > t1) continue;
			double k = round((db[i] - ph) / bar), res = db[i] - (ph + k * bar);
			if (fabs(res) < 0.15 * bar) { sk += k; sd += db[i]; skk += k * k; skd += k * db[i]; keep++; }
		}
		if (keep >= 4) {   // least squares line (numpy.polyfit degree 1)
			double den = (double)keep * skk - sk * sk;
			if (den != 0) { bar = ((double)keep * skd - sk * sd) / den; ph = (sd - bar * sk) / (double)keep; }
		}
	}
	*bar_out = bar; *ph_out = ph;
}

// "how loud the song is when it is going": 90th percentile of the 1 s levels
static double loud_level(const bf_song *s) {
	size_t n = (size_t)ceil(s->duration - 1.0);
	if (n < 1) n = 1;
	double *w = malloc(sizeof(double) * n);
	for (size_t k = 0; k < n; k++) w[k] = bf_song_db(s, (double)k, (double)k + 1);
	double p = percentile(w, n, 90);
	free(w);
	return p;
}

int bf_plan_make(const bf_song *A, const bf_song *B, int force_style, bf_plan *p) {
	memset(p, 0, sizeof(*p));
	if (A->nbeats < 8 || A->ndownbeats < 4 || B->nbeats < 8 || B->ndownbeats < 4) return -1;
	// --- outgoing: tempo and bar grid over its last 90 s
	double end_guess = A->beats[A->nbeats - 1];
	double bar_a, ph_a;
	bar_grid(A->downbeats, A->ndownbeats, fold_bar(robust_period(A->downbeats, A->ndownbeats, end_guess - 90, end_guess)),
		end_guess - 90, end_guess, &bar_a, &ph_a);
	double ibi_a = bar_a / 4;
	// --- incoming: tempo over its first 90 s
	double ibi_b = beat_period(B->beats, B->nbeats, B->beats[0], B->beats[0] + 90);
	p->tempo_a = 60 / ibi_a; p->tempo_b = 60 / ibi_b;
	p->factor = p->tempo_a / p->tempo_b;
	p->bar_a = bar_a;
	bf_style style = force_style >= 0 ? (bf_style)force_style
		: (p->factor >= MAX_SLOWDOWN && p->factor <= MAX_SPEEDUP ? BF_STYLE_BEATMATCH : BF_STYLE_RINGOUT);

	// --- outgoing: last bar within 15 dB of its loud level (bass swap on its bar line, stop one bar later), and the
	// end of its last bar within 4 dB (beat-match). Only bars late enough that the whole overlap lies where the
	// outgoing song's beats are known (its last ~89 s, bf_beats.h).
	p->loud_a = loud_level(A);
	double last = -1, loud_end = -1;
	double from = fmax(end_guess - 120, A->tail_start > 0 ? A->tail_start + MAX_OVERLAP : 0);
	for (long k = (long)ceil((from - ph_a) / bar_a); ph_a + k * bar_a < A->duration; k++) {
		double s = ph_a + k * bar_a;
		if (A->duration - s <= 0.25) continue;   // under a quarter second left in the file
		double level = bf_song_db(A, s, s + bar_a);
		if (level > p->loud_a + LAST_BAR_DB) last = s;
		if (level > p->loud_a + LOUD_END_DB) loud_end = s + bar_a;
	}
	if (last < 0) return -1;
	p->t_last = last; p->t_stop = last + bar_a;

	// --- incoming: a quiet intro before a drop? The drop (and the grid fitted past it) must lie where the incoming
	// song's beats are known: its first ~89 s (bf_beats.h).
	p->loud_b = loud_level(B);
	double t_first = B->beats[0], drop = -1;
	double drop_limit = B->head_end < B->duration ? B->head_end - GRID_AFTER_DROP : B->duration;
	for (double s = t_first; s + 4 <= B->duration && s <= drop_limit; s += 0.25) {
		int ok = 1;
		for (int j = 0; j < 4 && ok; j++) if (bf_song_db(B, s + j, s + j + 1) <= p->loud_b + DROP_DB) ok = 0;
		if (ok) { drop = s; break; }
	}
	if (drop >= 0) {   // the level test fires a little early (its window straddles the drop): snap to the nearest downbeat
		size_t best = 0;
		for (size_t i = 1; i < B->ndownbeats; i++) if (fabs(B->downbeats[i] - (drop + 0.5)) < fabs(B->downbeats[best] - (drop + 0.5))) best = i;
		drop = B->downbeats[best];
	}
	p->drop_b = drop;
	p->intro_b = drop >= 0 ? drop - t_first : 0;
	int n = p->intro_b >= MIN_INTRO ? (int)floor(p->intro_b / bar_a)          // land the drop on/just after the bass swap
		: (int)fmax(4, round(DEFAULT_OVERLAP / bar_a / 4) * 4);               // no intro: ~16 s in 4-bar units
	if (n > (int)(MAX_OVERLAP / bar_a)) n = (int)(MAX_OVERLAP / bar_a);
	p->overlap_bars = n;
	p->t_in = p->t_last - n * bar_a;

	if (style == BF_STYLE_BEATMATCH) {
		int ok = 0;
		if (p->intro_b >= MIN_INTRO && loud_end > 0) {
			double bar_b, ph_b;
			bar_grid(B->downbeats, B->ndownbeats, fold_bar(robust_period(B->downbeats, B->ndownbeats, t_first, drop + GRID_AFTER_DROP)),
				t_first, drop + GRID_AFTER_DROP, &bar_b, &ph_b);
			if (fabs(240 / bar_b - p->tempo_b) / p->tempo_b < 0.02) {   // B's bar grid agrees with its beats
				int k_first = (int)ceil((0 - ph_b) / bar_b);              // first bar line inside the file
				int drop_k = (int)lround((drop - ph_b) / bar_b);
				int lock_end = drop_k - EASE_BARS;
				int k0 = k_first > lock_end - (int)(MAX_OVERLAP / bar_a) ? k_first : lock_end - (int)(MAX_OVERLAP / bar_a);
				if (lock_end - k0 >= 2) {
					p->bar_b = bar_b; p->phase_b = ph_b; p->k0 = k0; p->drop_bar = drop_k; p->ease = EASE_BARS;
					p->t_end_a = loud_end; p->stretch = bar_b / bar_a;
					p->t_in = loud_end - (lock_end - k0) * bar_a;
					p->overlap_bars = lock_end - k0;
					ok = 1;
				}
			}
		}
		if (!ok) { style = BF_STYLE_RINGOUT; p->beatmatch_rejected = 1; }
	}
	p->style = style;
	return 0;
}

// --- Apple's planner rules (RESEARCH.md 2.6) ---

#define RULE_BEATS_PER_BAR 4      // Apple: time signatures identical; ours are all 4/4 bars
#define RULE_FADE_DB_PER_S 1.0    // Apple: "fade rate is significant" (its unit is not known; dB/s here)
#define RULE_MAX_SHIFT_BARS 16    // how far back the bass swap may move to get out of a fade-out
#define RULE_SIDE_MAX 60.0        // Apple: transition on one side <= 60 s ...
#define RULE_KEEP_S 30.0          // ... and <= (song - 30 s) / 2
#define RULE_SHORT_SONG 60.0      // a song under 60 s gets at most 2 s
#define RULE_SHORT_MAX 2.0
#define RULE_BEAT_DEV 0.031       // Apple: beats stable when no interval is more than 31 ms off
#define RULE_MIN_BARS 4           // fewer overlap bars than this: not worth a mix

static void note_add(char *note, size_t size, const char *fmt, ...) {
	size_t len = strlen(note);
	if (len + 3 >= size) return;
	if (len) { strcpy(note + len, "; "); len += 2; }
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(note + len, size - len, fmt, ap);
	va_end(ap);
}

// Median count of beats per bar over the bars starting in [t0, t1], 0 when fewer than 3 bars are there.
static int beats_per_bar(const bf_song *s, double t0, double t1) {
	int counts[512], n = 0;
	size_t b = 0;
	for (size_t i = 0; i + 1 < s->ndownbeats && n < 512; i++) {
		double d0 = s->downbeats[i], d1 = s->downbeats[i + 1];
		if (d0 < t0 || d0 > t1) continue;
		while (b < s->nbeats && s->beats[b] < d0 - 0.05) b++;
		int k = 0;
		for (size_t j = b; j < s->nbeats && s->beats[j] < d1 - 0.05; j++) k++;
		counts[n++] = k;
	}
	if (n < 3) return 0;
	double v[512];
	for (int i = 0; i < n; i++) v[i] = counts[i];
	return (int)lround(median(v, (size_t)n));
}

// dB per second of A's level over the bars [t0, t1) (least squares over the per-bar levels)
static double fade_slope(const bf_song *s, double t0, double t1, double bar) {
	double sx = 0, sy = 0, sxx = 0, sxy = 0;
	int n = 0;
	for (double t = t0; t + bar <= t1 + 1e-6; t += bar) {
		double x = t + bar / 2, y = bf_song_db(s, t, t + bar);
		sx += x; sy += y; sxx += x * x; sxy += x * y; n++;
	}
	double den = n * sxx - sx * sx;
	return n >= 3 && den > 0 ? (n * sxy - sx * sy) / den : 0;
}

static double side_limit(double duration) {
	return duration < RULE_SHORT_SONG ? RULE_SHORT_MAX : fmin(RULE_SIDE_MAX, fmax(0, duration - RULE_KEEP_S) * 0.5);
}

// Start of the steady part of A's beats that ends at t1 (looking from t0 on), or t0 when all of [t0, t1] is steady.
static double steady_from(const bf_song *s, double t0, double t1) {
	size_t i0 = 0, i1;
	while (i0 < s->nbeats && s->beats[i0] < t0 - 0.05) i0++;
	i1 = i0;
	while (i1 < s->nbeats && s->beats[i1] <= t1 + 0.05) i1++;
	if (i1 - i0 < 3) return t0;   // Apple: "Beats are stable: True. No beats in candidate bar range."
	size_t m = i1 - i0 - 1;
	double *v = malloc(sizeof(double) * m);
	for (size_t i = 0; i < m; i++) v[i] = s->beats[i0 + i + 1] - s->beats[i0 + i];
	double ref = median(v, m);   // sorts v: the intervals are read again from the beats below
	free(v);
	for (size_t i = i1 - 1; i > i0; i--)
		if (fabs(s->beats[i] - s->beats[i - 1] - ref) > RULE_BEAT_DEV) return s->beats[i];
	return t0;
}

int bf_plan_apple_rules(const bf_song *A, const bf_song *B, bf_plan *p, char *note, size_t note_size) {
	if (note_size) note[0] = 0;
	if (p->style != BF_STYLE_RINGOUT) return 0;
	double bar = p->bar_a;
	if (!(bar > 0)) return 0;

	// time signatures
	int bpb_a = beats_per_bar(A, p->t_in - 20, p->t_stop);
	double b0 = B->nbeats ? B->beats[0] : 0;
	int bpb_b = beats_per_bar(B, b0, b0 + (p->t_stop - p->t_in) + 20);
	if ((bpb_a && bpb_a != RULE_BEATS_PER_BAR) || (bpb_b && bpb_b != RULE_BEATS_PER_BAR)) {
		note_add(note, note_size, "not 4 beats per bar (A %d, B %d)", bpb_a, bpb_b);
		return -1;
	}

	// seam length
	double limit = fmin(side_limit(A->duration), side_limit(B->duration));
	if (p->t_stop - p->t_in > limit + 1e-6) {
		int n = (int)floor(limit / bar + 1e-6) - 1;
		if (n < RULE_MIN_BARS) {
			note_add(note, note_size, "seam limit %.1fs leaves %d bars", limit, n < 0 ? 0 : n);
			return -1;
		}
		note_add(note, note_size, "seam limit %.1fs: %d -> %d bars", limit, p->overlap_bars, n);
		p->overlap_bars = n;
		p->t_in = p->t_last - n * bar;
	}

	// Where A is neither fading out nor unsteady over the overlap: the latest place, moving the whole overlap back bar
	// by bar (Apple picks among candidate regions; ours slide back from the end). Best: all its bars; else the latest
	// place with at least RULE_MIN_BARS steady bars, the overlap cut to them.
	int n = p->overlap_bars, best_k = -1, best_n = 0;
	double slope0 = fade_slope(A, p->t_in, p->t_stop, bar), from0 = steady_from(A, p->t_in, p->t_stop);
	for (int k = 0; k <= RULE_MAX_SHIFT_BARS; k++) {
		double t_in = p->t_in - k * bar, t_last = p->t_last - k * bar, t_stop = p->t_stop - k * bar;
		if (t_in <= 0) break;
		if (fade_slope(A, t_in, t_stop, bar) < -RULE_FADE_DB_PER_S) continue;
		double from = steady_from(A, t_in, t_stop);
		int m = from > t_in + 0.05 ? (int)floor((t_last - from) / bar + 1e-6) : n;
		if (m >= n) { best_k = k; best_n = n; break; }
		if (m >= RULE_MIN_BARS && best_k < 0) { best_k = k; best_n = m; }
	}
	if (best_k < 0) {
		if (slope0 < -RULE_FADE_DB_PER_S) note_add(note, note_size, "A fades out over the overlap (%.1f dB/s)", slope0);
		if (from0 > p->t_in + 0.05) note_add(note, note_size, "A's beats unsteady from %.2fs", from0);
		note_add(note, note_size, "no steady, non-fading place in the last %d bars", RULE_MAX_SHIFT_BARS);
		return -1;
	}
	if (best_k || best_n != n) {
		p->t_last -= best_k * bar; p->t_stop -= best_k * bar;
		p->overlap_bars = best_n;
		p->t_in = p->t_last - best_n * bar;
		note_add(note, note_size, "%s%s: bass swap %d bars earlier at %.2fs, %d -> %d bars",
			slope0 < -RULE_FADE_DB_PER_S ? "A fades out" : "", from0 > p->t_in + best_k * bar + 0.05 ? (slope0 < -RULE_FADE_DB_PER_S ? ", beats unsteady" : "A's beats unsteady") : "",
			best_k, p->t_last, n, best_n);
	}
	return 0;
}

// --- vocals: keep the two songs from singing over each other (our own rule; Apple only scores B's leading vocal) ---

#define VOCAL_MAX_SHIFT_BARS 8    // how far back the bass swap may move to find a place where A is not singing
#define VOCAL_STEP 0.1            // seconds per test point
#define VOCAL_MAX_CUT_BARS 8      // ... and how many bars shorter the overlap may get
#define VOCAL_CUT_COST 0.03       // clash (weighted seconds) worth one second of A's ending cut
#define VOCAL_SHORT_COST 0.03     // ... and one second less of overlap
#define VOCAL_MIN_GAIN 0.5        // move only when the clash drops by this much (weighted seconds)
// the live mix's levels (Live/BFLive.m): A 1 -> OUT_RECEDE at the swap -> 0 a bar later; B B_START_VOL -> B_AT_SWAP_VOL
#define VOCAL_A_SWAP 0.35
#define VOCAL_B_START 0.15
#define VOCAL_B_SWAP 0.7

static int sung_at(const bf_song *s, double t) {
	size_t lo = 0, hi = s->nvocals;   // first span ending after t
	while (lo < hi) { size_t mid = (lo + hi) / 2; if (s->vocals[2 * mid + 1] <= t) lo = mid + 1; else hi = mid; }
	return lo < s->nvocals && s->vocals[2 * lo] <= t;
}

// Seconds where both songs sing over [t_in, t_stop) (A clock; B's first beat on t_in), each weighted by the quieter
// song's level there: a clash at the swap, both loud, counts more than one under B's quiet entry.
static double vocal_clash(const bf_song *A, const bf_song *B, double t_in, double t_last, double t_stop, double *both) {
	double acc = 0, b0 = B->beats[0];
	*both = 0;
	for (double t = t_in; t < t_stop; t += VOCAL_STEP) {
		if (!sung_at(A, t) || !sung_at(B, t - t_in + b0)) continue;
		double ga, gb;
		if (t < t_last) {
			double x = (t - t_in) / (t_last - t_in);
			ga = 1 - (1 - VOCAL_A_SWAP) * x;
			gb = VOCAL_B_START + (VOCAL_B_SWAP - VOCAL_B_START) * x;
		} else {
			ga = VOCAL_A_SWAP * (1 - (t - t_last) / (t_stop - t_last));
			gb = 1;
		}
		acc += fmin(ga, gb) * VOCAL_STEP;
		*both += VOCAL_STEP;
	}
	return acc;
}

int bf_plan_vocals(const bf_song *A, const bf_song *B, bf_plan *p, char *note, size_t note_size) {
	if (note_size) note[0] = 0;
	if (p->style != BF_STYLE_RINGOUT || !A->vocals_known || !B->vocals_known || !B->nbeats) return -1;
	double bar = p->bar_a;
	int n = p->overlap_bars;
	if (!(bar > 0) || n < 1) return -1;
	double both0, clash0 = vocal_clash(A, B, p->t_in, p->t_last, p->t_stop, &both0);
	if (clash0 < VOCAL_MIN_GAIN) {
		if (both0 > 0) note_add(note, note_size, "vocals: %.1fs sung together under the fades, left", both0);
		return 0;
	}
	// candidates: the whole overlap k bars back in A, and/or m bars shorter (B comes in later: its first m bars are
	// heard after the swap instead, so B sings later over A)
	int best_k = 0, best_m = 0;
	double best_cost = clash0, best_clash = clash0, best_both = both0;
	for (int k = 0; k <= VOCAL_MAX_SHIFT_BARS; k++) {
		double t_last = p->t_last - k * bar, t_stop = p->t_stop - k * bar;
		if (k && (fade_slope(A, t_last - n * bar, t_stop, bar) < -RULE_FADE_DB_PER_S || steady_from(A, t_last - n * bar, t_stop) > t_last - n * bar + 0.05))
			continue;   // still what Apple's rules want (bf_plan_apple_rules): not inside a fade-out, A's beats steady
		for (int m = 0; n - m >= RULE_MIN_BARS && m <= VOCAL_MAX_CUT_BARS; m++) {
			double t_in = t_last - (n - m) * bar;
			if (t_in <= 0) continue;
			double both, clash = vocal_clash(A, B, t_in, t_last, t_stop, &both);
			double cost = clash + VOCAL_CUT_COST * k * bar + VOCAL_SHORT_COST * m * bar;
			if (cost < best_cost - 1e-9) { best_cost = cost; best_k = k; best_m = m; best_clash = clash; best_both = both; }
		}
	}
	if ((!best_k && !best_m) || clash0 - best_clash < VOCAL_MIN_GAIN) {
		note_add(note, note_size, "vocals: %.1fs sung together (weighted %.1f), no better place", both0, clash0);
		return 0;
	}
	p->t_last -= best_k * bar; p->t_stop -= best_k * bar;
	p->overlap_bars = n - best_m;
	p->t_in = p->t_last - p->overlap_bars * bar;
	char how[128] = "";
	if (best_k) snprintf(how, sizeof how, "bass swap %d bars earlier at %.2fs", best_k, p->t_last);
	if (best_m) snprintf(how + strlen(how), sizeof how - strlen(how), "%soverlap %d -> %d bars", best_k ? ", " : "", n, p->overlap_bars);
	note_add(note, note_size, "vocals: %.1fs -> %.1fs sung together (weighted %.1f -> %.1f): %s", both0, best_both, clash0, best_clash, how);
	return best_k + best_m;
}

int bf_plan_cap_seam(bf_plan *p, double max_s, int min_bars, char *note, size_t note_size) {
	if (note_size) note[0] = 0;
	double bar = p->bar_a;
	int n = p->overlap_bars;
	if (p->style != BF_STYLE_RINGOUT || !(bar > 0) || n <= min_bars) return 0;
	double seam = p->t_stop - p->t_in;
	if (seam <= max_s + 1e-6) return 0;
	double tail = p->t_stop - p->t_last;   // the bar A rings on after the swap
	int fit = (int)floor((max_s - tail) / bar + 1e-6);
	if (fit < min_bars) fit = min_bars;
	if (fit >= n) return 0;
	p->overlap_bars = fit;
	p->t_in = p->t_last - fit * bar;
	note_add(note, note_size, "short overlap: %d -> %d bars, seam %.1fs -> %.1fs", n, fit, seam, p->t_stop - p->t_in);
	return n - fit;
}
