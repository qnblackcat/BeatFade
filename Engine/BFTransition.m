// SPDX-License-Identifier: GPL-3.0-only
#import "BFTransition.h"
#import "BFEngine.h"
#import "BFLive.h"
#import "BFLog.h"
#import "BFToast.h"

// AVFCore private API (iOS 17.1.1 headers): the gain Music gives its items (loudness info, Sound Check). A bare item has
// none and plays louder than Music's (RESEARCH.md 15.3), so the seam item copies the outgoing item's.
@interface AVPlayerItem (BFLoudness)
@property (nonatomic) float soundCheckVolumeNormalization;
@property (nonatomic) float volumeAdjustment;
@property (nonatomic, strong) id loudnessInfo;
@end
@interface AVPlayerItemTrack (BFLoudness)
@property (nonatomic, strong) id loudnessInfo;
@end

static NSString *OneLine(id object) {
	return object ? [[object description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] : @"none";
}

#define ARM_BEFORE_S 3.0      // a seam that arrives later than this before its start is not used
#define START_EARLY_S 1.5     // the start is scheduled when the outgoing item is this close to seam.start
#define START_FADE_S 0.010    // matches the seam's own fade-in (BFEngine)
#define XFADE_S 0.15          // seam -> Music's incoming item
#define SYNC_TOLERANCE_S 0.010
#define FIRST_LEAD_S 0.19     // first guess of how long a seek of a playing item takes (ip12: 0.30 left it ~110 ms late)
#define RESEEK_S 0.15         // only an offset this large is fixed by seeking Music's item again
#define NUDGE_MAX 0.03        // the rest is absorbed by playing the seam up to 3% faster or slower...
#define NUDGE_LIMIT 0.06      // ...or up to 6% when the seam has too little left for 3%
#define NUDGE_MIN_S 0.5       // ...for at least this long

typedef NS_ENUM(int, Phase) { Armed, Playing, Advancing, Seeking, Nudging, Crossing, Done };

BOOL BFInternalSeek;

@interface BFSession : NSObject
@property BFSeamFile *file;
@property AVPlayerItem *outgoing, *incoming;
@property AVPlayer *player;
@property Phase phase;
@property BOOL prerolled, forcedAdvance;
@property int seekTries, nudges;
@property double lead;
@property CFAbsoluteTime phaseSince;
@end
@implementation BFSession @end

static BFSession *gSession;
// A seam that arrived while another transition was playing (the next pair is rendered as soon as Music moves on to the
// incoming song, which happens mid-transition): armed once that transition is over.
static BFSeamFile *gWaiting;
static __weak AVPlayerItem *gWaitingOut, *gWaitingIn;

// How long Music's seeks take, learned from every handoff (Music's own latency, the same from one song to the next)
static double gSeekLead = FIRST_LEAD_S;

static double Sec(CMTime t) { return CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : NAN; }

// An item's own time at a host time, from its timebase (NAN when it has none yet)
static double ItemTimeAt(AVPlayerItem *item, CMTime host) {
	CMTimebaseRef tb = item.timebase;
	if (!tb) return NAN;
	return Sec(CMSyncConvertTime(host, CMClockGetHostTimeClock(), tb));
}

// Where Music will end an item: it sets forwardPlaybackEndTime (seconds before the file's end, past trailing silence)
static double ItemEnd(AVPlayerItem *item, double fallback) {
	double f = Sec(item.forwardPlaybackEndTime), d = Sec(item.duration);
	if (isfinite(f) && f > 0) return f;
	return isfinite(d) && d > 0 ? d : fallback;
}

static BOOL Running(AVPlayerItem *item) {
	CMTimebaseRef tb = item.timebase;
	return tb && CMTimebaseGetRate(tb) > 0;
}

static CMTime HostIn(double seconds) {
	return CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTimeMakeWithSeconds(seconds, 1000000000));
}

static int AudioTrackID(AVPlayerItem *item) {
	for (AVPlayerItemTrack *track in item.tracks)
		if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) return track.assetTrack.trackID;
	return kCMPersistentTrackID_Invalid;
}

// Volume v0 until t, a linear ramp to v1 over [t, t + length], v1 after (item time).
static AVAudioMix *StepMix(AVPlayerItem *item, float v0, float v1, double t, double length) {
	AVMutableAudioMixInputParameters *p = [AVMutableAudioMixInputParameters audioMixInputParameters];
	int track = AudioTrackID(item);
	if (track != kCMPersistentTrackID_Invalid) p.trackID = track;
	[p setVolume:v0 atTime:kCMTimeZero];
	if (t >= 0) [p setVolumeRampFromStartVolume:v0 toEndVolume:v1 timeRange:CMTimeRangeMake(CMTimeMakeWithSeconds(t, 1000000), CMTimeMakeWithSeconds(length, 1000000))];
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[p];
	return mix;
}

static AVAudioMix *Silent(AVPlayerItem *item) { return StepMix(item, 0, 0, -1, 0); }

@implementation BFTransition

+ (BOOL)isOwnPlayer:(AVPlayer *)player { return gSession && gSession.player == player; }

#pragma mark Audio output diagnostics

// The sample rate of an item's first audio track (its file's), 0 when unknown.
static double TrackRate(AVPlayerItem *item) {
	for (AVPlayerItemTrack *track in item.tracks) {
		AVAssetTrack *t = track.assetTrack;
		if (![t.mediaType isEqualToString:AVMediaTypeAudio]) continue;
		CMAudioFormatDescriptionRef f = (__bridge CMAudioFormatDescriptionRef)t.formatDescriptions.firstObject;
		const AudioStreamBasicDescription *d = f ? CMAudioFormatDescriptionGetStreamBasicDescription(f) : NULL;
		return d ? d->mSampleRate : 0;
	}
	return 0;
}

// The output's state (rate, I/O buffer, latency, route), logged when it changes while a seam plays or when `force`:
// to see whether Music moving to the next song reconfigures the output under the seam (a stutter was heard there).
static void AudioOutputCheck(NSString *when, BOOL force) {
	static NSString *last;
	AVAudioSession *a = [AVAudioSession sharedInstance];
	NSString *port = a.currentRoute.outputs.firstObject.portType ?: @"none";
	NSString *state = [NSString stringWithFormat:@"%.0f Hz, buffer %.1f ms, latency %.1f ms, %@", a.sampleRate, a.IOBufferDuration * 1000, a.outputLatency * 1000, port];
	if (!force && [state isEqualToString:last]) return;
	BFLog(@"audio: %@%@: %@", last && ![state isEqualToString:last] ? @"CHANGED " : @"", when, state);
	last = state;
}

static void WatchAudioSession(void) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSNotificationCenter *c = [NSNotificationCenter defaultCenter];
		void (^note)(NSNotification *) = ^(NSNotification *n) {
			BFLog(@"audio: %@ %@ (seam playing: %d)", n.name, n.userInfo ?: @"", [BFTransition isPlayingSeam]);
			AudioOutputCheck(@"after the notification", YES);
		};
		for (NSString *name in @[AVAudioSessionRouteChangeNotification, AVAudioSessionInterruptionNotification,
			AVAudioSessionMediaServicesWereLostNotification, AVAudioSessionMediaServicesWereResetNotification])
			[c addObserverForName:name object:nil queue:[NSOperationQueue mainQueue] usingBlock:note];
	});
}

+ (BOOL)isPlayingSeam { return gSession && gSession.phase != Armed && gSession.phase != Done; }

+ (BOOL)holdsItem:(AVPlayerItem *)item {
	return gSession && gSession.phase != Done && (gSession.outgoing == item || gSession.incoming == item);
}

+ (void)setPhase:(Phase)phase of:(BFSession *)s { s.phase = phase; s.phaseSince = CFAbsoluteTimeGetCurrent(); }

+ (void)armWithSeam:(BFSeamFile *)file outgoing:(AVPlayerItem *)outgoing incoming:(AVPlayerItem *)incoming {
	if (gSession && gSession.phase != Done && gSession.phase != Armed) {
		BFLog(@"transition: busy with another one, seam waits for it");
		if (gWaiting) [[BFEngine shared] finishedWithSeam:gWaiting];
		gWaiting = file; gWaitingOut = outgoing; gWaitingIn = incoming;
		return;
	}
	if (gSession) [self drop:gSession why:@"replaced by a newer seam"];
	AVPlayer *music = BFMusicPlayer();
	double now = Sec(outgoing.currentTime), start = file.seam.start;
	if (music.currentItem != outgoing || !isfinite(now) || now > start - ARM_BEFORE_S) {
		BFLog(@"transition: seam arrived too late (outgoing at %.2fs, seam starts %.2fs, outgoing current %d)", now, start, music.currentItem == outgoing);
		BFToastFallback([NSString stringWithFormat:@"%p -> %p", outgoing, incoming], YES, YES, @"Too late");
		[[BFEngine shared] finishedWithSeam:file];
		return;
	}
	BFSession *s = [BFSession new];
	s.file = file; s.outgoing = outgoing; s.incoming = incoming; s.lead = gSeekLead;
	AVPlayerItem *item = [AVPlayerItem playerItemWithURL:file.url];
	item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;   // the handoff may play it slightly off speed
	item.soundCheckVolumeNormalization = outgoing.soundCheckVolumeNormalization;
	item.volumeAdjustment = outgoing.volumeAdjustment;
	item.loudnessInfo = outgoing.loudnessInfo;
	BFLog(@"transition: gain copied from Music's item: soundCheck %.4f, volumeAdjustment %.4f, loudnessInfo %@",
		outgoing.soundCheckVolumeNormalization, outgoing.volumeAdjustment, OneLine(outgoing.loudnessInfo));
	s.player = [AVPlayer playerWithPlayerItem:item];
	s.player.automaticallyWaitsToMinimizeStalling = NO;
	[self setPhase:Armed of:s];
	gSession = s;
	BFSetMix(outgoing, StepMix(outgoing, 1, 0, start, START_FADE_S));
	BFSetMix(incoming, Silent(incoming));
	BFLog(@"transition: armed, seam %.2f..%.2f (outgoing now at %.2fs, Music ends it at %.2fs, file %.2fs)", start, file.seam.end, now,
		ItemEnd(outgoing, NAN), file.outgoingDuration);
	BFToastPair([NSString stringWithFormat:@"%p -> %p", outgoing, incoming], YES, YES, start);
}

+ (void)tick {
	BFSession *s = gSession;
	if (!s || s.phase == Done) return;
	AVPlayer *music = BFMusicPlayer();
	AVPlayerItem *current = music.currentItem;
	const bf_seam seam = s.file.seam;
	if (current != s.outgoing && current != s.incoming) { [self drop:s why:@"Music is playing another song"]; return; }

	if (s.phase == Armed) {
		AVPlayerItem *item = s.player.currentItem;
		if (item.status == AVPlayerItemStatusFailed) { [self drop:s why:[NSString stringWithFormat:@"seam file failed: %@", item.error]]; return; }
		if (current != s.outgoing) { [self drop:s why:@"Music moved on before the seam"]; return; }
		double t = Sec(s.outgoing.currentTime);
		if (!s.prerolled && item.status == AVPlayerItemStatusReadyToPlay && s.player.status == AVPlayerStatusReadyToPlay) {
			s.prerolled = YES;   // set before the call: one preroll only
			// per-track gain, now that the seam item has its tracks (the audio track of each)
			AVPlayerItemTrack *mine = nil, *theirs = nil;
			for (AVPlayerItemTrack *track in item.tracks) if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) { mine = track; break; }
			for (AVPlayerItemTrack *track in s.outgoing.tracks) if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) { theirs = track; break; }
			if (mine && theirs.loudnessInfo) mine.loudnessInfo = theirs.loudnessInfo;
			BFLog(@"transition: track loudnessInfo %@", OneLine(theirs.loudnessInfo));
			@try {
				[s.player prerollAtRate:1.0 completionHandler:^(BOOL finished) { BFLog(@"transition: seam prerolled (%d)", finished); }];
			} @catch (NSException *e) { BFLog(@"transition: preroll threw %@", e.reason); }
		}
		if (t > seam.start - 0.3) { [self drop:s why:@"seam not ready at its start"]; return; }
		if (!s.prerolled || music.rate == 0 || !Running(s.outgoing) || t < seam.start - START_EARLY_S) return;
		// the host time at which the outgoing item reaches seam.start, from its own timebase
		CMTime host = CMSyncConvertTime(CMTimeMakeWithSeconds(seam.start, 1000000000), s.outgoing.timebase, CMClockGetHostTimeClock());
		[s.player setRate:1.0 time:kCMTimeInvalid atHostTime:host];
		[self setPhase:Playing of:s];
		WatchAudioSession();
		AudioOutputCheck([NSString stringWithFormat:@"seam start (seam file %.0f Hz, outgoing %.0f Hz, incoming %.0f Hz)",
			TrackRate(s.player.currentItem), TrackRate(s.outgoing), TrackRate(s.incoming)], YES);
		BFLog(@"transition: seam starts in %.3fs (outgoing at %.3fs)", Sec(CMTimeSubtract(host, CMClockGetTime(CMClockGetHostTimeClock()))), t);
		return;
	}

	if (music.rate == 0) { [self drop:s why:@"paused"]; return; }
	AudioOutputCheck([NSString stringWithFormat:@"seam %.2fs in, Music on the %@ song", Sec(s.player.currentTime), current == s.outgoing ? @"outgoing" : @"incoming"], NO);
	double q = Sec(s.player.currentTime), t = seam.start + q;   // seam position, on the outgoing clock
	if (s.player.currentItem.status == AVPlayerItemStatusFailed || t > seam.end - 0.25) { [self drop:s why:@"seam ran out before the handoff"]; return; }
	// the incoming became current without us: Music's own crossfade (the outgoing keeps playing) or a skip (it stops)
	if (current == s.incoming && !s.forcedAdvance && s.phase == Playing && !Running(s.outgoing)
		&& Sec(s.outgoing.currentTime) < ItemEnd(s.outgoing, s.file.outgoingDuration) - 0.5) {
		[self drop:s why:[NSString stringWithFormat:@"skipped to the next song (outgoing stopped at %.2fs, ends at %.2fs)", Sec(s.outgoing.currentTime), ItemEnd(s.outgoing, s.file.outgoingDuration)]];
		return;
	}

	if (s.phase == Playing && t >= seam.handoff_from + 0.1) {
		BFLog(@"transition: handoff at %.2f (seam %.2fs in), Music on the %@ song", t, q, current == s.outgoing ? @"outgoing" : @"incoming");
		[self setPhase:Advancing of:s];
		if (current == s.outgoing) {
			s.forcedAdvance = YES;
			double end = ItemEnd(s.outgoing, s.file.outgoingDuration) - 0.05;
			BFInternalSeek = YES;
			[s.outgoing seekToTime:CMTimeMakeWithSeconds(end, 1000000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:nil];
			BFInternalSeek = NO;
		}
	}
	if (s.phase == Advancing) {
		if (current == s.incoming && Running(s.incoming)) { [self seekIncoming:s]; return; }
		if (CFAbsoluteTimeGetCurrent() - s.phaseSince > 2.0) [self drop:s why:@"Music did not move on to the incoming song"];
	}
	if (s.phase == Seeking && CFAbsoluteTimeGetCurrent() - s.phaseSince > 2.0) [self drop:s why:@"incoming seek took too long"];
}

// Where Music's incoming item must be at host time h to match the seam (valid in the handoff window).
+ (double)incomingTargetAt:(CMTime)h of:(BFSession *)s {
	const bf_seam seam = s.file.seam;
	double q = ItemTimeAt(s.player.currentItem, h);
	return seam.b_at_end - (seam.end - (seam.start + q));
}

+ (void)seekIncoming:(BFSession *)s {
	[self setPhase:Seeking of:s];
	CMTime h = HostIn(s.lead);
	double target = [self incomingTargetAt:h of:s];
	BFInternalSeek = YES;
	[s.incoming seekToTime:CMTimeMakeWithSeconds(target, 1000000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
		// let it run for a moment, then compare both clocks at the same host time
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			if (gSession != s || s.phase != Seeking) return;
			if (!finished || !Running(s.incoming)) { [self drop:s why:@"incoming seek did not finish"]; return; }
			CMTime now = HostIn(0);
			double off = ItemTimeAt(s.incoming, now) - [self incomingTargetAt:now of:s];
			BFLog(@"transition: incoming sought to %.3fs (lead %.3fs): off by %+.1f ms", target, s.lead, off * 1000);
			if (s.seekTries == 0 && fabs(off) < 0.5) gSeekLead = fmin(fmax(0.7 * gSeekLead + 0.3 * (s.lead - off), 0.05), 0.6);
			// Music's seeks land within about +-20 ms of where they are aimed, so a second one only for a gross miss;
			// the seam player is ours and follows the rate it is given exactly, so it closes the rest
			if (fabs(off) > RESEEK_S && ++s.seekTries < 3) {
				s.lead -= off;
				if (s.lead < 0.05) s.lead = 0.05;
				[self seekIncoming:s];
				return;
			}
			[self nudge:s off:off];
		});
	}];
	BFInternalSeek = NO;
}

// Plays the seam at 1 + off/span for span seconds, so it gains (or loses) exactly off against Music's incoming item.
+ (void)nudge:(BFSession *)s off:(double)off {
	double span = fmax(NUDGE_MIN_S, fabs(off) / NUDGE_MAX);
	double left = s.file.seam.end - 0.25 - (s.file.seam.start + Sec(s.player.currentTime));
	if (left < span + 0.6) span = fmax(NUDGE_MIN_S, fmax(fabs(off) / NUDGE_LIMIT, left - 0.6));   // squeezed, up to 6%
	if (fabs(off) <= SYNC_TOLERANCE_S || s.nudges >= 3 || left < span + 0.6 || fabs(off) / span > NUDGE_LIMIT + 1e-9) {
		if (fabs(off) > SYNC_TOLERANCE_S) BFLog(@"transition: crossing %+.1f ms off (%d nudges, %.2fs of seam left)", off * 1000, s.nudges, left);
		[self crossToMusic:s];
		return;
	}
	s.nudges++;
	[self setPhase:Nudging of:s];
	double rate = 1.0 + off / span;
	// an invalid time would mean "the time now", pinned to a host time in the future: a jump back. So the time each
	// host time really has is given, from the item's own timebase.
	AVPlayerItem *item = s.player.currentItem;
	CMTime from = HostIn(0.05), to = CMTimeAdd(from, CMTimeMakeWithSeconds(span, 1000000000));
	double qFrom = ItemTimeAt(item, from), qTo = qFrom + span * rate;
	[s.player setRate:rate time:CMTimeMakeWithSeconds(qFrom, 1000000000) atHostTime:from];
	BFLog(@"transition: nudging the seam by %+.1f ms (rate %.4f for %.2fs, %.3f -> %.3f)", off * 1000, rate, span, qFrom, qTo);
	// the return to 1.0 is scheduled ahead at an exact host time, so dispatch jitter does not count
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((span - 0.1) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (gSession != s || s.phase != Nudging) return;
		BFLog(@"transition: seam rate %.4f, timebase %.4f, %+.1f ms against the plan", s.player.rate,
			CMTimebaseGetRate(item.timebase), (ItemTimeAt(item, HostIn(0)) - (qFrom + Sec(CMTimeSubtract(HostIn(0), from)) * rate)) * 1000);
		[s.player setRate:1.0 time:CMTimeMakeWithSeconds(qTo, 1000000000) atHostTime:to];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			if (gSession != s || s.phase != Nudging) return;
			if (!Running(s.incoming)) { [self drop:s why:@"incoming stopped during the handoff"]; return; }
			CMTime now = HostIn(0);
			double after = ItemTimeAt(s.incoming, now) - [self incomingTargetAt:now of:s];
			BFLog(@"transition: after nudge %d: off by %+.1f ms", s.nudges, after * 1000);
			[self nudge:s off:after];
		});
	});
}

+ (void)crossToMusic:(BFSession *)s {
	[self setPhase:Crossing of:s];
	CMTime h = HostIn(0.08);
	double tb = ItemTimeAt(s.incoming, h), tq = ItemTimeAt(s.player.currentItem, h);
	BFSetMix(s.incoming, StepMix(s.incoming, 0, 1, tb, XFADE_S));
	BFSetMix(s.player.currentItem, StepMix(s.player.currentItem, 1, 0, tq, XFADE_S));
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.08 + XFADE_S + 0.2) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (gSession != s || s.phase != Crossing) return;
		BFLog(@"transition: handed over to Music at %.3fs", Sec(s.incoming.currentTime));
		[self finish:s];
	});
}

+ (void)finish:(BFSession *)s {
	if (s.phase != Armed && s.phase != Done) AudioOutputCheck(@"seam over", YES);
	[self setPhase:Done of:s];
	[s.player pause];
	[s.player replaceCurrentItemWithPlayerItem:nil];
	[[BFEngine shared] finishedWithSeam:s.file];
	if (gSession == s) gSession = nil;
	// a live pair armed during the handoff (the incoming is its outgoing song) left its mix to us until now
	[BFLive reapply:s.incoming];
	[BFLive reapply:s.outgoing];
	dispatch_async(dispatch_get_main_queue(), ^{ [[BFEngine shared] seamEnded]; });
	BFSeamFile *next = gWaiting;
	AVPlayerItem *out = gWaitingOut, *in = gWaitingIn;
	gWaiting = nil;
	if (!next) return;
	if (out && in) dispatch_async(dispatch_get_main_queue(), ^{ [self armWithSeam:next outgoing:out incoming:in]; });
	else [[BFEngine shared] finishedWithSeam:next];
}

// Gives Music its own sound back: the incoming item always, the outgoing one only while it is still what Music plays.
+ (void)drop:(BFSession *)s why:(NSString *)why {
	if (!s || s.phase == Done) return;
	BFLog(@"transition: dropped (%@) in phase %d", why, s.phase);
	if (![why hasPrefix:@"replaced"])   // a newer seam for the same songs: its own toast follows
		BFToastCancelled([NSString stringWithFormat:@"%p -> %p", s.outgoing, s.incoming], [why containsString:@"moved"] ? @"Song moved" : [why isEqualToString:@"paused"] ? @"Paused"
			: [why hasPrefix:@"skipped"] ? @"Skipped" : [why hasPrefix:@"Music is playing"] ? @"Other song" : @"Playback error");
	AVPlayer *music = BFMusicPlayer();
	if (music.currentItem == s.outgoing || s.phase == Armed) BFSetMix(s.outgoing, nil);
	BFSetMix(s.incoming, nil);
	[self finish:s];
}

+ (void)musicSeekedItem:(AVPlayerItem *)item to:(CMTime)time {
	if (BFInternalSeek || ![self holdsItem:item]) return;
	BFSession *s = gSession;
	// Music lining up the next song (it may rewind it when it becomes current) is fine until we line it up ourselves
	if (item == s.incoming && (s.phase == Armed || ((s.phase == Playing || s.phase == Advancing) && Sec(time) < 1.0))) return;
	// still well before the seam: it starts from the outgoing item's timebase, so nothing to redo
	if (s.phase == Armed && item == s.outgoing && Sec(time) < s.file.seam.start - ARM_BEFORE_S) return;
	[self drop:s why:@"the song was moved"];
}

@end
