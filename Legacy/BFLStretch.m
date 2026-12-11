// SPDX-License-Identifier: GPL-3.0-only
#import "BFLStretch.h"
#import "BFLog.h"
#import "BFTap.h"
#include <math.h>

typedef NS_ENUM(int, Phase) { Prepared, Overlap, Easing, Handoff, Finished };

#define LEAD_S 0.18        // how far into its entry the second player is parked before it starts
#define EASE_S 8.0         // seconds taken to bring the tempo back to normal after the overlap
#define XFADE_S 0.15       // second player -> Music's item
#define TICK_S 0.05

@interface BFLSession : NSObject
@property AVPlayerItem *outgoing, *incoming;
@property bfl_plan plan;
@property AVPlayer *player;
@property Phase phase;
@property BOOL ready, paused;
@property double rate;             // current playback rate of the second player
@property CFAbsoluteTime overlapStart, easeStart;
@property AVAudioMix *pending;     // the mix Music wanted for the incoming item meanwhile
@property dispatch_source_t timer;
@property int handoffTries;
@property double lead;            // how far ahead Music's item is sought: what a seek takes
@end
@implementation BFLSession @end

static BFLSession *gSession;
BOOL BFLStretchInternalSeek;

static double Seconds(CMTime t) { return CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : NAN; }

static int FirstAudioTrackID(AVAsset *asset) { return [asset tracksWithMediaType:AVMediaTypeAudio].firstObject.trackID; }

// Equal-power ramp for the second player's item, in content time: the overlap lasts fade * rate seconds of the song.
static AVAudioMix *SecondPlayerMix(AVAsset *asset, const bfl_plan *plan, double rate) {
	AVMutableAudioMixInputParameters *parameters = [AVMutableAudioMixInputParameters audioMixInputParameters];
	int track = FirstAudioTrackID(asset);
	if (track) parameters.trackID = track;
	double entry = plan->incoming_start_ms / 1000.0, fade = plan->fade_ms / 1000.0 * rate;
	[parameters setVolume:0.0f atTime:kCMTimeZero];
	const int segments = 8;
	for (int i = 0; i < segments; i++) {
		double a0 = (double)i / segments * M_PI_2, a1 = (double)(i + 1) / segments * M_PI_2;
		[parameters setVolumeRampFromStartVolume:sin(a0) toEndVolume:sin(a1)
			timeRange:CMTimeRangeMake(CMTimeMakeWithSeconds(entry + fade * i / segments, 600), CMTimeMakeWithSeconds(fade / segments, 600))];
	}
	double swap = entry + (plan->swap_ms - plan->advance_ms) / 1000.0 * rate;
	MTAudioProcessingTapRef tap = BFCreateBassSwapTap(swap, NO, 200.0);
	if (tap) { parameters.audioTapProcessor = tap; CFRelease(tap); }
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[parameters];
	return mix;
}

@implementation BFLStretch

+ (AVAudioMix *)mutedMix {
	AVMutableAudioMixInputParameters *parameters = [AVMutableAudioMixInputParameters audioMixInputParameters];
	[parameters setVolume:0.0f atTime:kCMTimeZero];
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[parameters];
	return mix;
}

+ (BOOL)holdsIncoming:(AVPlayerItem *)item { return gSession && gSession.incoming == item && gSession.phase != Finished; }
+ (BOOL)isOwnPlayer:(AVPlayer *)player { return gSession && gSession.player == player; }

+ (void)prepareOutgoing:(AVPlayerItem *)outgoing incoming:(AVPlayerItem *)incoming plan:(const bfl_plan *)plan {
	if (gSession && gSession.phase != Prepared && gSession.phase != Finished) return;   // one transition at a time
	if (gSession && gSession.incoming == incoming && gSession.outgoing == outgoing && gSession.phase == Prepared) return;
	AVAsset *asset = incoming.asset;
	if (![asset isKindOfClass:[AVURLAsset class]] || ![[(AVURLAsset *)asset URL] isFileURL] || asset.hasProtectedContent) {
		BFLog(@"stretch: not for this pair (not an unprotected local file)");
		return;
	}
	[self endSession:gSession];
	BFLSession *session = [BFLSession new];
	session.outgoing = outgoing; session.incoming = incoming; session.plan = *plan; session.phase = Prepared;
	session.rate = plan->tempo_ratio;
	AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
	item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
	AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
	player.automaticallyWaitsToMinimizeStalling = NO;
	player.volume = 1.0f;
	session.player = player;
	gSession = session;
	BFLSetMixBypassingHook(item, SecondPlayerMix(asset, plan, session.rate));
	double park = plan->incoming_start_ms / 1000.0 + LEAD_S * session.rate;
	// seeking and prerolling before the item is ready to play makes AVPlayer throw, so wait for it first
	[self whenReady:session tries:0 then:^{
		@try {
			[item seekToTime:CMTimeMakeWithSeconds(park, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
				if (!finished || session.phase != Prepared) return;
				@try {
					[session.player prerollAtRate:(float)session.rate completionHandler:^(BOOL ok) {
						BFLog(@"stretch: second player prerolled (%d) at %.3fs for rate %.3f", ok, park, session.rate);
						session.ready = ok;
					}];
				} @catch (NSException *e) { BFLog(@"stretch: preroll threw %@ / %@", e.name, e.reason); }
			}];
		} @catch (NSException *e) { BFLog(@"stretch: seek threw %@ / %@", e.name, e.reason); }
	}];
	BFLog(@"stretch: prepared second player, rate %.3f, entry %.2fs, fade %.1fs", session.rate, plan->incoming_start_ms / 1000.0, plan->fade_ms / 1000.0);
}

+ (void)whenReady:(BFLSession *)session tries:(int)tries then:(void (^)(void))block {
	if (session.phase != Prepared) return;
	AVPlayerItem *item = session.player.currentItem;
	if (item.status == AVPlayerItemStatusReadyToPlay) { block(); return; }
	if (item.status == AVPlayerItemStatusFailed || tries > 50) { BFLog(@"stretch: second player item not ready (%ld, %@)", (long)item.status, item.error); return; }
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self whenReady:session tries:tries + 1 then:block]; });
}

+ (void)incomingBecameCurrent:(AVPlayerItem *)incoming {
	BFLSession *s = gSession;
	if (!s || s.incoming != incoming || s.phase != Prepared) return;
	if (!s.ready) { BFLog(@"stretch: second player not ready at the flip, giving up on this transition"); [self endSession:s unmute:YES]; return; }
	double delta = Seconds(s.outgoing.currentTime) - s.plan.advance_ms / 1000.0;
	if (!isfinite(delta) || delta < 0) delta = 0;
	// the second player is parked LEAD_S into its entry; it must start when the outgoing song is that far into the overlap
	double wait = LEAD_S - delta;
	if (wait < 0.03) wait = 0.03;
	CMTime host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTimeMakeWithSeconds(wait, 1000000000));
	s.phase = Overlap;
	s.overlapStart = CFAbsoluteTimeGetCurrent() + wait - LEAD_S;   // when the outgoing song's overlap time was 0 (about)
	[s.player setRate:(float)s.rate time:kCMTimeInvalid atHostTime:host];
	BFLog(@"stretch: second player started (outgoing %.3fs into the overlap, waits %.3fs), rate %.3f", delta, wait, s.rate);
	[self startTimer:s];
}

+ (void)startTimer:(BFLSession *)s {
	dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(TICK_S * NSEC_PER_SEC)), (uint64_t)(TICK_S * NSEC_PER_SEC), NSEC_PER_SEC / 100);
	__weak BFLSession *weak = s;
	dispatch_source_set_event_handler(timer, ^{ BFLSession *session = weak; if (session) [BFLStretch tick:session]; });
	s.timer = timer;
	dispatch_resume(timer);
}

+ (void)tick:(BFLSession *)s {
	if (s.phase == Finished) return;
	AVPlayer *music = BFLCurrentMusicPlayer();
	// Music's side: the incoming song must still be what plays (a skip ends the transition), and pausing pauses both
	if (music && music.currentItem != s.incoming && s.phase != Handoff) {
		BFLog(@"stretch: Music moved on from the incoming song, ending the transition");
		[self endSession:s unmute:YES];
		return;
	}
	BOOL musicPlaying = music ? music.rate != 0 : YES;
	if (!musicPlaying && !s.paused) { s.paused = YES; s.player.rate = 0; BFLog(@"stretch: paused with Music"); return; }
	if (musicPlaying && s.paused) { s.paused = NO; s.player.rate = (float)s.rate; BFLog(@"stretch: resumed"); }
	if (s.paused) return;

	double sincePlan = (CFAbsoluteTimeGetCurrent() - s.overlapStart);   // seconds of outgoing-song time since the overlap began
	double fade = s.plan.fade_ms / 1000.0;
	if (s.phase == Overlap && sincePlan >= fade) {
		s.phase = Easing; s.easeStart = CFAbsoluteTimeGetCurrent();
		BFLog(@"stretch: overlap over, easing the tempo back from %.3f", s.rate);
	}
	if (s.phase == Easing) {
		double u = fmin(1.0, (CFAbsoluteTimeGetCurrent() - s.easeStart) / EASE_S);
		double eased = u * u * (3.0 - 2.0 * u);
		double target = s.plan.tempo_ratio + (1.0 - s.plan.tempo_ratio) * eased;
		// every rate change makes the time-pitch unit work again, so move in a few steps rather than continuously
		double step = 0.03;
		double stepped = s.plan.tempo_ratio + round((target - s.plan.tempo_ratio) / step) * step * (target >= s.plan.tempo_ratio ? 1 : 1);
		if (u >= 1.0) stepped = 1.0;
		if ((s.plan.tempo_ratio < 1.0 && stepped > 1.0) || (s.plan.tempo_ratio > 1.0 && stepped < 1.0)) stepped = 1.0;
		if (fabs(stepped - s.rate) > 1e-6) {
			s.rate = stepped; s.player.rate = (float)stepped;
			BFLog(@"stretch: rate -> %.3f (%.1fs into the easing, second player at %.3fs)", stepped, CFAbsoluteTimeGetCurrent() - s.easeStart, Seconds(s.player.currentItem.currentTime));
		}
		if (u >= 1.0) { s.phase = Handoff; [self handoff:s]; }
	}
}

+ (void)handoff:(BFLSession *)s {
	AVPlayerItem *music = s.incoming;
	double content = Seconds(s.player.currentItem.currentTime);
	if (!isfinite(content)) { [self endSession:s unmute:YES]; return; }
	double lead = s.lead > 0 ? s.lead : 0.12;
	CFAbsoluteTime asked = CFAbsoluteTimeGetCurrent();
	BFLStretchInternalSeek = YES;
	[music seekToTime:CMTimeMakeWithSeconds(content + lead, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
		double took = CFAbsoluteTimeGetCurrent() - asked;
		double second = Seconds(s.player.currentItem.currentTime), mine = Seconds(music.currentTime);
		double off = second - mine;
		BFLog(@"stretch: handoff seek finished %d in %.3fs, second player at %.3fs, Music at %.3fs (off %.0f ms)", finished, took, second, mine, off * 1000);
		s.lead = took;
		if (s.handoffTries++ == 0 && fabs(off) > 0.08) {
			[self handoff:s];   // one correction, with the delay now known
			return;
		}
		[self crossToMusic:s];
	}];
	BFLStretchInternalSeek = NO;
}

+ (void)crossToMusic:(BFLSession *)s {
	AVPlayerItem *music = s.incoming;
	// Music's item fades up over XFADE_S of its own time while the second player goes down
	double now = Seconds(music.currentTime);
	AVMutableAudioMixInputParameters *parameters = [AVMutableAudioMixInputParameters audioMixInputParameters];
	[parameters setVolume:0.0f atTime:kCMTimeZero];
	[parameters setVolumeRampFromStartVolume:0.0f toEndVolume:1.0f timeRange:CMTimeRangeMake(CMTimeMakeWithSeconds(now, 600), CMTimeMakeWithSeconds(XFADE_S, 600))];
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[parameters];
	BFLSetMixBypassingHook(music, mix);
	AVPlayer *second = s.player;
	CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
	dispatch_source_t fadeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(fadeTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 100, NSEC_PER_SEC / 200);
	dispatch_source_set_event_handler(fadeTimer, ^{
		double u = (CFAbsoluteTimeGetCurrent() - start) / XFADE_S;
		if (u < 1.0) { second.volume = (float)(1.0 - u); return; }
		dispatch_source_cancel(fadeTimer);
		[self endSession:s unmute:NO];
		BFLog(@"stretch: handed over to Music at %.3fs", Seconds(music.currentTime));
		// the mix Music wanted for the rest of this song (the next transition's fade) goes in now, through the normal hook
		if (s.pending) [music setAudioMix:s.pending];
		else BFLSetMixBypassingHook(music, nil);
	});
	dispatch_resume(fadeTimer);
}

+ (void)endSession:(BFLSession *)s { [self endSession:s unmute:NO]; }

+ (void)endSession:(BFLSession *)s unmute:(BOOL)unmute {
	if (!s) return;
	if (s.timer) { dispatch_source_cancel(s.timer); s.timer = nil; }
	s.phase = Finished;
	[s.player pause];
	if (unmute) BFLSetMixBypassingHook(s.incoming, nil);
	if (gSession == s) gSession = nil;
}

+ (BOOL)deferMix:(AVAudioMix *)mix forItem:(AVPlayerItem *)item {
	BFLSession *s = gSession;
	if (!s || s.incoming != item || (s.phase != Overlap && s.phase != Easing && s.phase != Handoff)) return NO;
	if (mix) s.pending = mix;
	BFLog(@"stretch: keeping Music's mix for the incoming song until the handoff");
	return YES;
}

+ (void)abortIfSeeked:(AVPlayerItem *)item {
	if (BFLStretchInternalSeek) return;
	BFLSession *s = gSession;
	if (!s || s.incoming != item || s.phase == Prepared || s.phase == Finished) return;
	BFLog(@"stretch: the song was moved during the transition, ending it");
	[self endSession:s unmute:YES];
}

@end
