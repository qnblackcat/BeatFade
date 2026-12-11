// SPDX-License-Identifier: GPL-3.0-only
//
// Bar and section finding. This file and bfl_bars.c are a C port of CrossmixBars.kt from Mochy-Music
// (https://github.com/realidkroo/Mochy-Music, tag mochy-8.4.0, GNU GPL v3), by realidkroo and contributors.
// The algorithm (per-beat chord change over two beats before vs after, texture change, kick/snare backbeat,
// a four-state Viterbi over the position in the bar with a jump cost, and section starts from the change of sound
// between four bars before and after) is theirs; the C translation, the per-beat summary of frame features,
// the diagnostics (phase_total, cue_total) and the memory handling are changes made for this project.
// Combined work: GPL-3.0-only.

#ifndef BFL_BARS_H
#define BFL_BARS_H

// What the frame-level analysis keeps for every STFT frame (n frames; chroma holds 12 values per frame).
typedef struct {
	int n;
	const float *onset;      // broadband onset flux
	const float *kick;       // flux below ~160 Hz
	const float *snap;       // flux of snare / clap / hat bands
	const float *chroma;     // 12 per frame, from above ~300 Hz
	const float *rms;
	const float *low_share;  // share of the frame's energy under ~150 Hz
	const float *centroid_hz;
} bfl_frames;

typedef struct {
	int n_beats;
	unsigned char *position;   // per beat: 0 is the one, 1..3 the others
	int *bars;                 // beat index each bar starts on
	int n_bars;
	int *sections;             // bar index each section starts on
	int n_sections;
	// Diagnostics: total evidence for the song starting its first bar on beat g (g = 0..3), overall and per cue
	// (0 backbeat, 1 chord change, 2 texture, 3 low-band accent).
	double phase_total[4];
	double cue_total[4][4];
} bfl_bar_result;

// beat_frames: STFT frame of every beat. Returns 0 on success (n_bars may still be 0 for very short input).
int bfl_find_bars(const int *beat_frames, int n_beats, const bfl_frames *frames, bfl_bar_result *out);
void bfl_bar_result_free(bfl_bar_result *r);

#endif
