// SPDX-License-Identifier: GPL-3.0-only
#include "bf_song.h"
#include "bf_mel.h"
#include <math.h>
#include <stdlib.h>

void bf_song_free(bf_song *s) {
	if (!s) return;
	free(s->beats); free(s->downbeats); free(s->energy); free(s->vocals);
	s->beats = s->downbeats = s->vocals = NULL; s->energy = NULL;
	s->nbeats = s->ndownbeats = s->nenergy = s->nvocals = 0;
	s->vocals_known = 0;
}

double bf_song_db(const bf_song *s, double t0, double t1) {
	long i0 = lround(t0 * BF_FPS), i1 = lround(t1 * BF_FPS);
	if (i0 < 0) i0 = 0;
	if (i1 > (long)s->nenergy) i1 = (long)s->nenergy;
	if (i1 <= i0) return -120.0;
	double acc = 0;
	for (long i = i0; i < i1; i++) acc += s->energy[i];
	return 10.0 * log10(acc / (double)(i1 - i0) + 1e-12);
}
