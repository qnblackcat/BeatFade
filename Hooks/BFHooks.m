// SPDX-License-Identifier: GPL-3.0-only
#import "BFHooks.h"
#import "BFLog.h"
#import "BFTransition.h"
#include <roothide.h>

static BOOL gRamping, gApplying;   // our own mix changes bypass the setAudioMix hook
static __weak AVPlayer *gPlayer;

NSDictionary *BFConfig(void) {
	NSDictionary *config = [NSDictionary dictionaryWithContentsOfFile:jbroot(@"/var/mobile/Library/Caches/BeatFade/config.plist")];
	return config ?: @{};
}

BOOL BFFlag(NSString *key, BOOL fallback) {
	NSNumber *value = BFConfig()[key];
	return value ? value.boolValue : fallback;
}

#pragma mark Descriptions

NSString *BFTimeDescription(CMTime time) {
	return CMTIME_IS_NUMERIC(time) ? [NSString stringWithFormat:@"%.3fs", CMTimeGetSeconds(time)] : @"(not numeric)";
}

NSString *BFItemDescription(AVPlayerItem *item) {
	if (![item isKindOfClass:[AVPlayerItem class]]) return item ? [item description] : @"(nil)";
	return [NSString stringWithFormat:@"%p id=%@ dur=%@ pos=%@ pitch=%@ overlapAdvance=%@", item, [item contentItemID],
		BFTimeDescription(item.duration), BFTimeDescription(item.currentTime), item.audioTimePitchAlgorithm,
		BFTimeDescription(item.advanceTimeForOverlappedPlayback)];
}

NSString *BFEffectDescription(id effect) {
	if (!effect) return @"none";
	NSString *name = NSStringFromClass([effect class]);
	if ([name isEqualToString:@"AVAudioMixSweepFilterEffectParameters"]) {
		return [NSString stringWithFormat:@"%@(min=%@ max=%@ bypass=%@ sweep=%@)", name,
			[effect valueForKey:@"minimumCutOffFrequency"], [effect valueForKey:@"maximumCutOffFrequency"],
			[effect valueForKey:@"bypassThreshold"], [effect valueForKey:@"sweepValue"]];
	}
	return [NSString stringWithFormat:@"%@ %@", name, effect];
}

NSString *BFMixDescription(AVAudioMix *mix) {
	if (!mix) return @"(nil)";
	NSMutableArray<NSString *> *parts = [NSMutableArray array];
	for (AVAudioMixInputParameters *parameters in mix.inputParameters) {
		float startVolume = -1, endVolume = -1;
		CMTimeRange range = kCMTimeRangeInvalid;
		BOOL hasRamp = [parameters getVolumeRampForTime:kCMTimeZero startVolume:&startVolume endVolume:&endVolume timeRange:&range];
		[parts addObject:[NSString stringWithFormat:@"track=%d pitch=%@ tap=%@ ramp@0=%@ %.2f->%.2f [%@ +%@] effect=%@",
			parameters.trackID, parameters.audioTimePitchAlgorithm, parameters.audioTapProcessor ? @"yes" : @"no",
			hasRamp ? @"yes" : @"no", startVolume, endVolume, BFTimeDescription(range.start), BFTimeDescription(range.duration),
			BFEffectDescription([parameters effectParameters])]];
	}
	return [NSString stringWithFormat:@"%lu input(s): %@", (unsigned long)parts.count, [parts componentsJoinedByString:@" | "]];
}

#pragma mark Sweep filter (E3)

int BFRealTrackID(AVPlayerItem *item) {
	for (AVPlayerItemTrack *track in item.tracks) {
		if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) return track.assetTrack.trackID;
	}
	return 0;
}

AVAudioMix *BFMixWithSweep(AVAudioMix *mix, float value, BOOL log, AVPlayerItem *item) {
	Class effectClass = NSClassFromString(@"AVAudioMixSweepFilterEffectParameters");
	if (!effectClass) return mix;
	AVMutableAudioMix *copy = mix ? [mix mutableCopy] : [AVMutableAudioMix audioMix];
	NSArray<AVAudioMixInputParameters *> *source = mix.inputParameters.count ? mix.inputParameters : @[[AVMutableAudioMixInputParameters audioMixInputParameters]];
	NSMutableArray<AVAudioMixInputParameters *> *inputs = [NSMutableArray array];
	// The factory throws for out-of-range values (observed: sweepValue -1.0 aborted Music; valid range is 0...1), so guard it.
	for (AVAudioMixInputParameters *parameters in source) {
		@try {
			AVMutableAudioMixInputParameters *mutableParameters = [parameters mutableCopy];
			// Music's mixes use trackID 0 ("all tracks"), on which the sweep filter silently does nothing: bind to the real track
			int realTrack = BFRealTrackID(item);
			if (realTrack) mutableParameters.trackID = realTrack;
			[mutableParameters setEffectParameters:[effectClass sweepFilterEffectParametersWithMinimumCutOffFrequency:200 maximumCutOffFrequency:20000 bypassThreshold:0.05 sweepValue:value]];
			[inputs addObject:mutableParameters];
		} @catch (NSException *exception) {
			BFLog(@"E3 sweep: factory threw for sweepValue=%.2f: %@ / %@", value, exception.name, exception.reason);
			return mix;
		}
	}
	copy.inputParameters = inputs;
	if (log) BFLog(@"E3 sweep: attached sweep filter (sweepValue=%.2f) to %lu input(s)", value, (unsigned long)inputs.count);
	return copy;
}

AVAudioMix *BFMixWithSweepTest(AVAudioMix *mix, AVPlayerItem *item) {
	NSNumber *sweep = BFConfig()[@"sweepTest"];
	if (!sweep || !mix || mix.inputParameters.count == 0) return mix;
	return BFMixWithSweep(mix, sweep.floatValue, YES, item);
}

// E3 animation test: while config has sweepRampSeconds = P, every 100 ms the current item's mix is re-applied with a
// sweepValue that moves 0 -> 1 -> 0 (triangle, P seconds per leg). Keeps Music's own volume ramps in the copied mix.
void BFRampTick(void) {
	NSNumber *period = BFConfig()[@"sweepRampSeconds"];
	AVPlayer *player = gPlayer;
	AVPlayerItem *item = player.currentItem;
	if (!period || period.doubleValue <= 0 || !item || player.rate == 0) return;
	double phase = fmod(CFAbsoluteTimeGetCurrent(), period.doubleValue * 2) / period.doubleValue;
	float value = phase < 1 ? phase : 2 - phase;
	gRamping = YES;
	[item setAudioMix:BFMixWithSweep(item.audioMix, value, NO, item)];
	gRamping = NO;
	static int ticks;
	if (++ticks % 10 == 0) {
		id readBack = [item.audioMix.inputParameters.firstObject effectParameters];
		NSMutableArray<NSString *> *tracks = [NSMutableArray array];
		for (AVPlayerItemTrack *track in item.tracks) [tracks addObject:[NSString stringWithFormat:@"%@#%d%@", track.assetTrack.mediaType, track.assetTrack.trackID, track.enabled ? @"" : @"(off)"]];
		BFLog(@"E3 ramp tick: applied sweepValue=%.2f, read back %@, tracks [%@], mixTrackIDs [%@]", value, BFEffectDescription(readBack), [tracks componentsJoinedByString:@","],
			[[item.audioMix.inputParameters valueForKey:@"trackID"] componentsJoinedByString:@","]);
	}
}

#pragma mark Music's player, our mixes (BFTransition.h)

BOOL BFApplyingMix(void) { return gRamping || gApplying; }

void BFSetMusicPlayer(AVPlayer *player) { gPlayer = player; }

AVPlayer *BFMusicPlayer(void) { return gPlayer; }

void BFSetMix(AVPlayerItem *item, AVAudioMix *mix) {
	BOOL was = gApplying;
	gApplying = YES;
	[item setAudioMix:mix];
	gApplying = was;
}
