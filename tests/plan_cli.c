// Host test tool: plan_cli <outgoing.f32> <incoming.f32>  -> the plan for that pair, as JSON.
#include <stdio.h>
#include <stdlib.h>
#include "../core/bfl_planner.h"

static float *load(const char *path, size_t *n) {
	FILE *f = fopen(path, "rb");
	if (!f) { perror(path); exit(1); }
	fseek(f, 0, SEEK_END);
	long bytes = ftell(f);
	fseek(f, 0, SEEK_SET);
	*n = (size_t)bytes / sizeof(float);
	float *pcm = malloc(*n * sizeof(float));
	if (!pcm || fread(pcm, sizeof(float), *n, f) != *n) { fprintf(stderr, "read failed\n"); exit(1); }
	fclose(f);
	return pcm;
}

int main(int argc, char **argv) {
	if (argc < 3) { fprintf(stderr, "usage: %s out.f32 in.f32\n", argv[0]); return 2; }
	size_t no, ni;
	float *po = load(argv[1], &no), *pi = load(argv[2], &ni);
	bfl_analysis *ao = bfl_analyze(po, no), *ai = bfl_analyze(pi, ni);
	bfl_track to = {ao->duration_ms, ao}, ti = {ai->duration_ms, ai};
	bfl_plan p;
	bfl_plan_transition(&to, &ti, NULL, &p);
	printf("{\"rung\":%d,\"advance_ms\":%.0f,\"fade_ms\":%.0f,\"incoming_start_ms\":%.0f,\"on_downbeat\":%d,\"on_beat\":%d,"
		"\"tempo_ratio\":%.3f,\"needs_stretch\":%d,\"score\":%.2f,\"out_duration_ms\":%.0f,\"out_trail_ms\":%.0f,"
		"\"out_bpm\":%.1f,\"in_bpm\":%.1f}\n",
		p.rung, p.advance_ms, p.fade_ms, p.incoming_start_ms, p.on_downbeat, p.on_beat, p.tempo_ratio, p.needs_stretch, p.score,
		ao->duration_ms, ao->trail_silence_ms, ao->bpm, ai->bpm);
	bfl_analysis_free(ao); bfl_analysis_free(ai);
	free(po); free(pi);
	return 0;
}
