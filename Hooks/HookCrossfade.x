// SPDX-License-Identifier: GPL-3.0-only
// Music's own crossfade (MediaPlaybackCore): when it decides to cross-fade two songs and for how long. Live/BFLive
// takes the pair from here and may replace the duration.
#import "BFHooks.h"
#import "BFLog.h"
#import "BFLive.h"

%group BFCrossfade

%hook MPCCrossFadeParameters

- (id)initWithDuration:(double)duration {
	NSNumber *override = BFConfig()[@"crossfadeSeconds"];
	double used = override ? override.doubleValue : duration;
	BFLog(@"MPCCrossFadeParameters initWithDuration:%.2f%@", duration, override ? [NSString stringWithFormat:@" -> E3 override %.2f", used] : @"");
	return %orig(used);
}

%end

%hook MPAVItem

- (id)crossFadeParameters {
	id result = %orig;
	NSNumber *live = [BFLive crossfadeSecondsFor:self];
	if (live) result = [[%c(MPCCrossFadeParameters) alloc] initWithDuration:live.doubleValue];
	BFLog(@"MPAVItem %p crossFadeParameters -> %@", self, result);
	return result;
}

- (BOOL)shouldPerformCrossFadeTransitionWith:(id)other {
	BOOL result = %orig;
	BFLog(@"MPAVItem %p shouldPerformCrossFadeTransitionWith:%p -> %d", self, other, result);
	if (result && other) [BFLive noteOutgoing:self incoming:other];
	return result;
}

- (BOOL)shouldPerformGaplessTransitionWith:(id)other {
	BOOL result = %orig;
	BFLog(@"MPAVItem %p shouldPerformGaplessTransitionWith:%p -> %d", self, other, result);
	return result;
}

%end

%end

void BFInitCrossfadeHooks(void) {
	%init(BFCrossfade);
}
