// SPDX-License-Identifier: GPL-3.0-only
// Renders the seam of a planned transition (prototype ringout.py / beatmatch.py in C), 44.1 kHz stereo interleaved.
// Only the stretch of time where the output differs from the two songs as written is rendered:
//   before `start` the outgoing song plays as written, after `end` the incoming one does (from `b_at_end`).
//   Over [handoff_from, end] (at least 6 s) the seam is the incoming song alone, at its own speed, so incoming position
//   = b_at_end - (end - t) there: the player can hand back to Music's incoming item anywhere in that window.
// The caller decodes the outgoing song over [start, end) and builds the incoming track from `pieces` (decoded, and
// time-stretched where factor != 1 with AVFoundation's spectral time-pitch); this file does all the rest.
#pragma once
#include "bf_plan.h"

#define BF_SEAM_SR 44100
#define BF_SEAM_XF 353            // 8 ms: each piece is delivered with this many extra samples to cross-fade into the next
#define BF_SEAM_MAX_PIECES 8

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
	double src0, src1;   // incoming song, its own clock (src0 may be < 0: silence before the file starts)
	double factor;       // speed (> 1 = faster); 1 = as written
	long length;         // output samples this piece covers on the seam clock (without the BF_SEAM_XF extra)
} bf_piece;

typedef struct {
	double start, end;   // seam on the outgoing clock (seconds)
	long frames;         // (end - start) * 44100
	double b_at_end;     // incoming position playing at `end`: hand back to the incoming item there
	double t_drop;       // beat-match: where the incoming drop plays (outgoing clock); ring-out: incoming bass in
	double handoff_from; // from here to `end` the seam is the incoming song alone (at its own speed): the handoff window
	int npieces;
	bf_piece pieces[BF_SEAM_MAX_PIECES];   // in order; their lengths add up to frames
} bf_seam;

// Lays out the seam for a plan. Returns 0 on success.
int bf_seam_layout(const bf_plan *plan, const bf_song *a, const bf_song *b, bf_seam *seam);

// Joins the pieces (each pieces[i].length + BF_SEAM_XF samples, stereo interleaved) into the incoming track
// (seam->frames samples): every piece starts exactly on its slot, the previous one's extra samples fade out over it.
void bf_seam_join(const bf_seam *seam, const float *const *parts, float *incoming);

// Mixes the seam. outgoing: the outgoing song over [start, end) (zeros past its end); incoming: from bf_seam_join.
// out: seam->frames stereo samples (may alias neither input). peak_reduction_db (optional): the limiter's maximum.
// Returns 0 on success.
int bf_seam_mix(const bf_plan *plan, const bf_song *a, const bf_song *b, const bf_seam *seam,
                 const float *outgoing, const float *incoming, float *out, double *peak_reduction_db);

#ifdef __cplusplus
}
#endif
