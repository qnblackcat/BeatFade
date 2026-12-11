// Host test tool: bfl_cli <mono float32le 22050 Hz file>  ->  JSON analysis on stdout.
#include <stdio.h>
#include <stdlib.h>
#include "../core/bfl_analysis.h"

int main(int argc, char **argv) {
	if (argc < 2) { fprintf(stderr, "usage: %s pcm.f32\n", argv[0]); return 2; }
	FILE *f = fopen(argv[1], "rb");
	if (!f) { perror("open"); return 1; }
	fseek(f, 0, SEEK_END);
	long bytes = ftell(f);
	fseek(f, 0, SEEK_SET);
	size_t n = (size_t)bytes / sizeof(float);
	float *pcm = malloc(n * sizeof(float));
	if (!pcm || fread(pcm, sizeof(float), n, f) != n) { fprintf(stderr, "read failed\n"); return 1; }
	fclose(f);

	bfl_analysis *a = bfl_analyze(pcm, n);
	if (!a) { fprintf(stderr, "analysis failed\n"); return 1; }
	printf("{\"duration_ms\":%.1f,\"bpm\":%.3f,\"bpm_conf\":%.3f,\"downbeat_phase\":%d,\"downbeat_conf\":%.3f,"
		"\"consistency\":%.3f,\"cue_phase\":[%d,%d,%d,%d],\"legacy_phase\":%d,\"lead_silence_ms\":%.0f,\"trail_silence_ms\":%.0f,\"n_beats\":%d,\"n_bars\":%d,\"n_sections\":%d,\"sections\":[",
		a->duration_ms, a->bpm, a->bpm_conf, a->downbeat_phase, a->downbeat_conf, a->downbeat_consistency, a->cue_phase[0], a->cue_phase[1], a->cue_phase[2], a->cue_phase[3], a->legacy_phase, a->lead_silence_ms, a->trail_silence_ms, a->n_beats, a->n_bars, a->n_sections);
	for (int i = 0; i < a->n_sections; i++) printf("%s%d", i ? "," : "", a->section_bar[i]);
	printf("],\"beats_ms\":[");
	for (int i = 0; i < a->n_beats; i++) printf("%s%.1f", i ? "," : "", a->beats_ms[i]);
	printf("],\"energy\":[");
	for (int i = 0; i < a->n_sec; i++) printf("%s%.3f", i ? "," : "", a->energy[i]);
	printf("],\"bass\":[");
	for (int i = 0; i < a->n_sec; i++) printf("%s%.3f", i ? "," : "", a->bass[i]);
	printf("]}\n");
	bfl_analysis_free(a);
	free(pcm);
	return 0;
}
