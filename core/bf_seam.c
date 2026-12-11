// SPDX-License-Identifier: GPL-3.0-only
#include "bf_seam.h"
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define SR BF_SEAM_SR
#define SPLIT_HZ 200.0          // bass / highs split of both songs
#define CEILING 1.0             // limiter: only what would clip (outside the overlap the songs play exactly as written)
#define LIMIT_LOOK 0.005
#define LIMIT_RELEASE 0.15
// ring-out tail
#define SEND_HP_HZ 250.0
#define ECHO_FEEDBACK 0.45
#define ECHO_REPEATS 8
#define ECHO_LP_HZ 3000.0
#define REVERB_S 4.0
#define REVERB_DECAY 2.5
#define REVERB_LP_HZ 5000.0
#define MAX_TAIL_AFTER_WET 20.0 // ring-out: the outgoing's quiet ending plays on (as written) for at most this long
#define OUT_RECEDE 0.35        // the outgoing recedes to this (-9 dB, bass and highs alike) over the overlap
#define HANDOFF_ROOM 6.0        // incoming only, at the end of every seam: the player hands back to Music in there

// ---------------------------------------------------------------- filters (scipy.signal.butter / sosfilt / sosfiltfilt)

typedef struct { double b0, b1, b2, a1, a2; } Sos;

// Butterworth low-pass as second-order sections (bilinear with prewarping, i.e. what scipy's butter() gives)
static int butter_lp(int order, double hz, Sos *s) {
	double k = tan(M_PI * hz / SR);
	int n = 0;
	if (order % 2) {   // first-order section
		double a = (k - 1) / (k + 1), b = k / (1 + k);
		s[n++] = (Sos){ b, b, 0, a, 0 };
	}
	for (int i = 0; i < order / 2; i++) {
		double theta = M_PI * (2 * i + 1) / (2.0 * order), q = 1.0 / (2.0 * cos(theta));
		double norm = 1.0 / (1 + k / q + k * k), b0 = k * k * norm;
		s[n++] = (Sos){ b0, 2 * b0, b0, 2 * (k * k - 1) * norm, (1 - k / q + k * k) * norm };
	}
	return n;
}

// One channel of an interleaved stereo buffer through the sections, in place (direct form II transposed).
// zi_x: when not NAN, the state starts as if the input had always been zi_x (scipy's sosfilt_zi * x0).
static void sosfilt_ch(const Sos *s, int ns, float *x, long n, int ch, double zi_x, int reverse) {
	for (int j = 0; j < ns; j++) {
		const Sos c = s[j];
		double z1 = 0, z2 = 0;
		if (!isnan(zi_x)) {   // steady state for a constant input; low-pass DC gain is 1 so the output is zi_x too
			double y = zi_x;
			z2 = c.b2 * zi_x - c.a2 * y;
			z1 = y - c.b0 * zi_x;
		}
		for (long i = 0; i < n; i++) {
			long k = reverse ? n - 1 - i : i;
			double in = x[2 * k + ch], y = c.b0 * in + z1;
			z1 = c.b1 * in - c.a1 * y + z2;
			z2 = c.b2 * in - c.a2 * y;
			x[2 * k + ch] = (float)y;
		}
	}
}

// Zero-phase low-pass of a stereo buffer into low (scipy sosfiltfilt: odd extension, steady-state start, both ways)
static void filtfilt_lp(const float *x, long n, int order, double hz, float *low) {
	Sos s[4];
	int ns = butter_lp(order, hz, s);
	long pad = 3 * (2 * ns + 1);
	if (pad > n - 1) pad = n > 1 ? n - 1 : 0;
	long m = n + 2 * pad;
	float *e = malloc(sizeof(float) * 2 * (size_t)m);
	if (!e) { memcpy(low, x, sizeof(float) * 2 * (size_t)n); return; }
	for (int ch = 0; ch < 2; ch++) {
		for (long i = 0; i < pad; i++) {
			e[2 * i + ch] = 2 * x[ch] - x[2 * (pad - i) + ch];
			e[2 * (pad + n + i) + ch] = 2 * x[2 * (n - 1) + ch] - x[2 * (n - 2 - i) + ch];
		}
		for (long i = 0; i < n; i++) e[2 * (pad + i) + ch] = x[2 * i + ch];
		sosfilt_ch(s, ns, e, m, ch, e[ch], 0);
		sosfilt_ch(s, ns, e, m, ch, e[2 * (m - 1) + ch], 1);
	}
	memcpy(low, e + 2 * pad, sizeof(float) * 2 * (size_t)n);
	free(e);
}

static void sosfilt_lp(float *x, long n, int order, double hz) {
	Sos s[4];
	int ns = butter_lp(order, hz, s);
	sosfilt_ch(s, ns, x, n, 0, NAN, 0);
	sosfilt_ch(s, ns, x, n, 1, NAN, 0);
}

// ---------------------------------------------------------------- envelopes

// raised-cosine ramp from v0 (before t0) to v1 (after t1)
static inline double ramp(double t, double t0, double t1, double v0, double v1) {
	double u = (t - t0) / fmax(t1 - t0, 1e-9);
	u = u < 0 ? 0 : (u > 1 ? 1 : u);
	return v0 + (v1 - v0) * (0.5 - 0.5 * cos(M_PI * u));
}

// ---------------------------------------------------------------- FFT convolution (vDSP), one channel of stereo

static int fft_convolve(const float *x, long nx, const float *h, long nh, float *y /* nx + nh - 1, mono */) {
	long need = nx + nh - 1, n = 1;
	int log2n = 0;
	while (n < need) { n <<= 1; log2n++; }
	FFTSetup setup = vDSP_create_fftsetup(log2n, kFFTRadix2);
	float *buf = calloc((size_t)n, sizeof(float)), *xr = malloc(sizeof(float) * n / 2), *xi = malloc(sizeof(float) * n / 2),
		*hr = malloc(sizeof(float) * n / 2), *hi = malloc(sizeof(float) * n / 2);
	if (!setup || !buf || !xr || !xi || !hr || !hi) {
		if (setup) vDSP_destroy_fftsetup(setup);
		free(buf); free(xr); free(xi); free(hr); free(hi);
		return -1;
	}
	DSPSplitComplex X = { xr, xi }, H = { hr, hi };
	memcpy(buf, x, sizeof(float) * nx);
	vDSP_ctoz((const DSPComplex *)buf, 2, &X, 1, n / 2);
	memset(buf, 0, sizeof(float) * n);
	memcpy(buf, h, sizeof(float) * nh);
	vDSP_ctoz((const DSPComplex *)buf, 2, &H, 1, n / 2);
	vDSP_fft_zrip(setup, &X, 1, log2n, kFFTDirection_Forward);
	vDSP_fft_zrip(setup, &H, 1, log2n, kFFTDirection_Forward);
	float dc = xr[0] * hr[0], ny = xi[0] * hi[0];   // packed DC and Nyquist are real
	vDSP_zvmul(&X, 1, &H, 1, &X, 1, n / 2, 1);
	xr[0] = dc; xi[0] = ny;
	vDSP_fft_zrip(setup, &X, 1, log2n, kFFTDirection_Inverse);
	vDSP_ztoc(&X, 1, (DSPComplex *)buf, 2, n / 2);
	float scale = 1.0f / (4.0f * (float)n);   // forward gives 2x the DFT (twice), inverse n x
	vDSP_vsmul(buf, 1, &scale, y, 1, need);
	vDSP_destroy_fftsetup(setup);
	free(buf); free(xr); free(xi); free(hr); free(hi);
	return 0;
}

// ---------------------------------------------------------------- ring-out tail: echo and reverb

// Feedback delay, each repeat darker and alternately a little to one side. out: n + delay * ECHO_REPEATS frames.
static void echo(const float *x, long n, long d, float *out) {
	long total = n + d * ECHO_REPEATS;
	memset(out, 0, sizeof(float) * 2 * (size_t)total);
	float *cur = malloc(sizeof(float) * 2 * (size_t)n);
	if (!cur) return;
	memcpy(cur, x, sizeof(float) * 2 * (size_t)n);
	for (int k = 1; k <= ECHO_REPEATS; k++) {
		sosfilt_lp(cur, n, 1, ECHO_LP_HZ);
		for (long i = 0; i < 2 * n; i++) cur[i] *= (float)ECHO_FEEDBACK;
		float *o = out + 2 * k * d;
		for (long i = 0; i < 2 * n; i++) o[i] += cur[i];
		int side = k % 2 ? 0 : 1;   // ping-pong: odd repeats quieter on the left, even ones on the right
		for (long i = 0; i < n; i++) o[2 * i + side] *= 0.8f;
	}
	free(cur);
}

// gaussian noise, fixed seed (the tail sounds the same every time)
typedef struct { uint64_t s; int have; double next; } Rng;
static double rng_uniform(Rng *r) {
	r->s ^= r->s >> 12; r->s ^= r->s << 25; r->s ^= r->s >> 27;
	return ((r->s * 2685821657736338717ULL) >> 11) * (1.0 / 9007199254740992.0);
}
static double rng_normal(Rng *r) {
	if (r->have) { r->have = 0; return r->next; }
	double u1 = rng_uniform(r), u2 = rng_uniform(r);
	if (u1 < 1e-300) u1 = 1e-300;
	double m = sqrt(-2 * log(u1));
	r->next = m * sin(2 * M_PI * u2); r->have = 1;
	return m * cos(2 * M_PI * u2);
}

// Exponentially decaying noise reverb (decay to -60 dB in about 3 * REVERB_DECAY / 6.9 * 6.9 s), stereo.
// out: n + REVERB_S * SR - 1 frames.
static int reverb(const float *x, long n, float *out) {
	long nh = (long)(REVERB_S * SR), ny = n + nh - 1;
	float *ir = malloc(sizeof(float) * 2 * (size_t)nh), *xc = malloc(sizeof(float) * (size_t)n),
		*hc = malloc(sizeof(float) * (size_t)nh), *yc = malloc(sizeof(float) * (size_t)ny);
	int rc = (ir && xc && hc && yc) ? 0 : -1;
	if (rc == 0) {
		Rng r = { 0x9E3779B97F4A7C15ULL, 0, 0 };
		double tau = REVERB_DECAY / 6.9 * 3;
		for (long i = 0; i < nh; i++) {
			double env = exp(-(double)i / SR / tau);
			ir[2 * i] = (float)(rng_normal(&r) * env);
			ir[2 * i + 1] = (float)(rng_normal(&r) * env);
		}
		sosfilt_lp(ir, nh, 1, REVERB_LP_HZ);
		for (int ch = 0; ch < 2 && rc == 0; ch++) {
			double e = 0;
			for (long i = 0; i < nh; i++) e += (double)ir[2 * i + ch] * ir[2 * i + ch];
			float g = (float)(1.0 / sqrt(e));
			for (long i = 0; i < nh; i++) hc[i] = ir[2 * i + ch] * g;
			for (long i = 0; i < n; i++) xc[i] = x[2 * i + ch];
			rc = fft_convolve(xc, n, hc, nh, yc);
			for (long i = 0; i < ny; i++) out[2 * i + ch] = yc[i];
		}
	}
	free(ir); free(xc); free(hc); free(yc);
	return rc;
}

// ---------------------------------------------------------------- limiter

// Look-ahead peak limiter: the gain follows the +/- 5 ms peak envelope down at once and recovers over 150 ms.
static double limit(float *x, long n) {
	long half = (long)(LIMIT_LOOK * SR);   // +/- 5 ms around each sample (scipy maximum_filter1d)
	long size = 2 * half + 1;
	float *a = malloc(sizeof(float) * (size_t)n), *env = malloc(sizeof(float) * (size_t)n);
	long *q = malloc(sizeof(long) * (size_t)n);
	if (!a || !env || !q) { free(a); free(env); free(q); return 0; }
	for (long i = 0; i < n; i++) a[i] = fmaxf(fabsf(x[2 * i]), fabsf(x[2 * i + 1]));
	// sliding maximum over [i - size/2, i + (size - 1)/2]
	long lo = size / 2, hi = (size - 1) / 2, head = 0, tail = 0, next = 0;
	for (long i = 0; i < n; i++) {
		while (next < n && next <= i + hi) {
			while (tail > head && a[q[tail - 1]] <= a[next]) tail--;
			q[tail++] = next++;
		}
		while (q[head] < i - lo) head++;
		env[i] = a[q[head]];
	}
	double k = exp(-1.0 / (LIMIT_RELEASE * SR)), k64 = 1 - pow(k, 64), cur = 1.0, worst = 1.0;
	for (long b = 0; b < n; b += 64) {
		long e = b + 64 < n ? b + 64 : n;
		double g = 1.0;
		for (long i = b; i < e; i++) g = fmin(g, CEILING / fmax(env[i], 1e-9));
		cur = g < cur ? g : cur + (g - cur) * k64;
		if (cur < worst) worst = cur;
		for (long i = b; i < e; i++) { x[2 * i] *= (float)cur; x[2 * i + 1] *= (float)cur; }
	}
	free(a); free(env); free(q);
	return -20 * log10(worst);
}

// ---------------------------------------------------------------- layout

static double median_interval(const double *t, size_t n) {
	if (n < 2) return 0.5;
	double *d = malloc(sizeof(double) * (n - 1));
	for (size_t i = 0; i + 1 < n; i++) d[i] = t[i + 1] - t[i];
	for (size_t i = 1; i < n - 1; i++) for (size_t j = i; j > 0 && d[j - 1] > d[j]; j--) { double s = d[j]; d[j] = d[j - 1]; d[j - 1] = s; }
	size_t m = n - 1;
	double r = m % 2 ? d[m / 2] : 0.5 * (d[m / 2 - 1] + d[m / 2]);
	free(d);
	return r;
}

// ring-out tail: where the send starts, how long it is, and when the wet signal has died away (outgoing clock)
static void ringout_tail(const bf_plan *p, double *s0, long *send_len, long *delay, double *wet_end) {
	double beat_a = p->bar_a / 4;
	*s0 = p->t_last - p->bar_a;
	*send_len = (long)((p->t_stop + 0.3) * SR) - (long)(*s0 * SR);
	*delay = (long)(3 * beat_a / 4 * SR);
	*wet_end = *s0 + (double)(*send_len + *delay * ECHO_REPEATS) / SR + REVERB_S;
}

int bf_seam_layout(const bf_plan *p, const bf_song *a, const bf_song *b, bf_seam *s) {
	memset(s, 0, sizeof(*s));
	if (p->style == BF_STYLE_RINGOUT) {
		double offset = p->t_in - b->beats[0];   // where the incoming file's t = 0 sits on the outgoing clock
		double s0, wet_end; long send_len, delay;
		ringout_tail(p, &s0, &send_len, &delay, &wet_end);
		double in_end = p->t_last + 2 * median_interval(b->beats, b->nbeats);
		s->start = fmax(0, offset);
		s->handoff_from = fmax(fmax(wet_end, in_end), fmin(a->duration, wet_end + MAX_TAIL_AFTER_WET));
		s->end = s->handoff_from + HANDOFF_ROOM;
		s->frames = lround((s->end - s->start) * SR);
		s->t_drop = p->t_last;
		s->b_at_end = s->end - offset;
		s->npieces = 1;
		s->pieces[0] = (bf_piece){ s->start - offset, s->end - offset, 1.0, s->frames };
		return 0;
	}
	double r = p->stretch;
	if (fabs(r - 1) < 0.003) r = 1.0;   // < 0.3 %: under ~60 ms of drift over 20 s; the stretcher is not worth it
	int lock_end = p->drop_bar - p->ease;
#define BAR_T(k) (p->phase_b + (k) * p->bar_b)
	double pos = 0;                      // seconds on the seam clock
	long done = 0;
	int n = 0;
	double len = (lock_end - p->k0) * p->bar_b / r;
	s->pieces[n++] = (bf_piece){ BAR_T(p->k0), BAR_T(lock_end), r, lround((pos + len) * SR) - done };
	pos += len; done += s->pieces[n - 1].length;
	for (int k = 0; k < p->ease && n < BF_SEAM_MAX_PIECES - 1; k++) {
		double f = r + (1 - r) * (k + 0.5) / p->ease;
		len = p->bar_b / f;
		s->pieces[n++] = (bf_piece){ BAR_T(lock_end + k), BAR_T(lock_end + k + 1), f, lround((pos + len) * SR) - done };
		pos += len; done += s->pieces[n - 1].length;
	}
	s->start = p->t_in;
	s->t_drop = s->start + pos;
	double out_end = p->t_end_a + 3 * p->bar_a;   // outgoing gone
	s->handoff_from = fmax(s->t_drop, out_end);
	s->end = s->handoff_from + fmax(HANDOFF_ROOM, 2 * p->bar_b);
	len = s->end - s->t_drop;
	s->pieces[n++] = (bf_piece){ BAR_T(p->drop_bar), BAR_T(p->drop_bar) + len, 1.0, lround((pos + len) * SR) - done };
	done += s->pieces[n - 1].length;
	s->frames = done;
	s->b_at_end = BAR_T(p->drop_bar) + len;
	s->npieces = n;
#undef BAR_T
	return 0;
}

void bf_seam_join(const bf_seam *s, const float *const *parts, float *inc) {
	long at = 0;
	memset(inc, 0, sizeof(float) * 2 * (size_t)s->frames);
	for (int i = 0; i < s->npieces; i++) {
		long len = s->pieces[i].length;
		const float *p = parts[i];
		long xf = i > 0 ? BF_SEAM_XF : 0;
		// fade in over the previous piece's overhang, which is already in inc[at, at + XF) at full level
		for (long k = 0; k < len && at + k < s->frames; k++) {
			float *o = inc + 2 * (at + k);
			if (k < xf) {
				double w = (double)k / (xf - 1) * M_PI_2, gi = sin(w), go = cos(w);
				o[0] = (float)(o[0] * go + p[2 * k] * gi);
				o[1] = (float)(o[1] * go + p[2 * k + 1] * gi);
			} else { o[0] = p[2 * k]; o[1] = p[2 * k + 1]; }
		}
		// this piece's overhang, to be faded out by the next one
		if (i + 1 < s->npieces)
			for (long k = 0; k < BF_SEAM_XF && at + len + k < s->frames; k++) {
				inc[2 * (at + len + k)] = p[2 * (len + k)];
				inc[2 * (at + len + k) + 1] = p[2 * (len + k) + 1];
			}
		at += len;
	}
}

// ---------------------------------------------------------------- mix

int bf_seam_mix(const bf_plan *p, const bf_song *a, const bf_song *b, const bf_seam *s,
                 const float *o, const float *in, float *out, double *peak_db) {
	long n = s->frames;
	float *oL = malloc(sizeof(float) * 2 * (size_t)n), *iL = malloc(sizeof(float) * 2 * (size_t)n);
	if (!oL || !iL) { free(oL); free(iL); return -1; }
	filtfilt_lp(o, n, 4, SPLIT_HZ, oL);
	filtfilt_lp(in, n, 4, SPLIT_HZ, iL);
	int rc = 0;
	if (p->style == BF_STYLE_RINGOUT) {
		double beat_a = p->bar_a / 4, beat_b = median_interval(b->beats, b->nbeats);
		for (long i = 0; i < n; i++) {
			double t = s->start + (double)i / SR;
			double ga = ramp(t, p->t_in, p->t_last, 1, OUT_RECEDE);
			double gol = ramp(t, p->t_last - beat_a / 2, p->t_last, 1, 0) * ga, goh = ramp(t, p->t_in, p->t_last, 1, 0.7) * ga;
			double gih = ramp(t, p->t_in, p->t_last, 0.15, 1), gil = ramp(t, p->t_last, p->t_last + 2 * beat_b, 0, 1);
			for (int c = 0; c < 2; c++) {
				long k = 2 * i + c;
				out[k] = (float)(oL[k] * gol + (o[k] - oL[k]) * goh + (in[k] - iL[k]) * gih + iL[k] * gil);
			}
		}
		// the last two bars and the stop go into an echo synced to 3/16 bar, then a reverb; no bass in the tail
		double s0; long send_len, d;
		double wet_end;
		ringout_tail(p, &s0, &send_len, &d, &wet_end);
		long i0 = (long)(s0 * SR) - lround(s->start * SR), fade = (long)(p->bar_a * SR);
		long echo_len = send_len + d * ECHO_REPEATS, wet_len = echo_len + (long)(REVERB_S * SR) - 1;
		float *send = calloc(2 * (size_t)echo_len, sizeof(float)), *low = malloc(sizeof(float) * 2 * (size_t)send_len),
			*wet_e = malloc(sizeof(float) * 2 * (size_t)echo_len), *wet = malloc(sizeof(float) * 2 * (size_t)wet_len);
		if (!send || !low || !wet_e || !wet || i0 < 0) rc = -1;
		if (rc == 0) {
			for (long i = 0; i < send_len; i++) {
				double g = (i < fade ? (double)i / (fade - 1) : 1.0) * ramp(s0 + (double)i / SR, p->t_in, p->t_last, 1, OUT_RECEDE);
				for (int c = 0; c < 2; c++) send[2 * i + c] = (i0 + i < n) ? (float)(o[2 * (i0 + i) + c] * g) : 0;
			}
			filtfilt_lp(send, send_len, 2, SEND_HP_HZ, low);
			for (long i = 0; i < 2 * send_len; i++) send[i] -= low[i];
			echo(send, send_len, d, wet_e);
			// reverb input: echo * 0.6 + send * 0.4 (send zero-padded to the echo's length)
			for (long i = 0; i < 2 * echo_len; i++) send[i] = wet_e[i] * 0.6f + send[i] * 0.4f;
			rc = reverb(send, echo_len, wet);
		}
		if (rc == 0)
			for (long i = 0; i < wet_len && i0 + i < n; i++)
				for (int c = 0; c < 2; c++)
					out[2 * (i0 + i) + c] += wet[2 * i + c] * 0.9f + (i < echo_len ? wet_e[2 * i + c] * 0.5f : 0);
		free(send); free(low); free(wet_e); free(wet);
		// from handoff_from on only the incoming plays: the outgoing's ending (when it lasts longer) fades over half a second
		if (rc == 0) {
			long f = (long)(0.5 * SR), h = lround((s->handoff_from - s->start) * SR);
			for (long i = h - f; i < n; i++) {
				if (i < 0) continue;
				double g = i < h ? (double)(h - 1 - i) / f : 0.0, t = s->start + (double)i / SR;
				double gih = ramp(t, p->t_in, p->t_last, 0.15, 1), gil = ramp(t, p->t_last, p->t_last + 2 * beat_b, 0, 1);
				for (int c = 0; c < 2; c++) {
					long k = 2 * i + c;
					float incoming = (float)((in[k] - iL[k]) * gih + iL[k] * gil);
					out[k] = incoming + (float)((out[k] - incoming) * g);
				}
			}
		}
	} else {
		double out_end = p->t_end_a + 3 * p->bar_a, e = p->t_end_a, bar = p->bar_a;
		for (long i = 0; i < n; i++) {
			double t = s->start + (double)i / SR;
			double ga = ramp(t, p->t_in, e, 1, OUT_RECEDE);
			double gol = ramp(t, e + bar, out_end, 1, 0) * ga;
			double goh = ramp(t, p->t_in, e, 1, 0.75) * gol;
			double gih = ramp(t, p->t_in, e, 0, 0.8) + ramp(t, e, s->t_drop, 0, 0.2);
			double gil = ramp(t, e - bar / 4, e, 0, 1);
			for (int c = 0; c < 2; c++) {
				long k = 2 * i + c;
				out[k] = (float)(oL[k] * gol + (o[k] - oL[k]) * goh + (in[k] - iL[k]) * gih + iL[k] * gil);
			}
		}
	}
	free(oL); free(iL);
	if (rc != 0) return rc;
	double r = limit(out, n);
	if (peak_db) *peak_db = r;
	return 0;
}
