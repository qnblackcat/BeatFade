#ifndef BFL_PLANNER_H
#define BFL_PLANNER_H

// Track 1 planner: from the analyses of two songs, decide when the outgoing song hands over and for how long.
// It never refuses a pair. The result is always usable; `rung` says how good the evidence behind it was.
//
//   rung 1  tempos can be locked by time-stretch (not executed yet: needs a second player) and both songs have bars
//   rung 2  bar-aligned overlap on the outgoing song's bars; no tempo change
//   rung 3  no usable beat grid: energy- and silence-aware overlap
//   rung 4  no analysis at all: Music's own default (fade at the end), nothing invented

#include "bfl_analysis.h"

typedef struct {
	double duration_ms;            // length of the item as Music reports it
	const bfl_analysis *analysis;  // may be NULL
} bfl_track;

typedef struct {
	double min_fade_s;             // default 3
	double max_fade_s;             // default 16
	double max_lead_s;             // how far before the end the hand-over may start, default 30
	double default_fade_s;         // Music's own Crossfade length, default 4
	double lock_tolerance;         // relative tempo difference below which beats can be locked, default 0.06
	double max_stretch;            // largest relative tempo change the incoming song may be stretched by, default 0.25
} bfl_settings;

typedef struct {
	int rung;                      // 1..4, see above
	double advance_ms;             // advanceTimeForOverlappedPlayback on the outgoing item (its own time)
	double fade_ms;                // length of the volume ramps and of the filter sweep
	double incoming_start_ms;      // where in the incoming item the song should start (0 = its beginning)
	int on_downbeat;               // advance_ms sits on an outgoing bar start
	int on_beat;                   // advance_ms sits on an outgoing beat
	double tempo_ratio;            // outgoing bpm / incoming bpm folded into [0.7, 1.4]; 0 if unknown
	int needs_stretch;             // locking the beats would need the incoming song stretched by tempo_ratio
	int stretch;                   // 1: the renderer should play the incoming song at tempo_ratio (needs_stretch and within max_stretch)
	double swap_ms;                // outgoing item time at which the bass changes hands (a bar start near the middle of the overlap)
	double score;                  // for debugging only
	// Filter intensity 0..1 over the fade (0 = open, 1 = most closed). The renderer maps it to sweepValue.
	double out_filter_start, out_filter_end;
	double in_filter_start, in_filter_end;
} bfl_plan;

void bfl_default_settings(bfl_settings *s);
void bfl_plan_transition(const bfl_track *outgoing, const bfl_track *incoming, const bfl_settings *settings, bfl_plan *plan);

#endif
