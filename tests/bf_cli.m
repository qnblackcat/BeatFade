// SPDX-License-Identifier: GPL-3.0-only
// Mac test driver for the BeatFade core (same sources as the tweak).
//   bf_cli analyze MODEL.mlmodelc AUDIO OUT.json [whole] [cpu]
//                                                      beats, downbeats, energy envelope (+ timings); by default only the
//                                                      first and last ~89 s of a long song, on the GPU
//   bf_cli plan A.json B.json [ringout|beatmatch]     transition plan as JSON (A outgoing, B incoming)
//   bf_cli decode AUDIO OUT.f32 [START DUR]          44.1 kHz stereo float32 through BFDecode
//   bf_cli render A.json B.json OUT.wav [ringout|beatmatch] [full]
//                                                      the seam (or, with full, A as written + seam + B as written)
#import <Foundation/Foundation.h>
#import "BFAnalyzer.h"
#include "core/bf_plan.h"
#import "BFSeam.h"
#import "BFAudio.h"

static NSArray *Doubles(const double *v, size_t n) {
	NSMutableArray *a = [NSMutableArray arrayWithCapacity:n];
	for (size_t i = 0; i < n; i++) [a addObject:@(v[i])];
	return a;
}

static NSDictionary *SongJSON(const bf_song *s, NSString *path) {
	NSMutableArray *e = [NSMutableArray arrayWithCapacity:s->nenergy];
	for (size_t i = 0; i < s->nenergy; i++) [e addObject:@(s->energy[i])];
	return @{ @"path": path, @"dur": @(s->duration), @"beats": Doubles(s->beats, s->nbeats),
		@"downbeats": Doubles(s->downbeats, s->ndownbeats), @"energy": e, @"head_end": @(s->head_end), @"tail_start": @(s->tail_start) };
}

static double *DoubleArray(NSArray *a, size_t *n) {
	*n = a.count;
	double *v = malloc(sizeof(double) * (a.count + 1));
	for (size_t i = 0; i < a.count; i++) v[i] = [a[i] doubleValue];
	return v;
}

static BOOL LoadSong(const char *path, bf_song *s) {
	NSData *data = [NSData dataWithContentsOfFile:@(path)];
	NSDictionary *j = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
	if (!j) return NO;
	s->duration = [j[@"dur"] doubleValue];
	s->head_end = j[@"head_end"] ? [j[@"head_end"] doubleValue] : s->duration;   // older files: the whole song
	s->tail_start = [j[@"tail_start"] doubleValue];
	s->beats = DoubleArray(j[@"beats"], &s->nbeats);
	s->downbeats = DoubleArray(j[@"downbeats"], &s->ndownbeats);
	NSArray *e = j[@"energy"];
	s->nenergy = e.count;
	s->energy = malloc(sizeof(float) * (e.count + 1));
	for (size_t i = 0; i < e.count; i++) s->energy[i] = [e[i] floatValue];
	return YES;
}

static NSDictionary *PlanJSON(const bf_plan *p) {
	NSMutableDictionary *d = [@{ @"style": p->style == BF_STYLE_BEATMATCH ? @"beatmatch" : @"ringout",
		@"tempoA": @(p->tempo_a), @"tempoB": @(p->tempo_b), @"incoming_factor": @(p->factor), @"BAR_A": @(p->bar_a),
		@"loudA_db": @(p->loud_a), @"loudB_db": @(p->loud_b), @"drop": @(p->drop_b), @"intro": @(p->intro_b),
		@"T_IN": @(p->t_in), @"overlap_bars": @(p->overlap_bars) } mutableCopy];
	if (p->style == BF_STYLE_BEATMATCH)
		[d addEntriesFromDictionary:@{ @"BAR_B": @(p->bar_b), @"PH_B": @(p->phase_b), @"K0": @(p->k0), @"DROP_B": @(p->drop_bar),
			@"EASE": @(p->ease), @"T_END_A": @(p->t_end_a), @"stretch": @(p->stretch) }];
	else
		[d addEntriesFromDictionary:@{ @"T_LAST": @(p->t_last), @"T_STOP": @(p->t_stop), @"beatmatch_rejected": @(p->beatmatch_rejected) }];
	return d;
}

int main(int argc, char **argv) {
	@autoreleasepool {
		if (argc < 2) { fprintf(stderr, "usage: bf_cli analyze|... \n"); return 2; }
		NSString *cmd = @(argv[1]);
		if ([cmd isEqual:@"analyze"] && argc >= 5) {
			BOOL whole = NO, gpu = YES, usedGPU = NO;
			for (int i = 5; i < argc; i++) {
				if (!strcmp(argv[i], "whole")) whole = YES;
				else if (!strcmp(argv[i], "cpu")) gpu = NO;
			}
			NSError *e = nil;
			BFAnalyzer *an = [[BFAnalyzer alloc] initWithModelURL:[NSURL fileURLWithPath:@(argv[2])] error:&e];
			if (!an) { fprintf(stderr, "model: %s\n", e.description.UTF8String); return 1; }
			bf_song s; double t[4];
			NSString *path = @(argv[3]);
			if (![an analyzeURL:[NSURL fileURLWithPath:path] windowed:!whole gpu:gpu song:&s timings:t usedGPU:&usedGPU error:&e]) { fprintf(stderr, "analyze: %s\n", e.description.UTF8String); return 1; }
			NSData *json = [NSJSONSerialization dataWithJSONObject:SongJSON(&s, path) options:0 error:nil];
			[json writeToFile:@(argv[4]) atomically:YES];
			printf("%s: %.1fs (beats known up to %.1fs and from %.1fs), %zu beats, %zu downbeats; decode %.2fs mel %.2fs model %.2fs (%s) post %.3fs\n",
				path.lastPathComponent.UTF8String, s.duration, s.head_end, s.tail_start, s.nbeats, s.ndownbeats, t[0], t[1], t[2], usedGPU ? "GPU" : "CPU", t[3]);
			bf_song_free(&s);
			return 0;
		}
		if ([cmd isEqual:@"plan"] && (argc == 4 || argc == 5)) {
			bf_song a = {0}, b = {0};
			if (!LoadSong(argv[2], &a) || !LoadSong(argv[3], &b)) { fprintf(stderr, "cannot read songs\n"); return 1; }
			int force = argc == 5 ? (strcmp(argv[4], "beatmatch") == 0 ? BF_STYLE_BEATMATCH : BF_STYLE_RINGOUT) : -1;
			bf_plan p;
			if (bf_plan_make(&a, &b, force, &p) != 0) { fprintf(stderr, "no plan\n"); return 1; }
			NSData *json = [NSJSONSerialization dataWithJSONObject:PlanJSON(&p) options:NSJSONWritingSortedKeys error:nil];
			printf("%s\n", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String);
			bf_song_free(&a); bf_song_free(&b);
			return 0;
		}
		if ([cmd isEqual:@"decode"] && (argc == 4 || argc == 6)) {
			NSData *pcm = BFDecode([NSURL fileURLWithPath:@(argv[2])], BF_SEAM_SR, 2, argc == 6 ? atof(argv[4]) : 0, argc == 6 ? atof(argv[5]) : 0, nil);
			return [pcm writeToFile:@(argv[3]) atomically:YES] ? 0 : 1;
		}
		if ([cmd isEqual:@"render"] && argc >= 5) {
			bf_song a = {0}, b = {0};
			NSString *pa = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:@(argv[2])] options:0 error:nil][@"path"];
			NSString *pb = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:@(argv[3])] options:0 error:nil][@"path"];
			if (!LoadSong(argv[2], &a) || !LoadSong(argv[3], &b)) { fprintf(stderr, "cannot read songs\n"); return 1; }
			int force = -1, full = 0;
			for (int i = 5; i < argc; i++) {
				if (!strcmp(argv[i], "beatmatch")) force = BF_STYLE_BEATMATCH;
				else if (!strcmp(argv[i], "ringout")) force = BF_STYLE_RINGOUT;
				else if (!strcmp(argv[i], "full")) full = 1;
			}
			bf_plan p; bf_seam seam; double peak = 0; NSError *e = nil;
			if (bf_plan_make(&a, &b, force, &p) != 0) { fprintf(stderr, "no plan\n"); return 1; }
			CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
			NSURL *ua = [NSURL fileURLWithPath:pa], *ub = [NSURL fileURLWithPath:pb];
			NSData *pcm = BFRenderSeam(ua, ub, &p, &a, &b, &seam, &peak, &e);
			if (!pcm) { fprintf(stderr, "render: %s\n", e.description.UTF8String); return 1; }
			double took = CFAbsoluteTimeGetCurrent() - t0;
			if (full) {
				NSMutableData *all = [NSMutableData dataWithData:BFDecode(ua, BF_SEAM_SR, 2, 0, seam.start, nil)];
				all.length = (NSUInteger)lround(seam.start * BF_SEAM_SR) * 2 * sizeof(float);
				[all appendData:pcm];
				[all appendData:BFDecode(ub, BF_SEAM_SR, 2, seam.b_at_end, 0, nil)];
				pcm = all;
			}
			BFWriteWAV([NSURL fileURLWithPath:@(argv[4])], pcm, BF_SEAM_SR, 2);
			printf("%s: seam %.6f..%.6f (%.1fs), drop/swap %.2f, incoming alone from %.6f, incoming at %.6f at the end; %d pieces; limiter %.1f dB; render %.2fs\n",
				p.style == BF_STYLE_BEATMATCH ? "beatmatch" : "ringout", seam.start, seam.end, seam.end - seam.start, seam.t_drop,
				seam.handoff_from, seam.b_at_end, seam.npieces, peak, took);
			bf_song_free(&a); bf_song_free(&b);
			return 0;
		}
		fprintf(stderr, "bad arguments\n");
		return 2;
	}
}
