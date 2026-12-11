// SPDX-License-Identifier: GPL-3.0-only
#import "BFLEngine.h"
#import "BFLog.h"
#include "core/bfl_analysis.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreMedia/CoreMedia.h>

@interface AVPlayerItem (BFLEnginePrivate)
- (id)contentItemID; // category from MediaPlaybackCore
@end

static NSString *BFLKey(AVPlayerItem *item) {
	id content = [item contentItemID];
	if ([content isKindOfClass:[NSString class]] && [(NSString *)content length]) return content;
	return [NSString stringWithFormat:@"%p", item];
}

@implementation BFLEngine {
	dispatch_queue_t _work;                                   // one analysis at a time, low priority
	NSMutableDictionary<NSString *, NSValue *> *_analyses;    // key -> bfl_analysis *
	NSMutableSet<NSString *> *_pending;
	NSMutableSet<NSString *> *_failed;
	NSMapTable<AVPlayerItem *, AVPlayerItem *> *_next;        // weak -> weak
	NSMapTable<AVPlayerItem *, AVPlayerItem *> *_previous;
}

+ (instancetype)shared {
	static BFLEngine *engine;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ engine = [BFLEngine new]; });
	return engine;
}

- (instancetype)init {
	if ((self = [super init])) {
		dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
		_work = dispatch_queue_create("com.qn.beatfade.analysis", attr);
		_analyses = [NSMutableDictionary dictionary];
		_pending = [NSMutableSet set];
		_failed = [NSMutableSet set];
		_next = [NSMapTable weakToWeakObjectsMapTable];
		_previous = [NSMapTable weakToWeakObjectsMapTable];
	}
	return self;
}

#pragma mark - Linking

- (void)linkItem:(AVPlayerItem *)item after:(AVPlayerItem *)previous {
	if (!item) return;
	if (!previous || previous == item) { [self noteItem:item]; return; }   // the first item of a queue has no predecessor
	@synchronized (self) {
		AVPlayerItem *old = [_previous objectForKey:item];
		if (old && old != previous) [_next removeObjectForKey:old];
		AVPlayerItem *displaced = [_next objectForKey:previous];
		if (displaced && displaced != item) [_previous removeObjectForKey:displaced];
		[_next setObject:item forKey:previous];
		[_previous setObject:previous forKey:item];
	}
	[self noteItem:previous];
	[self noteItem:item];
}

- (AVPlayerItem *)successorOf:(AVPlayerItem *)item { @synchronized (self) { return [_next objectForKey:item]; } }
- (AVPlayerItem *)predecessorOf:(AVPlayerItem *)item { @synchronized (self) { return [_previous objectForKey:item]; } }

#pragma mark - Analysis

- (bfl_analysis *)analysisForKey:(NSString *)key {
	@synchronized (self) { return (bfl_analysis *)[_analyses[key] pointerValue]; }
}

- (void)noteItem:(AVPlayerItem *)item {
	if (!item) return;
	NSString *key = BFLKey(item);
	@synchronized (self) {
		if (_analyses[key] || [_pending containsObject:key] || [_failed containsObject:key]) return;
		[_pending addObject:key];
	}
	AVAsset *asset = item.asset;
	dispatch_async(_work, ^{ [self analyzeAsset:asset key:key item:item]; });
}

// Decodes the audio to mono float at 22.05 kHz with AVAssetReader (fails for protected or streamed content).
- (NSData *)decodeAsset:(AVAsset *)asset error:(NSString **)reason {
	NSError *error = nil;
	AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
	if (!track) { *reason = @"no audio track"; return nil; }
	AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
	if (!reader) { *reason = [NSString stringWithFormat:@"reader: %@", error]; return nil; }
	NSDictionary *settings = @{
		AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(BFL_SAMPLE_RATE), AVNumberOfChannelsKey: @1,
		AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO,
	};
	AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:settings];
	if (![reader canAddOutput:output]) { *reason = @"cannot add output"; return nil; }
	[reader addOutput:output];
	if (![reader startReading]) { *reason = [NSString stringWithFormat:@"startReading: %@", reader.error]; return nil; }
	NSMutableData *data = [NSMutableData data];
	CMSampleBufferRef buffer;
	while ((buffer = [output copyNextSampleBuffer])) {
		CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
		size_t length = block ? CMBlockBufferGetDataLength(block) : 0;
		if (length) {
			size_t old = data.length;
			[data setLength:old + length];
			CMBlockBufferCopyDataBytes(block, 0, length, (char *)data.mutableBytes + old);
		}
		CFRelease(buffer);
	}
	if (reader.status == AVAssetReaderStatusFailed) { *reason = [NSString stringWithFormat:@"read failed: %@", reader.error]; return nil; }
	return data;
}

- (void)analyzeAsset:(AVAsset *)asset key:(NSString *)key item:(AVPlayerItem *)item {
	CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
	NSString *url = [asset isKindOfClass:[AVURLAsset class]] ? [[(AVURLAsset *)asset URL] absoluteString] : @"(not a URL asset)";
	NSString *reason = nil;
	NSData *pcm = [self decodeAsset:asset error:&reason];
	if (!pcm) {
		BFLog(@"engine: decode FAILED for %@ (%@): %@", key, url, reason);
		@synchronized (self) { [_pending removeObject:key]; [_failed addObject:key]; }
		return;
	}
	double decoded = CFAbsoluteTimeGetCurrent() - start;
	bfl_analysis *analysis = bfl_analyze((const float *)pcm.bytes, pcm.length / sizeof(float));
	if (!analysis) {
		BFLog(@"engine: analysis failed (out of memory?) for %@", key);
		@synchronized (self) { [_pending removeObject:key]; [_failed addObject:key]; }
		return;
	}
	BFLog(@"engine: analysed %@ in %.1fs (decode %.1fs, %.0fs of audio): bpm %.1f conf %.2f, %d beats, %d bars, %d sections, downbeat conf %.2f consistency %.2f, lead %.0f ms trail %.0f ms",
		key, CFAbsoluteTimeGetCurrent() - start, decoded, analysis->duration_ms / 1000.0, analysis->bpm, analysis->bpm_conf, analysis->n_beats,
		analysis->n_bars, analysis->n_sections, analysis->downbeat_conf, analysis->downbeat_consistency, analysis->lead_silence_ms, analysis->trail_silence_ms);
	@synchronized (self) {
		[_pending removeObject:key];
		_analyses[key] = [NSValue valueWithPointer:analysis];
	}
	[self analysisFinishedForItem:item];
}

#pragma mark - Planning

- (BOOL)planForOutgoing:(AVPlayerItem *)outgoing plan:(bfl_plan *)plan {
	AVPlayerItem *incoming = [self successorOf:outgoing];
	if (!incoming) return NO;
	bfl_analysis *oa = [self analysisForKey:BFLKey(outgoing)], *ia = [self analysisForKey:BFLKey(incoming)];
	if (!oa || !ia) return NO;
	double seconds = CMTimeGetSeconds(outgoing.duration);
	bfl_track out = {isfinite(seconds) && seconds > 0 ? seconds * 1000.0 : oa->duration_ms, oa};
	bfl_track in = {ia->duration_ms, ia};
	bfl_plan_transition(&out, &in, NULL, plan);
	return YES;
}

- (void)analysisFinishedForItem:(AVPlayerItem *)item {
	// A pair becomes plannable when the second of its two analyses lands: check the item as outgoing and as incoming.
	AVPlayerItem *candidates[2] = {item, [self predecessorOf:item]};
	for (int i = 0; i < 2; i++) {
		AVPlayerItem *outgoing = candidates[i];
		if (!outgoing) continue;
		bfl_plan plan;
		if (![self planForOutgoing:outgoing plan:&plan]) continue;
		AVPlayerItem *incoming = [self successorOf:outgoing];
		BFLog(@"engine: plan %@ -> %@: rung %d, advance %.0f ms, fade %.0f ms, on downbeat %d, tempo ratio %.3f (stretch %d), swap at %.0f ms, score %.2f",
			BFLKey(outgoing), BFLKey(incoming), plan.rung, plan.advance_ms, plan.fade_ms, plan.on_downbeat, plan.tempo_ratio, plan.needs_stretch, plan.swap_ms, plan.score);
		if (self.onPairReady) self.onPairReady(outgoing, incoming, plan);
	}
}

@end
