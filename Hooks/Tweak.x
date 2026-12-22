// SPDX-License-Identifier: GPL-3.0-only
// BeatFade: Beat-aligned crossfades in Music on iOS 16 and 17. Layout:
//   Hooks/        Logos hooks, one %group per file, all started from the %ctor below (BFHooks.h is what they share)
//   Engine/       local files: BFEngine analyses their beats (the Local -> Local seams, BFSeam and BFTransition, are switched off)
//   Live/         Apple Music (FairPlay) songs: Apple's analysis (BFCatalog) and transitions through Music's own crossfade (BFLive)
//   core/         the C analysis and planning code, shared with the Mac tests
//   Experiments/  research switches (E1, X1-X3, taps), off unless set in the config
//   Common/       the settings (BFPrefs.h, shared with BeatFadePrefs/) and the log (BFLog.h, only while Debug is on)
#include <unistd.h>
#include <notify.h>
#import <UIKit/UIKit.h>
#import "BFHooks.h"
#import "BFPrefs.h"
#import "BFCatalog.h"
#import "BFLog.h"
#import "BFExperiments.h"
#import "BFEngine.h"
#import "BFTransition.h"
#import "BFLive.h"

static dispatch_source_t gTimer;   // kept alive: a source nobody references is cancelled

// Settings → Rescan / Update write when they were asked for; the last one done is kept in Music's container, so one asked
// for while Music was closed happens at its next launch. Main thread.
static BOOL BFAskedSinceDone(NSString *key, NSString *markerName) {
	double asked = [BFPrefsLoad()[key] doubleValue];
	if (asked <= 0) return NO;
	NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
	NSString *marker = [base stringByAppendingPathComponent:[@"BeatFade" stringByAppendingPathComponent:markerName]];
	double done = [[NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:NULL] doubleValue];
	if (asked <= done + 0.01) return NO;   // the marker keeps 3 decimals, so it can sit just below what was asked
	[[NSFileManager defaultManager] createDirectoryAtPath:[marker stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:NULL];
	[[NSString stringWithFormat:@"%.3f", asked] writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:NULL];
	return YES;
}

static void BFRescanIfAsked(void) {
	BOOL update = BFAskedSinceDone(BF_KEY_UPDATE_AT, @"update-done");
	if (BFAskedSinceDone(BF_KEY_RESCAN_AT, @"rescan-done")) {   // a rescan covers an update too
		BFLog(@"rescan asked for in Settings");
		[[BFEngine shared] forgetAnalyses];
		[[BFEngine shared] scanLibraryAgain];
		[[BFCatalog shared] rescan];
	} else if (update) {
		BFLog(@"update asked for in Settings");
		[[BFEngine shared] scanLibraryAgain];
		[[BFCatalog shared] update];
	}
}

%ctor {
	BFInitPlayerHooks();
	BFInitCrossfadeHooks();
	BFInitCatalogHooks();
	BFInitProbeHooks();
	BFPrefsReload();
	BFLog(@"loaded in %@ (pid %d), bundle %@, iOS %@", NSProcessInfo.processInfo.processName, getpid(),
		NSBundle.mainBundle.bundleIdentifier, NSProcessInfo.processInfo.operatingSystemVersionString);
	for (NSString *name in @[@"MPCCrossFadeParameters", @"MPAVItem", @"AVQueuePlayer", @"MPCPlaybackEngine",
		@"MPCAudioAssetTypeSelector", @"MPCSingleTrackAudioProcessor", @"MPCProcessAudioTap",
		@"AVAudioMixSweepFilterEffectParameters", @"_TtC17MediaPlaybackCore29CrossFadePlayerItemTransition"]) {
		BFLog(@"class %@: %@", name, NSClassFromString(name) ? @"present" : @"missing");
	}

	// Local -> Local is not supported (see considerCurrent in Engine/BFEngine.m)
//	[BFEngine shared].onSeamReady = ^(AVPlayerItem *outgoing, AVPlayerItem *incoming, BFSeamFile *seam) {
//		if (BFEnabled() && BFFlag(@"localMix", YES)) [BFTransition armWithSeam:seam outgoing:outgoing incoming:incoming];
//		else [[BFEngine shared] finishedWithSeam:seam];
//	};

	// Settings: a rescan now, or one asked for while Music was closed; prefs again whenever Music comes back (in case a
	// notification was missed)
	int token;
	notify_register_dispatch(BF_NOTIFY_RESCAN, &token, dispatch_get_main_queue(), ^(int t) { BFRescanIfAsked(); });
	notify_register_dispatch(BF_NOTIFY_UPDATE, &token, dispatch_get_main_queue(), ^(int t) { BFRescanIfAsked(); });
	dispatch_async(dispatch_get_main_queue(), ^{ BFRescanIfAsked(); });
	[[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue]
		usingBlock:^(NSNotification *notification) { BFPrefsReload(); BFRescanIfAsked(); }];

	[BFEngine shared].onLibraryProgress = ^(NSUInteger total, NSUInteger analysed, NSUInteger failed, NSUInteger pending) {
		[[BFCatalog shared] setLocalTotal:total analysed:analysed failed:failed pending:pending];
	};

	// 10 Hz on the main queue: everything that follows Music's clock
	gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
	dispatch_source_set_event_handler(gTimer, ^{
		BFRampTick();
		AVPlayer *music = BFMusicPlayer();
		BFX2Tick(music, BFConfig());
		if (music.currentItem) [[BFEngine shared] musicCurrentItem:music.currentItem];
		[BFTransition tick];
		[BFLive tick];
	});
	dispatch_resume(gTimer);

	NSArray<NSString *> *names = @[
		AVPlayerItemDidPlayToEndTimeNotification,
		AVPlayerItemFailedToPlayToEndTimeNotification,
		AVPlayerItemPlaybackStalledNotification,
		AVPlayerItemTimeJumpedNotification,
		AVPlayerItemNewErrorLogEntryNotification,
		AVPlayerItemMediaSelectionDidChangeNotification,
	];
	for (NSString *name in names) {
		[[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *notification) {
			// Music posts time jumps in bursts of five or more: log only the first of a burst
			static CFAbsoluteTime lastJump;
			if ([notification.name isEqualToString:AVPlayerItemTimeJumpedNotification]) {
				CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
				if (now - lastJump < 0.5) return;
				lastJump = now;
			}
			BFLog(@"notification %@ object {%@}", notification.name, BFItemDescription(notification.object));
		}];
	}
}
