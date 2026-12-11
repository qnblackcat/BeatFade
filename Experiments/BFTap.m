// SPDX-License-Identifier: GPL-3.0-only
#import "BFTap.h"
#import "BFLog.h"
#include <MediaToolbox/MediaToolbox.h>
#include <math.h>

#define BF_STAGES 2            // two biquads = 24 dB/octave
#define BF_MAX_CHANNELS 2
#define BF_GLIDE_S 0.03        // dry <-> high-passed, as Mochy does it, so the swap does not click

typedef struct { double b0, b1, b2, a1, a2; } Coef;
typedef struct { double z1, z2; } State;

typedef struct {
	double swap, cutoff, rate;
	int outgoing, channels, interleaved, supported, logged;
	Coef coef;
	State state[BF_MAX_CHANNELS][BF_STAGES];
} TapContext;

static void DesignHighPass(TapContext *c) {
	// RBJ high-pass, Butterworth Q
	double w0 = 2.0 * M_PI * c->cutoff / c->rate, cs = cos(w0), alpha = sin(w0) / (2.0 * 0.70710678);
	double a0 = 1.0 + alpha;
	c->coef = (Coef){ (1.0 + cs) / 2.0 / a0, -(1.0 + cs) / a0, (1.0 + cs) / 2.0 / a0, -2.0 * cs / a0, (1.0 - alpha) / a0 };
}

static void TapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **storageOut) { *storageOut = clientInfo; }

static void TapFinalize(MTAudioProcessingTapRef tap) { free(MTAudioProcessingTapGetStorage(tap)); }

static void TapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *format) {
	TapContext *c = MTAudioProcessingTapGetStorage(tap);
	c->rate = format->mSampleRate;
	c->channels = (int)format->mChannelsPerFrame;
	c->interleaved = !(format->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
	c->supported = format->mFormatID == kAudioFormatLinearPCM && (format->mFormatFlags & kAudioFormatFlagIsFloat)
		&& format->mBitsPerChannel == 32 && c->channels >= 1 && c->channels <= BF_MAX_CHANNELS;
	DesignHighPass(c);
	memset(c->state, 0, sizeof(c->state));
	BFLog(@"tap: prepare %s tap, %.0f Hz, %d ch, flags 0x%x, %u bits, supported %d, swap at %.2fs",
		c->outgoing ? "outgoing" : "incoming", c->rate, c->channels, (unsigned)format->mFormatFlags, (unsigned)format->mBitsPerChannel, c->supported, c->swap);
}

static void TapUnprepare(MTAudioProcessingTapRef tap) {}

static inline double Biquad(const Coef *k, State *s, double x) {
	double y = k->b0 * x + s->z1;
	s->z1 = k->b1 * x - k->a1 * y + s->z2;
	s->z2 = k->b2 * x - k->a2 * y;
	return y;
}

static void TapProcess(MTAudioProcessingTapRef tap, CMItemCount frames, MTAudioProcessingTapFlags flags,
		AudioBufferList *buffers, CMItemCount *framesOut, MTAudioProcessingTapFlags *flagsOut) {
	TapContext *c = MTAudioProcessingTapGetStorage(tap);
	CMTimeRange range;
	OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut);
	if (status != noErr || !c->supported || !*framesOut) return;
	double start = CMTimeGetSeconds(range.start);
	if (!isfinite(start)) return;
	if (!c->logged) { c->logged = 1; BFLog(@"tap: first buffer of %s tap at item time %.3fs (%ld frames)", c->outgoing ? "outgoing" : "incoming", start, (long)*framesOut); }

	double glide = BF_GLIDE_S * c->rate;
	for (CMItemCount i = 0; i < *framesOut; i++) {
		// 0 = dry, 1 = high-passed; relative to the swap point in samples
		double t = ((start + (double)i / c->rate) - c->swap) * c->rate;
		double after = t <= 0 ? 0.0 : (t >= glide ? 1.0 : t / glide);
		double w = c->outgoing ? after : 1.0 - after;
		for (int ch = 0; ch < c->channels; ch++) {
			float *sample;
			if (c->interleaved) sample = (float *)buffers->mBuffers[0].mData + i * c->channels + ch;
			else { if ((UInt32)ch >= buffers->mNumberBuffers) continue; sample = (float *)buffers->mBuffers[ch].mData + i; }
			double x = *sample, y = x;
			for (int s = 0; s < BF_STAGES; s++) y = Biquad(&c->coef, &c->state[ch][s], y);
			*sample = (float)(x * (1.0 - w) + y * w);
		}
	}
}

MTAudioProcessingTapRef BFCreateBassSwapTap(double swapSeconds, BOOL outgoing, double cutoffHz) {
	TapContext *c = calloc(1, sizeof(TapContext));
	if (!c) return NULL;
	c->swap = swapSeconds; c->outgoing = outgoing; c->cutoff = cutoffHz; c->rate = 44100;
	MTAudioProcessingTapCallbacks callbacks = { kMTAudioProcessingTapCallbacksVersion_0, c, TapInit, TapFinalize, TapPrepare, TapUnprepare, TapProcess };
	MTAudioProcessingTapRef tap = NULL;
	OSStatus status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap);
	if (status != noErr || !tap) { BFLog(@"tap: create failed (%d)", (int)status); free(c); return NULL; }
	return tap;
}
