// SPDX-License-Identifier: GPL-3.0-only
#import "BFAnalyzer.h"
#import "BFAudio.h"
#import <CoreML/CoreML.h>
#include "core/bf_mel.h"
#include "core/bf_beats.h"

@implementation BFAnalyzer {
	NSURL *_modelURL;
	MLModel *_cpu, *_gpu;
	BOOL _gpuFailed;
	BOOL _onGPU;   // which model RunChunks uses
	bf_mel *_mel;
}

static NSError *Err(NSString *what) {
	return [NSError errorWithDomain:@"BF" code:2 userInfo:@{ NSLocalizedDescriptionKey: what }];
}

static MLModel *LoadModel(NSURL *url, MLComputeUnits units, NSError **error) {
	MLModelConfiguration *config = [MLModelConfiguration new];
	config.computeUnits = units;
	return [MLModel modelWithContentsOfURL:url configuration:config error:error];
}

- (instancetype)initWithModelURL:(NSURL *)modelURL error:(NSError **)error {
	if (!(self = [super init])) return nil;
	_modelURL = modelURL;
	MLComputeUnits units = MLComputeUnitsCPUOnly;
	if (@available(iOS 16.0, macOS 13.0, *)) units = MLComputeUnitsCPUAndNeuralEngine;
	_cpu = LoadModel(modelURL, units, error);
	_mel = bf_mel_create();
	if (!_cpu || !_mel) return nil;
	return self;
}

- (void)dealloc { bf_mel_destroy(_mel); }

// MLMultiArray (1, 1500) of any float type -> float
static BOOL CopyOut(MLMultiArray *a, float *out) {
	if (!a || a.count < BF_CHUNK) return NO;
	NSInteger stride = a.strides.lastObject.integerValue;
	switch (a.dataType) {
		case MLMultiArrayDataTypeFloat32: { const float *p = a.dataPointer; for (int i = 0; i < BF_CHUNK; i++) out[i] = p[i * stride]; return YES; }
		case MLMultiArrayDataTypeDouble: { const double *p = a.dataPointer; for (int i = 0; i < BF_CHUNK; i++) out[i] = (float)p[i * stride]; return YES; }
		case MLMultiArrayDataTypeFloat16: { const __fp16 *p = a.dataPointer; for (int i = 0; i < BF_CHUNK; i++) out[i] = (float)p[i * stride]; return YES; }
		default: return NO;
	}
}

// All chunks in one batch call (lets Core ML keep the GPU busy between chunks).
static int RunChunks(void *ctx, const float *spect, int count, float *beat, float *downbeat) {
	BFAnalyzer *self = (__bridge BFAnalyzer *)ctx;
	MLModel *model = self->_onGPU ? self->_gpu : self->_cpu;
	@autoreleasepool {
		NSMutableArray<id<MLFeatureProvider>> *inputs = [NSMutableArray arrayWithCapacity:count];
		for (int c = 0; c < count; c++) {
			MLMultiArray *a = [[MLMultiArray alloc] initWithShape:@[@1, @BF_CHUNK, @BF_NMELS] dataType:MLMultiArrayDataTypeFloat32 error:nil];
			if (!a) return -1;
			memcpy(a.dataPointer, spect + (size_t)c * BF_CHUNK * BF_NMELS, sizeof(float) * BF_CHUNK * BF_NMELS);
			MLDictionaryFeatureProvider *in = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{ @"spect": a } error:nil];
			if (!in) return -1;
			[inputs addObject:in];
		}
		NSError *e = nil;
		id<MLBatchProvider> out = [model predictionsFromBatch:[[MLArrayBatchProvider alloc] initWithFeatureProviderArray:inputs] error:&e];
		if (!out || out.count != count) return -1;
		for (int c = 0; c < count; c++) {
			id<MLFeatureProvider> f = [out featuresAtIndex:c];
			if (!CopyOut([f featureValueForName:@"beat"].multiArrayValue, beat + (size_t)c * BF_CHUNK)
				|| !CopyOut([f featureValueForName:@"downbeat"].multiArrayValue, downbeat + (size_t)c * BF_CHUNK)) return -1;
		}
	}
	return 0;
}

- (BOOL)analyzeURL:(NSURL *)url windowed:(BOOL)windowed gpu:(BOOL)gpu song:(bf_song *)song timings:(double[4])timings
	usedGPU:(BOOL *)usedGPU error:(NSError **)error {
	memset(song, 0, sizeof(*song));
	if (usedGPU) *usedGPU = NO;
	if (gpu && !_gpu && !_gpuFailed) {
		_gpu = LoadModel(_modelURL, MLComputeUnitsAll, nil);
		if (!_gpu) _gpuFailed = YES;
	}
	CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
	NSData *pcm = BFDecode(url, BF_SR, 1, 0, 0, error);
	if (!pcm) return NO;
	const float *x = pcm.bytes;
	size_t n = pcm.length / sizeof(float);
	if (n < BF_SR) { if (error) *error = Err(@"too short"); return NO; }
	CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
	size_t frames = bf_mel_frames(n);
	float *mel = malloc(sizeof(float) * frames * BF_NMELS), *beat = malloc(sizeof(float) * frames), *down = malloc(sizeof(float) * frames);
	BOOL ok = mel && beat && down && bf_mel_compute(_mel, x, n, mel) == 0;
	CFAbsoluteTime t2 = CFAbsoluteTimeGetCurrent();
	double head_end = 0, tail_start = 0;
	if (ok) {
		_onGPU = gpu && _gpu;
		int rc = bf_beats_logits(mel, frames, windowed, RunChunks, (__bridge void *)self, beat, down, &head_end, &tail_start);
		if (rc != 0 && _onGPU) {   // e.g. the app went to the background mid-way: again on the CPU
			_onGPU = NO;
			rc = bf_beats_logits(mel, frames, windowed, RunChunks, (__bridge void *)self, beat, down, &head_end, &tail_start);
		}
		ok = rc == 0;
		if (usedGPU) *usedGPU = ok && _onGPU;
	}
	CFAbsoluteTime t3 = CFAbsoluteTimeGetCurrent();
	ok = ok && bf_beats_peaks(beat, down, frames, &song->beats, &song->nbeats, &song->downbeats, &song->ndownbeats) == 0;
	free(mel); free(beat); free(down);
	if (ok) {
		song->duration = (double)n / BF_SR;
		song->head_end = fmin(head_end, song->duration);
		song->tail_start = tail_start;
		song->nenergy = n / BF_HOP;
		song->energy = malloc(sizeof(float) * song->nenergy);
		if (!song->energy) ok = NO;
		for (size_t i = 0; ok && i < song->nenergy; i++) {
			double acc = 0;
			for (size_t k = 0; k < BF_HOP; k++) { double v = x[i * BF_HOP + k]; acc += v * v; }
			song->energy[i] = (float)(acc / BF_HOP);
		}
	}
	if (!ok) { bf_song_free(song); if (error && !*error) *error = Err(@"analysis failed"); return NO; }
	if (timings) { timings[0] = t1 - t0; timings[1] = t2 - t1; timings[2] = t3 - t2; timings[3] = CFAbsoluteTimeGetCurrent() - t3; }
	return YES;
}

@end
