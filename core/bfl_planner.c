#include "bfl_planner.h"

#include <math.h>
#include <string.h>

#define AUDIBLE_ENERGY 0.35f   // 24 dB scale: about 16 dB under the loudest second counts as music

void bfl_default_settings(bfl_settings *s) {
	s->min_fade_s = 6.0;      // a real mix, not a quick fade (Apple's AutoMix hands over 20-30 s before the end)
	s->max_fade_s = 32.0;
	s->max_lead_s = 40.0;
	s->default_fade_s = 4.0;
	s->lock_tolerance = 0.06;
	s->max_stretch = 0.25;
}

static double clampd(double x, double lo, double hi) { return x < lo ? lo : (x > hi ? hi : x); }

static int beats_usable(const bfl_analysis *a) {
	return a && a->bpm > 0.0 && a->bpm_conf >= 0.35f && a->n_beats >= 16;
}

static int downbeats_usable(const bfl_analysis *a) {
	return beats_usable(a) && a->downbeat_conf >= 0.25f && a->n_bars >= 4;
}

// Tempo ratio folded by octaves into [0.7, 1.4]: 140 vs 70 BPM is "the same tempo", not a ratio of 2.
static double folded_ratio(double bpm_out, double bpm_in) {
	double r = bpm_out / bpm_in;
	while (r > 1.4) r /= 2.0;
	while (r < 0.7) r *= 2.0;
	return r;
}

// Average of a per-second 0..1 curve over [from_ms, to_ms].
static float avg_energy(const bfl_analysis *a, double from_ms, double to_ms) {
	if (!a || a->n_sec <= 0) return 0.5f;
	int s0 = (int)clampd(from_ms / 1000.0, 0, a->n_sec - 1), s1 = (int)clampd(to_ms / 1000.0, s0, a->n_sec - 1);
	float sum = 0.f;
	for (int s = s0; s <= s1; s++) sum += a->energy[s];
	return sum / (s1 - s0 + 1);
}

// Seconds of real music in (from_ms, to_ms): what an early hand-over would leave unplayed.
static double audible_seconds(const bfl_analysis *a, double from_ms, double to_ms) {
	if (!a || to_ms <= from_ms) return 0.0;
	int s0 = (int)clampd(from_ms / 1000.0, 0, a->n_sec), s1 = (int)clampd(to_ms / 1000.0, s0, a->n_sec);
	double n = 0.0;
	for (int s = s0; s < s1; s++) if (a->energy[s] >= AUDIBLE_ENERGY) n += 1.0;
	return n;
}


// Where to enter the incoming song: skip a quiet intro by landing on a bar (preferably a section start) where the music has
// started in earnest, never more than 30 s in.
static double pick_incoming_entry(const bfl_analysis *ia, double in_start_ms) {
	if (!downbeats_usable(ia)) return in_start_ms;
	double best_score = -1e30, best_t = in_start_ms;
	for (int b = 0; b < ia->n_bars; b++) {
		int k = ia->bar_beat[b];
		if (k < 0 || k >= ia->n_beats) continue;
		double t = ia->beats_ms[k];
		if (t < in_start_ms - 100.0) continue;
		if (t > in_start_ms + 30000.0) break;
		int is_section = 0;
		for (int s = 0; s < ia->n_sections; s++) if (ia->section_bar[s] == b) { is_section = 1; break; }
		double score = 1.5 * avg_energy(ia, t, t + 8000.0)
			- 0.3 * (t - in_start_ms) / 30000.0
			+ (is_section ? 0.6 : 0.0)
			+ (b % 8 == 0 ? 0.2 : 0.0);
		if (score > best_score) { best_score = score; best_t = t; }
	}
	return best_t;
}

static void fill_filters(bfl_plan *p) {
	// Outgoing closes over the fade, incoming opens: the classic filtered crossfade.
	p->out_filter_start = 0.0; p->out_filter_end = 1.0;
	p->in_filter_start = 1.0;  p->in_filter_end = 0.0;
}

void bfl_plan_transition(const bfl_track *out, const bfl_track *in, const bfl_settings *settings, bfl_plan *plan) {
	bfl_settings st;
	if (settings) st = *settings; else bfl_default_settings(&st);
	memset(plan, 0, sizeof(*plan));

	const bfl_analysis *oa = out->analysis, *ia = in->analysis;
	double dur = out->duration_ms;

	// Where the outgoing song's music really ends (dead air at the tail is not worth overlapping).
	double music_end = dur - (oa ? oa->trail_silence_ms : 0.0);
	if (music_end < dur * 0.5) music_end = dur;
	// Where the incoming song really starts.
	double in_start = ia ? ia->lead_silence_ms : 0.0;

	// ---- rung 4: nothing known; do what Music does (but the tail/lead silence cut still applies when it was measured)
	double fade = st.default_fade_s * 1000.0;
	plan->rung = 4;
	plan->fade_ms = fade;
	plan->advance_ms = clampd(music_end - fade, 0.0, dur - 100.0);
	plan->incoming_start_ms = in_start;
	fill_filters(plan);
	plan->swap_ms = plan->advance_ms + fade / 2.0;
	plan->tempo_ratio = 0.0;
	if (!oa) return;

	// ---- rung 3: no usable beat grid; pick a length from the energy at the boundary
	{
		float out_e = avg_energy(oa, music_end - 12000.0, music_end);
		float in_e = ia ? avg_energy(ia, in_start, in_start + 12000.0) : 0.5f;
		double calm = 1.0 - 0.5 * (out_e + in_e);              // 0 loud/loud ... 1 quiet/quiet
		double target_s = clampd(4.0 + 8.0 * calm, st.min_fade_s, st.max_fade_s);
		plan->rung = 3;
		plan->fade_ms = target_s * 1000.0;
		plan->advance_ms = clampd(music_end - plan->fade_ms, 0.0, dur - 100.0);
		plan->score = 0.0;
		plan->swap_ms = plan->advance_ms + plan->fade_ms / 2.0;
	}

	if (!beats_usable(oa)) return;

	// ---- rung 2: overlap on the outgoing song's own bars
	const double bar_ms = 4.0 * 60000.0 / oa->bpm;
	const int use_bars = downbeats_usable(oa);
	double best_score = -1e30;
	int found = 0;
	double best_advance = 0.0, best_fade = 0.0;
	int best_down = 0;

	float out_e = avg_energy(oa, music_end - 12000.0, music_end);
	float in_e = ia ? avg_energy(ia, in_start, in_start + 12000.0) : 0.5f;
	// How long the two songs sound together: long when their tempos are (nearly) the same, shorter when they would drift apart
	// (no time-stretch yet), a little shorter for two loud songs and longer for two calm ones.
	double tempo_gap = 1.0;
	if (beats_usable(ia)) tempo_gap = fabs(folded_ratio(oa->bpm, ia->bpm) - 1.0);
	// Without time-stretch the beats of two songs with different tempos drift apart, so those pairs get a short overlap.
	double target_s = tempo_gap <= 0.02 ? 24.0 : (tempo_gap <= st.max_stretch ? 16.0 : 8.0);
	double mean_energy = (out_e + in_e) / 2.0;
	target_s *= mean_energy > 0.65f ? 0.85 : (mean_energy < 0.45f ? 1.2 : 1.0);
	double target_fade = clampd(target_s, st.min_fade_s, st.max_fade_s) * 1000.0;

	static const int bars_choices[] = {4, 8, 16};
	// Which beats may start the hand-over: the exact bar starts when the downbeats are trustworthy (they can jump where the song
	// changes meter or phrase), otherwise every 4th beat of the grid (phase unknown, so it is a beat, not a bar start).
	int phase = use_bars ? oa->downbeat_phase : 0;
	int n_candidates = use_bars ? oa->n_bars : (oa->n_beats - phase + 3) / 4;
	for (int idx = 0; idx < n_candidates; idx++) {
		int k = use_bars ? oa->bar_beat[idx] : phase + idx * 4;
		if (k < 0 || k >= oa->n_beats) continue;
		double d = oa->beats_ms[k];
		if (d < music_end - st.max_lead_s * 1000.0 || d > music_end - st.min_fade_s * 1000.0) continue;
		// a bar where the sound clearly changes (an outro, a breakdown) is the natural place to hand over
		int is_section = 0;
		if (use_bars) for (int s = 0; s < oa->n_sections; s++) if (oa->section_bar[s] == idx) { is_section = 1; break; }
		// bars from the end of the music, counted back from the last bar start: phrases are usually 4 or 8 bars long
		int bars_back = (int)lround((music_end - d) / bar_ms);
		for (unsigned c = 0; c < sizeof(bars_choices) / sizeof(bars_choices[0]); c++) {
			double f = bars_choices[c] * bar_ms;
			if (f < st.min_fade_s * 1000.0 || f > st.max_fade_s * 1000.0) continue;
			double end = d + f;
			if (end > dur) continue;
			// the overlap should end near where the music ends, not leave a lot unplayed nor run past it
			double overrun = end - music_end;
			double skipped = audible_seconds(oa, end, music_end);
			double score = 0.0;
			score -= fabs(overrun) / bar_ms * 0.6;
			score -= skipped * 0.15;
			score -= fabs(f - target_fade) / 1000.0 * (tempo_gap > st.max_stretch ? 0.3 : 0.06);
			if (bars_choices[c] >= 8 && bars_back % 8 == 0) score += 0.3;
			if (bars_back % 4 == 0) score += 0.25;
			if (is_section) score += 0.5;
			if (!use_bars) score -= 0.2;
			if (score > best_score) {
				best_score = score; best_advance = d; best_fade = f; best_down = use_bars; found = 1;
			}
		}
	}
	if (!found) return;   // stays on rung 3

	plan->rung = 2;
	plan->advance_ms = best_advance;
	plan->fade_ms = best_fade;
	plan->on_beat = 1;
	plan->on_downbeat = best_down;
	plan->score = best_score;
	// the bass swap: the bar start (or beat) closest to the middle of the overlap
	{
		double mid = best_advance + best_fade / 2.0, best_d = 1e30;
		plan->swap_ms = mid;
		for (int k = (use_bars ? 0 : oa->downbeat_phase); k < oa->n_beats; k++) {
			double t = oa->beats_ms[k];
			if (use_bars) {
				int is_bar = 0;
				for (int b = 0; b < oa->n_bars; b++) if (oa->bar_beat[b] == k) { is_bar = 1; break; }
				if (!is_bar) continue;
			}
			if (fabs(t - mid) < best_d) { best_d = fabs(t - mid); plan->swap_ms = t; }
			if (t > mid + best_fade) break;
		}
	}
	if (ia) plan->incoming_start_ms = pick_incoming_entry(ia, in_start);

	// ---- rung 1: could the beats be locked? (needs stretch; reported, not executed)
	if (beats_usable(ia)) {
		plan->tempo_ratio = folded_ratio(oa->bpm, ia->bpm);
		plan->needs_stretch = fabs(plan->tempo_ratio - 1.0) > 0.003;
		if (best_down && fabs(plan->tempo_ratio - 1.0) <= st.max_stretch && downbeats_usable(ia)) {
			plan->rung = 1;
			plan->stretch = plan->needs_stretch;
		}
	}
}
