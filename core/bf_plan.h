// SPDX-License-Identifier: GPL-3.0-only
// Transition planner (prototype/planner.py in C). Picks the style from the tempo ratio and computes its parameters
// from the two songs' beats, downbeats and level envelopes. Rules approved by the owner:
//   - tempos folded to one metrical level (86..172 BPM); incoming factor f = tempoA / tempoB
//   - beat-match only if the incoming is sped up <= 10 % or slowed down <= 7 %, else ring-out + reverb, no tempo change
//   - the incoming drop always plays at its own tempo; overlap <= 30 s (+ ~5 s ring-out tail); no loudness matching
// All times are seconds in the song's own clock (A = outgoing, B = incoming).
#pragma once
#include "bf_song.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum { BF_STYLE_RINGOUT = 0, BF_STYLE_BEATMATCH = 1 } bf_style;

typedef struct {
	bf_style style;
	double tempo_a, tempo_b;     // BPM, folded
	double factor;               // tempo_a / tempo_b
	double bar_a;                // outgoing bar length
	double loud_a, loud_b;       // 90th percentile of 1 s levels, dB
	double drop_b;               // incoming drop (B clock), or -1 when there is no quiet intro
	double intro_b;              // drop_b - first beat of B (0 without a drop)
	// ring-out
	double t_last;               // outgoing bar line where the bass changes hands
	double t_stop;               // outgoing music stops (one bar later)
	double t_in;                 // incoming enters (A clock); in beat-match: where incoming bar k0 sits
	int overlap_bars;
	// beat-match
	double bar_b, phase_b;       // incoming bar grid: bar k starts at phase_b + k * bar_b (B clock)
	double t_end_a;              // end of the outgoing's last loud bar (A clock): incoming bar drop_bar - ease sits here
	double stretch;              // bar_b / bar_a: speed applied to the locked incoming bars (> 1 = faster)
	int k0, drop_bar, ease;      // incoming bars k0..drop_bar-ease locked, then eased back over `ease` bars
	int beatmatch_rejected;      // the tempo allowed beat-match but the incoming had no usable intro
} bf_plan;

// force_style: -1 = by the rules, else BF_STYLE_* (for tests). Returns 0 on success.
int bf_plan_make(const bf_song *a, const bf_song *b, int force_style, bf_plan *plan);

// Rules of Apple's iOS 26 TransitionPlanner (RESEARCH.md 2.6) applied to a ring-out plan from bf_plan_make, in order:
//   - both songs in 4 beats per bar
//   - A does not fade out over the overlap (> 1 dB/s): the bass swap moves back bar by bar, at most 16 bars
//   - seam length (incoming entry to A's stop) <= min(60 s, (song - 30 s) / 2) for both songs: fewer overlap bars
//   - A's beats steady over the overlap (no interval more than 31 ms off): the overlap shrinks to its steady end
// The plan's t_in / t_last / t_stop / overlap_bars are changed in place. Returns 0 when the plan is still usable
// (`note` says what changed, empty when nothing did), -1 when Apple would not mix the pair (`note` says why).
// Plans of another style are left alone.
int bf_plan_apple_rules(const bf_song *a, const bf_song *b, bf_plan *plan, char *note, size_t note_size);

// Our vocal rule, after bf_plan_apple_rules: when both songs sing at once over a ring-out plan's overlap (vocal spans
// from Apple's analysis, bf_song.vocals), the overlap moves back up to 8 bars in A and/or gets up to 8 bars shorter
// (never under 4) to where they clash least, keeping Apple's fade-out and steady-beat rules; each bar given up must buy
// a real drop in the clash. Returns the bars moved plus cut (0: left as it was), -1 when a song's vocals are unknown.
// `note` says what it found.
int bf_plan_vocals(const bf_song *a, const bf_song *b, bf_plan *plan, char *note, size_t note_size);

// Caps a ring-out plan's seam (incoming entry to A's stop, one bar after the bass swap) at max_s by bringing the incoming
// in later, the bass swap and A's stop staying where they are; at least min_bars of overlap are kept. Returns the bars
// cut (0: already that short or another style), `note` says what changed.
int bf_plan_cap_seam(bf_plan *plan, double max_s, int min_bars, char *note, size_t note_size);

#ifdef __cplusplus
}
#endif
