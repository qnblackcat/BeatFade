#include "bfl_analysis.h"
#include "bfl_bars.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define N_FFT 1024
#define HOP 256
#define N_BINS (N_FFT / 2 + 1)
#define N_MEL 40
#define FPS ((double)BFL_SAMPLE_RATE / HOP)

// Samples between the start of the STFT window in which a flux peak appears and the event itself. Calibrated against
// synthetic click tracks (tests/test_clicks.py); a window that first contains an impulse in its last samples reports
// the flux a little after the click.
#define ONSET_LAG_SAMPLES (-200)
// Weight of the low-band (kick) flux relative to the broadband flux in the envelope used for tempo and beats.
#define LOW_BAND_SHARE 1.0

static const double kPi = 3.14159265358979323846;

// ---------------------------------------------------------------------------------------------------------------
// FFT (iterative radix-2, N_FFT points) and mel filterbank

static float s_window[N_FFT];
static float s_cos[N_FFT / 2], s_sin[N_FFT / 2];
static int s_mel_lo[N_MEL], s_mel_hi[N_MEL];
static float s_mel_w[N_MEL][N_BINS];
static int s_low_bands;
static int s_chroma_lo, s_chroma_hi;      // bins used for the harmony chroma (300 Hz .. 5 kHz: below it the bins are wider than a semitone)
static unsigned char s_band_of[N_BINS];   // onset band of each bin: kick/bass, low mids, mids, highs (edges 160, 600, 3000 Hz)
static float s_band_bins[4];
static int s_low_bins;                    // bins up to ~150 Hz
static unsigned char s_chroma_pc[N_BINS];  // pitch class of each bin
static int s_tables_ready;

static double hz_to_mel(double f) { return 2595.0 * log10(1.0 + f / 700.0); }
static double mel_to_hz(double m) { return 700.0 * (pow(10.0, m / 2595.0) - 1.0); }

static void init_tables(void) {
	if (s_tables_ready) return;
	for (int i = 0; i < N_FFT; i++) s_window[i] = (float)(0.5 - 0.5 * cos(2.0 * kPi * i / N_FFT));
	for (int i = 0; i < N_FFT / 2; i++) {
		s_cos[i] = (float)cos(-2.0 * kPi * i / N_FFT);
		s_sin[i] = (float)sin(-2.0 * kPi * i / N_FFT);
	}
	const double fmin = 30.0, fmax = 10000.0;
	double mel_min = hz_to_mel(fmin), mel_max = hz_to_mel(fmax);
	double centers[N_MEL + 2];
	for (int i = 0; i < N_MEL + 2; i++) centers[i] = mel_to_hz(mel_min + (mel_max - mel_min) * i / (N_MEL + 1));
	s_low_bands = 0;
	for (int m = 0; m < N_MEL; m++) {
		double lo = centers[m], mid = centers[m + 1], hi = centers[m + 2];
		s_mel_lo[m] = N_BINS;
		s_mel_hi[m] = 0;
		for (int b = 0; b < N_BINS; b++) {
			double f = (double)b * BFL_SAMPLE_RATE / N_FFT;
			double w = 0.0;
			if (f > lo && f <= mid) w = (f - lo) / (mid - lo);
			else if (f > mid && f < hi) w = (hi - f) / (hi - mid);
			s_mel_w[m][b] = (float)w;
			if (w > 0.0) {
				if (b < s_mel_lo[m]) s_mel_lo[m] = b;
				if (b + 1 > s_mel_hi[m]) s_mel_hi[m] = b + 1;
			}
		}
		if (mid < 150.0) s_low_bands = m + 1;
	}
	if (s_low_bands < 2) s_low_bands = 2;
	s_chroma_lo = (int)ceil(300.0 * N_FFT / BFL_SAMPLE_RATE);
	s_chroma_hi = (int)floor(5000.0 * N_FFT / BFL_SAMPLE_RATE);
	s_low_bins = (int)lround(150.0 * N_FFT / BFL_SAMPLE_RATE);
	{
		static const double edges[3] = {160.0, 600.0, 3000.0};
		for (int k = 0; k < 4; k++) s_band_bins[k] = 0.f;
		for (int b = 0; b < N_BINS; b++) {
			double hz = (double)b * BFL_SAMPLE_RATE / N_FFT;
			int band = 3;
			for (int e = 0; e < 3; e++) if (hz < edges[e]) { band = e; break; }
			s_band_of[b] = (unsigned char)band;
			if (b >= 1) s_band_bins[band] += 1.f;
		}
		for (int k = 0; k < 4; k++) if (s_band_bins[k] < 1.f) s_band_bins[k] = 1.f;
	}
	for (int b = s_chroma_lo; b < s_chroma_hi; b++) {
		double f = (double)b * BFL_SAMPLE_RATE / N_FFT;
		int pc = (int)lround(12.0 * log2(f / 440.0)) + 9;   // 0 = C
		s_chroma_pc[b] = (unsigned char)(((pc % 12) + 12) % 12);
	}
	s_tables_ready = 1;
}

// In-place complex FFT of N_FFT points.
static void fft(float *re, float *im) {
	for (int i = 1, j = 0; i < N_FFT; i++) {
		int bit = N_FFT >> 1;
		for (; j & bit; bit >>= 1) j ^= bit;
		j ^= bit;
		if (i < j) {
			float t = re[i]; re[i] = re[j]; re[j] = t;
			t = im[i]; im[i] = im[j]; im[j] = t;
		}
	}
	for (int len = 2; len <= N_FFT; len <<= 1) {
		int half = len >> 1, step = N_FFT / len;
		for (int i = 0; i < N_FFT; i += len) {
			for (int k = 0; k < half; k++) {
				float wr = s_cos[k * step], wi = s_sin[k * step];
				int a = i + k, b = a + half;
				float tr = re[b] * wr - im[b] * wi;
				float ti = re[b] * wi + im[b] * wr;
				re[b] = re[a] - tr; im[b] = im[a] - ti;
				re[a] += tr; im[a] += ti;
			}
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------
// Helpers

static int cmp_float(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return (x > y) - (x < y);
}

static float median_of(const float *v, int n) {
	if (n <= 0) return 0.f;
	float *copy = malloc(sizeof(float) * n);
	if (!copy) return 0.f;
	memcpy(copy, v, sizeof(float) * n);
	qsort(copy, n, sizeof(float), cmp_float);
	float m = copy[n / 2];
	free(copy);
	return m;
}

static double frame_to_ms(double frame) {
	return (frame * HOP + N_FFT / 2.0 - ONSET_LAG_SAMPLES) * 1000.0 / BFL_SAMPLE_RATE;
}

static float clamp01(float x) { return x < 0.f ? 0.f : (x > 1.f ? 1.f : x); }

// ---------------------------------------------------------------------------------------------------------------
// Analysis


typedef struct {
	int n_frames;
	const float *onset, *low_onset, *low_power, *beat_env;
	bfl_frames fr;   // frame features for the bar finder
} env_ctx;

typedef struct {
	double *beats_ms; int n_beats;
	int *bar_beat; int n_bars;
	int *section_bar; int n_sections;
	int phase; float conf, consistency; int cue[4]; int legacy;
} grid_result;

static void grid_free(grid_result *r) {
	free(r->beats_ms); free(r->bar_beat); free(r->section_bar);
	memset(r, 0, sizeof(*r));
}

// Beat tracking at a given beat period (frames), off-beat correction and downbeat voting.
static int track_grid(const env_ctx *ev, double period, grid_result *r) {
	memset(r, 0, sizeof(*r));
	// ---- beat tracking (Ellis dynamic programming)
	{
		const double tightness = 100.0;
		double *score = malloc(sizeof(double) * ev->n_frames);
		int *prev = malloc(sizeof(int) * ev->n_frames);
		if (!score || !prev) { free(score); free(prev); return -1; }
		int w_lo = (int)floor(period / 2.0), w_hi = (int)ceil(period * 2.0);
		for (int i = 0; i < ev->n_frames; i++) {
			double best_s = 0.0; int best_j = -1;
			for (int d = w_lo; d <= w_hi; d++) {
				int j = i - d;
				if (j < 0) break;
				double pen = tightness * pow(log((double)d / period), 2.0);
				double cand = score[j] - pen;
				if (best_j < 0 || cand > best_s) { best_s = cand; best_j = j; }
			}
			if (best_j >= 0 && best_s > 0.0) { score[i] = ev->beat_env[i] + best_s; prev[i] = best_j; }
			else { score[i] = ev->beat_env[i]; prev[i] = -1; }
		}
		// last beat: the last local maximum whose score is at least half the median of local maxima
		float *peaks = malloc(sizeof(float) * ev->n_frames);
		int n_peaks = 0;
		for (int i = 1; i + 1 < ev->n_frames; i++) if (score[i] > score[i - 1] && score[i] >= score[i + 1]) peaks[n_peaks++] = (float)score[i];
		float thresh = 0.5f * median_of(peaks, n_peaks);
		free(peaks);
		int tail = -1;
		for (int i = ev->n_frames - 2; i >= 1; i--) {
			if (score[i] > score[i - 1] && score[i] >= score[i + 1] && score[i] >= thresh) { tail = i; break; }
		}
		if (tail >= 0) {
			int count = 0;
			for (int i = tail; i >= 0; i = prev[i]) count++;
			r->beats_ms = malloc(sizeof(double) * count);
			if (r->beats_ms) {
				r->n_beats = count;
				int k = count - 1;
				for (int i = tail; i >= 0; i = prev[i]) r->beats_ms[k--] = frame_to_ms(i);
			}
		}
		free(score); free(prev);
	}

	// ---- on-beat or off-beat? A hi-hat can still pull the grid half a beat late. Compare the low-band (kick/bass) accent
	// at the beats with the accent halfway between them; if the middle is clearly stronger, move the grid there.
	if (r->n_beats >= 16) {
		double on = 0.0, off = 0.0;
		int cnt = 0;
		for (int k = 0; k + 1 < r->n_beats; k++) {
			double mid_ms = 0.5 * (r->beats_ms[k] + r->beats_ms[k + 1]);
			double pos[2] = {r->beats_ms[k], mid_ms};
			double best[2] = {-1e9, -1e9};
			for (int w = 0; w < 2; w++) {
				int f = (int)lround((pos[w] * BFL_SAMPLE_RATE / 1000.0 + ONSET_LAG_SAMPLES - N_FFT / 2.0) / HOP);
				for (int d = -2; d <= 2; d++) {
					int g = f + d;
					if (g >= 0 && g < ev->n_frames && ev->low_onset[g] > best[w]) best[w] = ev->low_onset[g];
				}
			}
			if (best[0] > -1e8 && best[1] > -1e8) { on += best[0]; off += best[1]; cnt++; }
		}
		if (cnt > 8 && off > on * 1.15 && off > on + 0.2 * cnt) {
			for (int k = 0; k + 1 < r->n_beats; k++) r->beats_ms[k] = 0.5 * (r->beats_ms[k] + r->beats_ms[k + 1]);
			r->n_beats -= 1;
		}
	}

	// ---- bars and sections: a C port of Mochy-Music's bar finder (see bfl_bars.h). Beat-synchronous chord change,
	// texture change, kick-vs-snare backbeat and bass accent feed a four-state Viterbi over the position in the bar.
	if (r->n_beats >= 16) {
		int nb = r->n_beats;
		int *fb = malloc(sizeof(int) * nb);
		if (fb) {
			for (int k = 0; k < nb; k++) {
				int f = (int)lround((r->beats_ms[k] * BFL_SAMPLE_RATE / 1000.0 + ONSET_LAG_SAMPLES - N_FFT / 2.0) / HOP);
				fb[k] = f < 0 ? 0 : (f > ev->n_frames - 1 ? ev->n_frames - 1 : f);
			}
			bfl_bar_result bars;
			if (bfl_find_bars(fb, nb, &ev->fr, &bars) == 0 && bars.position) {
				// global phase = the most common offset of beat k from its bar position
				int votes[4] = {0, 0, 0, 0};
				for (int k = 0; k < nb; k++) votes[(((k - bars.position[k]) % 4) + 4) % 4]++;
				int phase = 0;
				for (int p = 1; p < 4; p++) if (votes[p] > votes[phase]) phase = p;
				r->phase = phase;
				r->consistency = (float)votes[phase] / nb;
				// confidence: how far ahead the best global phase is of the second best, per beat, and how steady the count stayed
				double first = -1e30, second = -1e30;
				for (int g = 0; g < 4; g++) {
					double v = bars.phase_total[g];
					if (v > first) { second = first; first = v; } else if (v > second) second = v;
				}
				double margin = (first - second) / nb;
				r->conf = clamp01((float)(0.5 * (r->consistency - 0.25) / 0.75 + 0.5 * margin / 0.35));
				for (int c = 0; c < 4; c++) {
					int bp = 0;
					for (int g = 1; g < 4; g++) if (bars.cue_total[c][g] > bars.cue_total[c][bp]) bp = g;
					r->cue[c] = bp;
				}
				r->legacy = r->cue[3];
				r->bar_beat = bars.bars; r->n_bars = bars.n_bars; bars.bars = NULL;
				r->section_bar = bars.sections; r->n_sections = bars.n_sections; bars.sections = NULL;
			}
			bfl_bar_result_free(&bars);
			free(fb);
		}
	}

	return 0;
}

static double ac_at(const env_ctx *ev, int lag) {
	double s = 0.0;
	for (int t = 0; t + lag < ev->n_frames; t++) s += (double)ev->beat_env[t] * ev->beat_env[t + lag];
	return s / (ev->n_frames - lag);
}

// Higher is a clearer bar structure at this beat level.
static double grid_score(const grid_result *r) {
	if (r->n_beats < 16) return 0.0;
	return r->conf * (0.5 + 0.5 * r->consistency);
}

bfl_analysis *bfl_analyze(const float *pcm, size_t n_samples) {
	init_tables();
	bfl_analysis *a = calloc(1, sizeof(bfl_analysis));
	if (!a) return NULL;
	a->duration_ms = (double)n_samples * 1000.0 / BFL_SAMPLE_RATE;
	a->n_sec = (int)ceil((double)n_samples / BFL_SAMPLE_RATE);
	a->energy = calloc(a->n_sec > 0 ? a->n_sec : 1, sizeof(float));
	a->bass = calloc(a->n_sec > 0 ? a->n_sec : 1, sizeof(float));
	if (!a->energy || !a->bass) { bfl_analysis_free(a); return NULL; }
	if (n_samples < (size_t)N_FFT * 4) return a;

	int n_frames = (int)((n_samples - N_FFT) / HOP) + 1;
	float *mel = malloc(sizeof(float) * (size_t)n_frames * N_MEL);   // mel power
	float *db = malloc(sizeof(float) * (size_t)n_frames * N_MEL);    // mel dB, clipped
	float *onset = calloc(n_frames, sizeof(float));
	float *low_onset = calloc(n_frames, sizeof(float));
	float *low_power = calloc(n_frames, sizeof(float));
	float *chroma = calloc((size_t)n_frames * 12, sizeof(float));
	float *f_kick = calloc(n_frames, sizeof(float)), *f_snap = calloc(n_frames, sizeof(float)), *f_rms = calloc(n_frames, sizeof(float));
	float *f_low_share = calloc(n_frames, sizeof(float)), *f_centroid = calloc(n_frames, sizeof(float)), *f_density = calloc(n_frames, sizeof(float));
	float *beat_env = NULL;
	if (!mel || !db || !onset || !low_onset || !low_power || !chroma || !f_kick || !f_snap || !f_rms || !f_low_share || !f_centroid || !f_density) {
		free(mel); free(db); free(onset); free(low_onset); free(low_power); free(chroma);
		free(f_kick); free(f_snap); free(f_rms); free(f_low_share); free(f_centroid); free(f_density);
		bfl_analysis_free(a);
		return NULL;
	}

	// STFT -> mel power
	float re[N_FFT], im[N_FFT], power[N_BINS];
	float max_mel = 1e-20f;
	float prev_log[N_BINS];
	memset(prev_log, 0, sizeof(prev_log));
	for (int t = 0; t < n_frames; t++) {
		const float *x = pcm + (size_t)t * HOP;
		double frame_energy = 0.0;
		for (int i = 0; i < N_FFT; i++) { re[i] = x[i] * s_window[i]; im[i] = 0.f; frame_energy += (double)x[i] * x[i]; }
		fft(re, im);
		for (int b = 0; b < N_BINS; b++) power[b] = re[b] * re[b] + im[b] * im[b];
		for (int b = s_chroma_lo; b < s_chroma_hi; b++) chroma[(size_t)t * 12 + s_chroma_pc[b]] += sqrtf(power[b]);
		// band flux of the bar finder: log-compressed so a quiet hi-hat still registers next to a loud pad
		{
			float band_rise[4] = {0, 0, 0, 0};
			double total = 0.0, weighted = 0.0, low_energy = 0.0;
			for (int b = 1; b < N_BINS; b++) {
				float mag = sqrtf(power[b]);
				float compressed = logf(1.f + 1000.f * mag);
				float rise = compressed - prev_log[b];
				if (rise > 0.f) band_rise[s_band_of[b]] += rise;
				prev_log[b] = compressed;
				total += power[b];
				weighted += (double)power[b] * b;
				if (b <= s_low_bins) low_energy += power[b];
			}
			f_kick[t] = band_rise[0] / s_band_bins[0];
			f_snap[t] = 0.5f * (band_rise[2] / s_band_bins[2] + band_rise[3] / s_band_bins[3]);
			f_rms[t] = (float)sqrt(frame_energy / N_FFT);
			f_low_share[t] = total > 0.0 ? (float)(low_energy / total) : 0.f;
			f_centroid[t] = total > 0.0 ? (float)(weighted / total * BFL_SAMPLE_RATE / N_FFT) : 0.f;
		}
		float low = 0.f;
		for (int m = 0; m < N_MEL; m++) {
			float s = 0.f;
			for (int b = s_mel_lo[m]; b < s_mel_hi[m]; b++) s += power[b] * s_mel_w[m][b];
			mel[(size_t)t * N_MEL + m] = s;
			if (s > max_mel) max_mel = s;
			if (m < s_low_bands) low += s;
		}
		low_power[t] = low / s_low_bands;
	}

	// power -> dB relative to the loudest cell, clipped 80 dB down (same shape as librosa's onset_strength)
	for (size_t i = 0; i < (size_t)n_frames * N_MEL; i++) {
		float v = 10.f * log10f(fmaxf(mel[i] / max_mel, 1e-10f));
		db[i] = v < -80.f ? -80.f : v;
	}
	// spectral flux: mean positive difference across bands
	for (int t = 1; t < n_frames; t++) {
		float sum = 0.f, low_sum = 0.f;
		for (int m = 0; m < N_MEL; m++) {
			float d = db[(size_t)t * N_MEL + m] - db[(size_t)(t - 1) * N_MEL + m];
			if (d > 0.f) { sum += d; if (m < s_low_bands) low_sum += d; }
		}
		onset[t] = sum / N_MEL;
		low_onset[t] = low_sum / s_low_bands;
		f_density[t] = onset[t];
	}

	// per-second loudness: broadband from samples, bass from the low mel bands
	{
		double max_db = -200.0, max_bass_db = -200.0;
		double *sec_db = calloc(a->n_sec, sizeof(double)), *sec_bass = calloc(a->n_sec, sizeof(double));
		if (sec_db && sec_bass) {
			for (int s = 0; s < a->n_sec; s++) {
				size_t from = (size_t)s * BFL_SAMPLE_RATE, to = from + BFL_SAMPLE_RATE;
				if (to > n_samples) to = n_samples;
				double sum = 0.0;
				for (size_t i = from; i < to; i++) sum += (double)pcm[i] * pcm[i];
				double rms = to > from ? sqrt(sum / (to - from)) : 0.0;
				sec_db[s] = 20.0 * log10(rms + 1e-9);
				if (sec_db[s] > max_db) max_db = sec_db[s];

				int t0 = (int)(from / HOP), t1 = (int)(to / HOP);
				if (t1 > n_frames) t1 = n_frames;
				double acc = 0.0; int cnt = 0;
				for (int t = t0; t < t1; t++) { acc += low_power[t]; cnt++; }
				sec_bass[s] = 10.0 * log10((cnt ? acc / cnt : 0.0) + 1e-12);
				if (sec_bass[s] > max_bass_db) max_bass_db = sec_bass[s];
			}
			for (int s = 0; s < a->n_sec; s++) {
				a->energy[s] = clamp01((float)((sec_db[s] - (max_db - 24.0)) / 24.0));
				a->bass[s] = clamp01((float)((sec_bass[s] - (max_bass_db - 24.0)) / 24.0));
			}
		}
		free(sec_db); free(sec_bass);
	}

	// leading / trailing silence on 50 ms windows, relative to the loudest window
	{
		int win = BFL_SAMPLE_RATE / 20;
		int n_win = (int)(n_samples / win);
		if (n_win > 0) {
			double *wdb = malloc(sizeof(double) * n_win);
			if (wdb) {
				double max_db = -200.0;
				for (int w = 0; w < n_win; w++) {
					double sum = 0.0;
					for (int i = 0; i < win; i++) { double v = pcm[(size_t)w * win + i]; sum += v * v; }
					wdb[w] = 10.0 * log10(sum / win + 1e-18);
					if (wdb[w] > max_db) max_db = wdb[w];
				}
				double threshold = max_db - 40.0;
				int first = 0, last = n_win - 1;
				while (first < n_win && wdb[first] < threshold) first++;
				while (last > first && wdb[last] < threshold) last--;
				a->lead_silence_ms = first * 50.0;
				a->trail_silence_ms = (n_win - 1 - last) * 50.0 + (a->duration_ms - n_win * 50.0);
				if (a->trail_silence_ms < 0.0) a->trail_silence_ms = 0.0;
				free(wdb);
			}
		}
	}

	if (n_samples < (size_t)BFL_SAMPLE_RATE * 8) goto done;

	// Normalise the onset envelopes. Beat tracking uses broadband flux plus a share of low-band flux (kick), so that a
	// busy hi-hat does not pull the grid onto the off-beat.
	beat_env = malloc(sizeof(float) * n_frames);
	if (!beat_env) goto done;
	{
		double m1 = 0.0, v1 = 0.0, m2 = 0.0, v2 = 0.0;
		for (int t = 0; t < n_frames; t++) { m1 += onset[t]; m2 += low_onset[t]; }
		m1 /= n_frames; m2 /= n_frames;
		for (int t = 0; t < n_frames; t++) {
			double d1 = onset[t] - m1, d2 = low_onset[t] - m2;
			v1 += d1 * d1; v2 += d2 * d2;
		}
		double sd1 = sqrt(v1 / n_frames), sd2 = sqrt(v2 / n_frames);
		if (sd1 < 1e-6) goto done;
		for (int t = 0; t < n_frames; t++) {
			onset[t] = (float)((onset[t] - m1) / sd1);
			low_onset[t] = sd2 > 1e-6 ? (float)((low_onset[t] - m2) / sd2) : 0.f;
			beat_env[t] = onset[t] + LOW_BAND_SHARE * low_onset[t];
		}
		double mb = 0.0, vb = 0.0;
		for (int t = 0; t < n_frames; t++) mb += beat_env[t];
		mb /= n_frames;
		for (int t = 0; t < n_frames; t++) { double d = beat_env[t] - mb; vb += d * d; }
		double sdb = sqrt(vb / n_frames) + 1e-9;
		for (int t = 0; t < n_frames; t++) beat_env[t] = (float)((beat_env[t] - mb) / sdb);
	}

	// ---- tempo: global autocorrelation of the onset envelope with a log-normal prior around 120 BPM
	const double min_bpm = 55.0, max_bpm = 200.0;
	int lag_min = (int)floor(FPS * 60.0 / max_bpm), lag_max = (int)ceil(FPS * 60.0 / min_bpm);
	if (lag_max >= n_frames / 2) goto done;
	int n_lags = lag_max - lag_min + 1;
	double *ac = calloc(n_lags + 2, sizeof(double));
	if (!ac) goto done;
	env_ctx ctx = {n_frames, onset, low_onset, low_power, beat_env, {n_frames, f_density, f_kick, f_snap, chroma, f_rms, f_low_share, f_centroid}};
	for (int l = lag_min; l <= lag_max; l++) ac[l - lag_min] = ac_at(&ctx, l);
	double best = -1e30; int best_i = 0; double ac_sum = 0.0, ac_cnt = 0.0;
	for (int i = 0; i < n_lags; i++) {
		double bpm = FPS * 60.0 / (lag_min + i);
		double prior = exp(-0.5 * pow(log2(bpm / 120.0) / 1.0, 2.0));
		double v = ac[i] * prior;
		if (ac[i] > 0.0) { ac_sum += ac[i]; ac_cnt += 1.0; }
		if (v > best) { best = v; best_i = i; }
	}
	double lag = lag_min + best_i;
	if (best_i > 0 && best_i < n_lags - 1) {   // parabolic refinement
		double y0 = ac[best_i - 1], y1 = ac[best_i], y2 = ac[best_i + 1];
		double denom = y0 - 2.0 * y1 + y2;
		if (fabs(denom) > 1e-12) lag += 0.5 * (y0 - y2) / denom;
	}
	double peak = ac[best_i], mean_pos = ac_cnt > 0.0 ? ac_sum / ac_cnt : 0.0;
	free(ac);
	if (peak <= 0.0) goto done;

	// ---- beat level: the autocorrelation cannot tell a beat from half or double of it, but the bar structure can.
	// Track the grid at lag, lag/2 and lag*2 and keep the level whose downbeats are clearest; the autocorrelation's own
	// choice wins unless another level is clearly better.
	{
		double cand_period[3] = {lag, lag / 2.0, lag * 2.0};
		grid_result res[3];
		double score[3];
		memset(res, 0, sizeof(res));
		int chosen = -1;
		for (int i = 0; i < 3; i++) {
			int rounded = (int)lround(cand_period[i]);
			score[i] = -1.0;
			if (rounded < lag_min || rounded > lag_max) continue;
			if (track_grid(&ctx, cand_period[i], &res[i]) != 0) continue;
			double strength = ac_at(&ctx, rounded) / peak;           // how much this level pulses, relative to the peak
			score[i] = grid_score(&res[i]) + 0.3 * (strength > 1.0 ? 1.0 : strength);
		}
		chosen = score[0] >= 0.0 ? 0 : -1;
		for (int i = 1; i < 3; i++) {
			if (score[i] < 0.0) continue;
			if (chosen < 0 || score[i] > score[chosen] + 0.2) chosen = i;
		}
		if (chosen >= 0) {
			grid_result *g = &res[chosen];
			double period = cand_period[chosen];
			double strength = ac_at(&ctx, (int)lround(period));
			a->bpm = FPS * 60.0 / period;
			a->bpm_conf = clamp01((float)((strength - mean_pos) / (strength + 1e-9)));
			a->beats_ms = g->beats_ms; g->beats_ms = NULL;
			a->n_beats = g->n_beats;
			a->bar_beat = g->bar_beat; g->bar_beat = NULL;
			a->n_bars = g->n_bars;
			a->section_bar = g->section_bar; g->section_bar = NULL;
			a->n_sections = g->n_sections;
			a->downbeat_phase = g->phase;
			a->downbeat_conf = g->conf;
			a->downbeat_consistency = g->consistency;
			memcpy(a->cue_phase, g->cue, sizeof(a->cue_phase));
			a->legacy_phase = g->legacy;
		}
		for (int i = 0; i < 3; i++) grid_free(&res[i]);
	}


done:
	free(mel); free(db); free(onset); free(low_onset); free(low_power); free(chroma); free(beat_env);
	free(f_kick); free(f_snap); free(f_rms); free(f_low_share); free(f_centroid); free(f_density);
	return a;
}

void bfl_analysis_free(bfl_analysis *a) {
	if (!a) return;
	free(a->beats_ms); free(a->bar_beat); free(a->section_bar); free(a->energy); free(a->bass);
	free(a);
}

int bfl_local_grid(const bfl_analysis *a, double ms, int span, double *first_beat_ms, double *period_ms) {
	if (!a || a->n_beats < 4) return -1;
	int nearest = 0;
	double best = fabs(a->beats_ms[0] - ms);
	for (int k = 1; k < a->n_beats; k++) {
		double d = fabs(a->beats_ms[k] - ms);
		if (d < best) { best = d; nearest = k; }
	}
	int from = nearest - span < 0 ? 0 : nearest - span;
	int to = nearest + span > a->n_beats - 1 ? a->n_beats - 1 : nearest + span;
	int count = to - from + 1;
	if (count < 4) return -1;
	double sx = 0, sy = 0, sxx = 0, sxy = 0;
	for (int k = from; k <= to; k++) {
		double x = k - from, y = a->beats_ms[k];
		sx += x; sy += y; sxx += x * x; sxy += x * y;
	}
	double denom = count * sxx - sx * sx;
	if (denom == 0.0) return -1;
	double period = (count * sxy - sx * sy) / denom;
	double intercept = (sy - period * sx) / count;
	if (period <= 200.0 || period >= 1500.0) return -1;
	*first_beat_ms = intercept;
	*period_ms = period;
	return 0;
}
