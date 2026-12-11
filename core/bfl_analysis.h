#ifndef BFL_ANALYSIS_H
#define BFL_ANALYSIS_H

// Track 1 analysis: tempo, beat grid, bars, energy and silences from mono PCM.
// Pure C99, no dependencies beyond libm, so the same code is unit-tested on the Mac and linked into the tweak.
//
// Input contract: mono float samples in [-1, 1] at BFL_SAMPLE_RATE (the caller resamples; on iOS an
// AVAssetReader output with these settings does it).

#include <stddef.h>

#define BFL_SAMPLE_RATE 22050

typedef struct {
	double duration_ms;

	// Tempo. bpm is 0 and bpm_conf 0 when no usable pulse was found (very short, silent or arrhythmic audio).
	double bpm;
	float bpm_conf;       // 0..1; below ~0.35 do not beat-match to it

	// Beat grid, ascending, in ms from the start of the audio.
	int n_beats;
	double *beats_ms;

	// Bars (assumes 4/4): indices into beats_ms of the first beat of each bar.
	int n_bars;
	int *bar_beat;
	int downbeat_phase;   // the most common offset: beats_ms[k] starts a bar when k % 4 == downbeat_phase (bar_beat is exact)
	float downbeat_conf;  // 0..1
	// Diagnostics for tests: the phase each single cue would pick (kick accent, chord change, broadband accent,
	// bass rise), the old kick-only phase, and the share of 8-bar windows that agree with downbeat_phase.
	int cue_phase[4];
	int legacy_phase;
	float downbeat_consistency;

	// Sections: indices into bar_beat of the bars where the sound clearly changes (verse -> chorus, drop ...).
	int n_sections;
	int *section_bar;

	// One value per second of audio, 0..1 on a 24 dB scale below the loudest second.
	int n_sec;
	float *energy;        // broadband loudness
	float *bass;          // low-band (< ~150 Hz) loudness

	// Leading / trailing near-silence, ms.
	double lead_silence_ms;
	double trail_silence_ms;
} bfl_analysis;

// Returns NULL only on allocation failure. Audio shorter than ~8 s yields a valid result with n_beats == 0.
bfl_analysis *bfl_analyze(const float *pcm, size_t n_samples);
void bfl_analysis_free(bfl_analysis *a);

// Local beat grid by least squares over the beats around ms: far steadier than any single detected beat.
// Returns 0 on success; first_beat_ms + n * period_ms is the n-th beat of the stretch.
int bfl_local_grid(const bfl_analysis *a, double ms, int span, double *first_beat_ms, double *period_ms);

#endif
