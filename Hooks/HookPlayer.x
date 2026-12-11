// SPDX-License-Identifier: GPL-3.0-only
// Music's player: what plays and what is queued (for Engine/), the advance time and mixes of each item (for the
// transitions in Engine/ and Live/), seeks, and the E4 tap test. Everything is logged.
#import "BFHooks.h"
#import "BFLog.h"
#import "BFTap.h"
#import "BFExperiments.h"
#import "BFEngine.h"
#import "BFTransition.h"
#import "BFLive.h"

@interface AVPlayer (BFState)
@property (nonatomic, strong) id bf_timeObserver;
@end

// Once a second while a player is running: where it is, what is queued behind it, and how long until the current item ends.
// This is the clock the transition has to be placed on.
static void BFStartObserving(AVPlayer *player) {
	BFSetMusicPlayer(player);
	if (player.bf_timeObserver) return;
	__weak AVPlayer *weakPlayer = player;
	player.bf_timeObserver = [player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(1, 600) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
		AVPlayer *strongPlayer = weakPlayer;
		if (!strongPlayer || strongPlayer.rate == 0) return;
		AVPlayerItem *item = strongPlayer.currentItem;
		double remaining = CMTimeGetSeconds(item.duration) - CMTimeGetSeconds(item.currentTime);
		NSString *queue = @"";
		if ([strongPlayer isKindOfClass:[AVQueuePlayer class]]) {
			NSArray<AVPlayerItem *> *items = [(AVQueuePlayer *)strongPlayer items];
			queue = [NSString stringWithFormat:@" queue=%lu next={%@}", (unsigned long)items.count, items.count > 1 ? BFItemDescription(items[1]) : @"(none)"];
		}
		BFLog(@"tick %@ %p rate=%.2f vol=%.2f remaining=%.2fs item={%@}%@", NSStringFromClass([strongPlayer class]), strongPlayer,
			strongPlayer.rate, strongPlayer.volume, remaining, BFItemDescription(item), queue);
	}];
}

// E4 test (config tapTest = YES): attaches a bass-cutting tap to whatever Music is playing a moment after play(), to see
// whether audio taps run on protected (FairPlay) items. The tap high-passes at 200 Hz from the start, so it is audible too.
static void BFTapTest(AVPlayerItem *item) {
	if (!item) return;
	int track = BFRealTrackID(item);
	BFLog(@"E4 tapTest: attaching a tap to {%@}, real track id %d, protected %d, asset %@", BFItemDescription(item), track, item.asset.hasProtectedContent, NSStringFromClass([item.asset class]));
	AVMutableAudioMixInputParameters *parameters = [AVMutableAudioMixInputParameters audioMixInputParameters];
	if (track) parameters.trackID = track;
	MTAudioProcessingTapRef tap = BFCreateBassSwapTap(0.0, YES, 200.0);
	if (!tap) { BFLog(@"E4 tapTest: tap creation failed"); return; }
	parameters.audioTapProcessor = tap;
	CFRelease(tap);
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[parameters];
	BFSetMix(item, mix);
	BFLog(@"E4 tapTest: mix installed: %@", BFMixDescription(item.audioMix));
}

// E4 (tapTest) or X3 (x3Tap) a moment after a new item starts
static void BFTapTestSoon(AVPlayer *player) {
	static __weak AVPlayerItem *last;
	AVPlayerItem *item = player.currentItem;
	BOOL probe = BFFlag(@"x3Tap", NO);
	if (!item || item == last || !(probe || BFFlag(@"tapTest", NO))) return;
	last = item;
	__weak AVPlayer *weakPlayer = player;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
		AVPlayerItem *current = weakPlayer.currentItem;
		if (probe) BFX3AttachProbe(current);
		else BFTapTest(current);
	});
}

%group BFPlayer

%hook AVPlayer

%property (nonatomic, strong) id bf_timeObserver;

- (void)play {
	if ([BFTransition isOwnPlayer:self] || BFX2IsOwnPlayer(self)) { %orig; return; }
	BFLog(@"%@ %p play, item {%@}", NSStringFromClass([self class]), self, BFItemDescription(self.currentItem));
	BFStartObserving(self);
	[[BFEngine shared] noteItem:self.currentItem];
	%orig;
	BFTapTestSoon(self);
}

- (void)pause {
	if ([BFTransition isOwnPlayer:self] || BFX2IsOwnPlayer(self)) { %orig; return; }
	BFLog(@"%@ %p pause, item {%@}", NSStringFromClass([self class]), self, BFItemDescription(self.currentItem));
	%orig;
}

- (void)setRate:(float)rate {
	if ([BFTransition isOwnPlayer:self] || BFX2IsOwnPlayer(self)) { %orig; return; }
	BFLog(@"%@ %p setRate:%.3f, item {%@}", NSStringFromClass([self class]), self, rate, BFItemDescription(self.currentItem));
	if (rate != 0) BFStartObserving(self);
	%orig;
	if (rate != 0) BFTapTestSoon(self);
}

- (void)setVolume:(float)volume {
	if ([BFTransition isOwnPlayer:self] || BFX2IsOwnPlayer(self)) { %orig; return; }
	BFLog(@"%@ %p setVolume:%.3f", NSStringFromClass([self class]), self, volume);
	%orig;
}

- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
	if ([BFTransition isOwnPlayer:self] || BFX2IsOwnPlayer(self)) { %orig; return; }
	BFLog(@"%@ %p replaceCurrentItem {%@} -> {%@}", NSStringFromClass([self class]), self, BFItemDescription(self.currentItem), BFItemDescription(item));
	%orig;
}

%end

%hook AVQueuePlayer

- (void)insertItem:(AVPlayerItem *)item afterItem:(AVPlayerItem *)afterItem {
	BFLog(@"AVQueuePlayer %p insertItem {%@} afterItem {%@}", self, BFItemDescription(item), BFItemDescription(afterItem));
	%orig;
	// afterItem is nil for "at the end of the queue": the item before it is the last one that was there, i.e. the one before `item` in `items`
	NSArray<AVPlayerItem *> *queue = [self items];
	NSUInteger index = [queue indexOfObjectIdenticalTo:item];
	AVPlayerItem *before = afterItem ?: (index != NSNotFound && index > 0 ? queue[index - 1] : nil);
	[[BFEngine shared] linkItem:item after:before];
}

- (void)removeItem:(AVPlayerItem *)item {
	BFLog(@"AVQueuePlayer %p removeItem {%@}", self, BFItemDescription(item));
	if (item) [BFLive musicRemovedItems:@[item]];
	%orig;
}

- (void)removeAllItems {
	BFLog(@"AVQueuePlayer %p removeAllItems (%lu items)", self, (unsigned long)[self items].count);
	[BFLive musicRemovedItems:[self items]];
	%orig;
}

- (void)advanceToNextItem {
	BFLog(@"AVQueuePlayer %p advanceToNextItem, current {%@}", self, BFItemDescription(self.currentItem));
	%orig;
}

- (BOOL)canOverlapPlaybackFromPlayerItem:(AVPlayerItem *)fromItem toPlayerItem:(AVPlayerItem *)toItem {
	BOOL result = %orig;
	BFLog(@"AVQueuePlayer %p canOverlapPlayback -> %d from {%@} to {%@}", self, result, BFItemDescription(fromItem), BFItemDescription(toItem));
	return result;
}

- (void)mpc_setSupportsAdvanceTimeForOverlappedPlayback:(BOOL)supports {
	BFLog(@"AVQueuePlayer %p mpc_setSupportsAdvanceTimeForOverlappedPlayback:%d", self, supports);
	%orig;
}

%end

%hook AVPlayerItem

- (void)setAdvanceTimeForOverlappedPlayback:(CMTime)time {
	CMTime ours = [BFLive advanceTimeFor:self proposed:time];
	BOOL replaced = CMTIME_IS_VALID(ours) && CMTimeCompare(ours, time) != 0;
	BFLog(@"AVPlayerItem {%@} setAdvanceTimeForOverlappedPlayback:%@%@", BFItemDescription(self), BFTimeDescription(time),
		replaced ? [NSString stringWithFormat:@" -> live %@", BFTimeDescription(ours)] : @"");
	%orig(replaced ? ours : time);
}

- (void)setAudioMix:(AVAudioMix *)mix {
	if (BFApplyingMix()) {
		%orig;
		return;
	}
	// a transition is using this item: Music's own mix (its crossfade ramps, or nil to clear them) waits
	if ([BFTransition holdsItem:self]) {
		BFLog(@"AVPlayerItem {%@} setAudioMix IGNORED during a transition: %@", BFItemDescription(self), BFMixDescription(mix));
		return;
	}
	if ([BFLive holdsItem:self]) {
		BFLog(@"AVPlayerItem {%@} setAudioMix IGNORED during a live transition: %@", BFItemDescription(self), BFMixDescription(mix));
		return;
	}
	if (BFX3HoldsItem(self)) {
		BFLog(@"AVPlayerItem {%@} setAudioMix IGNORED (X3 probe on it): %@", BFItemDescription(self), BFMixDescription(mix));
		return;
	}
	AVAudioMix *used = BFMixWithSweepTest(mix, self);
	BFLog(@"AVPlayerItem {%@} setAudioMix: %@", BFItemDescription(self), BFMixDescription(used));
	%orig(used);
}

- (void)setAudioTimePitchAlgorithm:(AVAudioTimePitchAlgorithm)algorithm {
	BFLog(@"AVPlayerItem {%@} setAudioTimePitchAlgorithm:%@", BFItemDescription(self), algorithm);
	%orig;
}

- (void)_setAudioEffectParameters:(id)parameters forTrackID:(int)trackID {
	BFLog(@"AVPlayerItem {%@} _setAudioEffectParameters:%@ forTrackID:%d", BFItemDescription(self), BFEffectDescription(parameters), trackID);
	%orig;
}

- (void)seekToTime:(CMTime)time completionHandler:(void (^)(BOOL))completionHandler {
	BFLog(@"AVPlayerItem {%@} seekToTime:%@%@", BFItemDescription(self), BFTimeDescription(time), BFInternalSeek ? @" (BeatFade)" : @"");
	[BFTransition musicSeekedItem:self to:time];
	[BFLive musicSeekedItem:self to:time];
	%orig;
}

- (void)seekToTime:(CMTime)time toleranceBefore:(CMTime)before toleranceAfter:(CMTime)after completionHandler:(void (^)(BOOL))completionHandler {
	BFLog(@"AVPlayerItem {%@} seekToTime:%@ (exact)%@", BFItemDescription(self), BFTimeDescription(time), BFInternalSeek ? @" (BeatFade)" : @"");
	[BFTransition musicSeekedItem:self to:time];
	[BFLive musicSeekedItem:self to:time];
	%orig;
}

%end

%end

void BFInitPlayerHooks(void) {
	%init(BFPlayer);
}
