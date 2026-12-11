// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#include "core/bf_song.h"

// Song analysis: decode (22050 Hz mono) -> log-mel -> Beat This! (Core ML) -> beats/downbeats, plus the level envelope.
// Not thread-safe: use one instance per queue.
@interface BFAnalyzer : NSObject
// modelURL: the compiled BeatThis .mlmodelc. Returns nil if the model cannot be loaded (on the CPU).
- (instancetype)initWithModelURL:(NSURL *)modelURL error:(NSError **)error;
// Fills *song (free it with bf_song_free). windowed: only the first and last ~89 s of a long song (bf_beats.h).
// gpu: run on the GPU (about 7x faster than the CPU on an A14), falling back to the CPU if that fails; only while the app
// is in the foreground (iOS refuses GPU work from the background). The CPU model also uses the Neural Engine where it can.
// timings (optional) gets decode/mel/model/post seconds; *usedGPU (optional) whether the GPU did the work.
- (BOOL)analyzeURL:(NSURL *)url windowed:(BOOL)windowed gpu:(BOOL)gpu song:(bf_song *)song timings:(double[4])timings
	usedGPU:(BOOL *)usedGPU error:(NSError **)error;
@end
