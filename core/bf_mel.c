// SPDX-License-Identifier: GPL-3.0-only
#include "bf_mel.h"
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define NFFT 1024
#define LOG2N 10
#define NBINS (NFFT / 2 + 1)
#define FMIN 30.0
#define FMAX 11000.0

struct bf_mel {
	FFTSetup fft;
	float window[NFFT];
	float *fb;                 // NMELS x NBINS
	int lo[BF_NMELS], hi[BF_NMELS];   // non-zero bin range [lo, hi) of each filter
};

// Slaney mel scale (librosa / torchaudio mel_scale="slaney")
static double hz_to_mel(double f) {
	const double sp = 200.0 / 3.0, min_log_hz = 1000.0, min_log_mel = min_log_hz / sp, step = log(6.4) / 27.0;
	return f >= min_log_hz ? min_log_mel + log(f / min_log_hz) / step : f / sp;
}

static double mel_to_hz(double m) {
	const double sp = 200.0 / 3.0, min_log_hz = 1000.0, min_log_mel = min_log_hz / sp, step = log(6.4) / 27.0;
	return m >= min_log_mel ? min_log_hz * exp(step * (m - min_log_mel)) : sp * m;
}

bf_mel *bf_mel_create(void) {
	bf_mel *m = calloc(1, sizeof(*m));
	if (!m) return NULL;
	m->fft = vDSP_create_fftsetup(LOG2N, kFFTRadix2);
	m->fb = calloc(BF_NMELS * NBINS, sizeof(float));
	if (!m->fft || !m->fb) { bf_mel_destroy(m); return NULL; }
	for (int i = 0; i < NFFT; i++) m->window[i] = (float)(0.5 - 0.5 * cos(2.0 * M_PI * i / NFFT));   // periodic Hann
	// torchaudio.functional.melscale_fbanks(norm=None)
	double fpts[BF_NMELS + 2];
	double mmin = hz_to_mel(FMIN), mmax = hz_to_mel(FMAX);
	for (int i = 0; i < BF_NMELS + 2; i++) fpts[i] = mel_to_hz(mmin + (mmax - mmin) * i / (BF_NMELS + 1));
	for (int j = 0; j < BF_NMELS; j++) {
		m->lo[j] = NBINS; m->hi[j] = 0;
		for (int k = 0; k < NBINS; k++) {
			double f = (double)(BF_SR / 2) * k / (NBINS - 1);
			double down = (f - fpts[j]) / (fpts[j + 1] - fpts[j]);
			double up = (fpts[j + 2] - f) / (fpts[j + 2] - fpts[j + 1]);
			double w = fmax(0.0, fmin(down, up));
			m->fb[j * NBINS + k] = (float)w;
			if (w > 0) { if (k < m->lo[j]) m->lo[j] = k; m->hi[j] = k + 1; }
		}
		if (m->hi[j] < m->lo[j]) m->lo[j] = m->hi[j] = 0;
	}
	return m;
}

void bf_mel_destroy(bf_mel *m) {
	if (!m) return;
	if (m->fft) vDSP_destroy_fftsetup(m->fft);
	free(m->fb);
	free(m);
}

size_t bf_mel_frames(size_t n) { return 1 + n / BF_HOP; }

// sample i of the signal reflect-padded by NFFT/2 on both sides (torch.stft center=True, pad_mode="reflect")
static inline float padded(const float *x, long n, long i) {
	i -= NFFT / 2;
	if (i < 0) i = -i;
	if (i >= n) i = 2 * (n - 1) - i;
	return x[i];
}

int bf_mel_compute(bf_mel *m, const float *x, size_t n, float *out) {
	if (!m || !x || !out || n <= NFFT / 2) return -1;
	size_t frames = bf_mel_frames(n);
	float buf[NFFT], re[NFFT / 2], im[NFFT / 2], mag[NBINS];
	DSPSplitComplex z = { re, im };
	const float scale = 0.5f / sqrtf((float)NFFT);   // vDSP's real FFT returns 2x the DFT; normalized="frame_length"
	for (size_t t = 0; t < frames; t++) {
		long s = (long)(t * BF_HOP);
		if (s >= NFFT / 2 && s + NFFT / 2 <= (long)n) memcpy(buf, x + s - NFFT / 2, sizeof(buf));
		else for (int i = 0; i < NFFT; i++) buf[i] = padded(x, (long)n, s + i);
		vDSP_vmul(buf, 1, m->window, 1, buf, 1, NFFT);
		vDSP_ctoz((const DSPComplex *)buf, 2, &z, 1, NFFT / 2);
		vDSP_fft_zrip(m->fft, &z, 1, LOG2N, kFFTDirection_Forward);
		mag[0] = fabsf(re[0]) * scale;
		mag[NBINS - 1] = fabsf(im[0]) * scale;
		for (int k = 1; k < NFFT / 2; k++) mag[k] = sqrtf(re[k] * re[k] + im[k] * im[k]) * scale;
		float *o = out + t * BF_NMELS;
		for (int j = 0; j < BF_NMELS; j++) {
			float acc = 0;
			const float *w = m->fb + j * NBINS;
			for (int k = m->lo[j]; k < m->hi[j]; k++) acc += w[k] * mag[k];
			o[j] = log1pf(1000.0f * acc);
		}
	}
	return 0;
}
