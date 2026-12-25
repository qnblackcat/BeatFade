// SPDX-License-Identifier: GPL-3.0-only
#import "BFLive.h"
#import "BFCatalog.h"
#import "BFEngine.h"
#import "BFTransition.h"
#import "BFLog.h"
#import "BFToast.h"
#import "BFHooks.h"
#import <objc/runtime.h>
#include <roothide.h>
#include "core/bf_plan.h"

#define TOO_LATE_S 2.0        // a plan whose overlap starts sooner than this from now is not used
#define B_FROM_DB -30.0       // incoming comes in from silence, reaches this level after its first step, then rises evenly in dB
#define B_STEPS 6             // ... in this many linear ramps (AVAudioMix ramps are linear in gain) up to the swap
#define B_AT_SWAP_VOL 0.7f    // incoming level when the bass changes hands
#define OUT_RECEDE 0.35f      // outgoing level at the bass swap (as in core/bf_seam.c)
#define OPEN_BEATS 2.0        // incoming bass opens over this many of its beats after the swap
#define FALLBACK_FADE_S 4.0   // a dropped transition gets Music's default crossfade back

// MediaPlayer / MediaPlaybackCore / AVFCore private API, iOS 17.1.1 headers
@interface NSObject (BFMPAVItem)
- (AVPlayerItem *)playerItem;
- (long long)storeSubscriptionAdamID;
- (long long)storeItemInt64ID;
+ (id)sweepFilterEffectParametersWithMinimumCutOffFrequency:(unsigned int)minimum maximumCutOffFrequency:(unsigned int)maximum bypassThreshold:(float)threshold sweepValue:(float)value;
@end
@interface AVPlayerItem (BFOverlap)
@property (nonatomic) CMTime advanceTimeForOverlappedPlayback;
@end
@interface AVMutableAudioMixInputParameters (BFEffect)
- (void)setEffectParameters:(id)parameters;
@end

typedef NS_ENUM(int, LiveState) { LiveWaiting, LiveArmed, LiveDone };

@interface BFLivePair : NSObject
@property (weak) AVPlayerItem *a, *b;
@property (weak) id mpavA;
@property NSString *idA, *idB, *name;
@property NSString *pathA, *pathB;   // local files (beats from our own analysis when Apple has none for the song)
@property LiveState state;
@property double offset;        // A time where B's t = 0 sits (= A's advance time)
@property double tIn, tLast, tStop;   // A clock
@property double bLast, beatB;  // B clock: bass swap, and B's beat
@property float lastSweep;
@property BOOL bTrackSeen;   // B's mix was set again once its audio track was known
@property BOOL cancelled;    // armed, then dropped (a seek, Music clearing its crossfade): planned again when Music asks
@property BOOL replan;       // this pair is such a second plan: B may be queued already, Music sets A's advance again
@property BOOL toastWhilePlaying;   // its toast was asked for while A was Music's current song
@property BOOL cutLogged;     // "A stopped before its stop" logged
@end
@implementation BFLivePair @end

static NSMutableArray<BFLivePair *> *gPairs;

static NSMutableArray<BFLivePair *> *Pairs(void) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{ gPairs = [NSMutableArray array]; });
	return gPairs;
}

static NSDictionary *Config(void) {
	return [NSDictionary dictionaryWithContentsOfFile:jbroot(@"/var/mobile/Library/Caches/BeatFade/config.plist")] ?: @{};
}

static double Sec(CMTime t) { return CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : NAN; }

static double ItemEnd(AVPlayerItem *item) {
	double f = Sec(item.forwardPlaybackEndTime), d = Sec(item.duration);
	if (isfinite(f) && f > 0) return f;
	return isfinite(d) && d > 0 ? d : NAN;
}

static BOOL Running(AVPlayerItem *item) {
	CMTimebaseRef tb = item.timebase;
	return tb && CMTimebaseGetRate(tb) > 0;
}

static int AudioTrackID(AVPlayerItem *item) {
	for (AVPlayerItemTrack *track in item.tracks)
		if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) return track.assetTrack.trackID;
	return kCMPersistentTrackID_Invalid;
}

static NSString *SongID(id mpav) {
	long long n = [mpav respondsToSelector:@selector(storeSubscriptionAdamID)] ? [mpav storeSubscriptionAdamID] : 0;
	if (!n && [mpav respondsToSelector:@selector(storeItemInt64ID)]) n = [mpav storeItemInt64ID];
	return n ? [NSString stringWithFormat:@"%lld", n] : nil;
}

// The sweep filter's values: the one that cuts the bass and the one that leaves the sound alone. Off unless both are set.
static BOOL SweepValues(float *cut, float *open) {
	NSDictionary *c = Config();
	NSNumber *a = c[@"liveSweepCut"], *b = c[@"liveSweepOpen"];
	if (!a || !b) return NO;
	*cut = a.floatValue; *open = b.floatValue;
	return YES;
}

static id SweepEffect(float value) {
	Class effect = NSClassFromString(@"AVAudioMixSweepFilterEffectParameters");
	if (!effect) return nil;
	@try {   // the factory throws outside 0...1
		return [effect sweepFilterEffectParametersWithMinimumCutOffFrequency:200 maximumCutOffFrequency:20000 bypassThreshold:0.05 sweepValue:value];
	} @catch (NSException *e) {
		BFLog(@"live: sweep filter refused %.2f: %@", value, e.reason);
		return nil;
	}
}

// Sets an item's mix, unless the engine is playing a seam into it: then its mix (the incoming silent until the
// handoff) wins, and ours is set when the engine lets go (+reapply:). Two local songs in a row are the engine's, and
// the second one is often the outgoing song of a live pair armed during the handoff.
static char kRampsKey, kLoggedKey, kRemovedKey, kGainBaseKey, kGainLoggedKey;

// The file behind an item, for the log: "m4p", "movpkg"...
static NSString *ItemKind(AVPlayerItem *item) {
	AVAsset *asset = item.asset;
	NSURL *url = [asset isKindOfClass:[AVURLAsset class]] ? ((AVURLAsset *)asset).URL : nil;
	return url.pathExtension.length ? url.pathExtension : url ? url.scheme : NSStringFromClass([asset class]);
}

// The item was in Music's queue once and was taken out (Music puts the same object back when it rebuilds its queue)
static BOOL WasRemoved(AVPlayerItem *item) { return item && objc_getAssociatedObject(item, &kRemovedKey) != nil; }

@interface AVPlayerItem (BFGain)
- (float)volumeAdjustment;               // private (AVFCore): the item's own gain, 1 when Sound Check is off
- (void)setVolumeAdjustment:(float)value;
@end

// An HLS item (a .movpkg download, a stream): AVQueuePlayer plays the two songs overlapped but does not apply an audio
// mix to it, so our volume curve is followed through the item's own gain instead (experiment, see tick)
static BOOL IsHLS(AVPlayerItem *item) {
	NSString *kind = ItemKind(item);
	return [kind isEqualToString:@"movpkg"] || [kind isEqualToString:@"m3u8"] || [kind hasPrefix:@"http"];
}

static void LiveSetMix(AVPlayerItem *item, AVAudioMix *mix) {
	if (!item) return;
	if ([BFTransition holdsItem:item]) { BFLog(@"live: mix for %p waits, the engine is handing over to it", item); return; }
	BFSetMix(item, mix);
	// what the tweak set on the item, once per change of the volume curve (the bass filter following B is not logged)
	NSString *ramps = mix ? objc_getAssociatedObject(mix, &kRampsKey) ?: @"(Music's default fade)" : @"none";
	NSString *track = @"";
	for (AVAudioMixInputParameters *params in mix.inputParameters) track = [NSString stringWithFormat:@" track %d", params.trackID];
	NSString *line = [ramps stringByAppendingString:track];
	if ([objc_getAssociatedObject(item, &kLoggedKey) isEqualToString:line]) return;
	objc_setAssociatedObject(item, &kLoggedKey, line, OBJC_ASSOCIATION_COPY_NONATOMIC);
	BFLog(@"live: mix set on {%@} (%@, audio track %d%@):%@ %@", BFItemDescription(item), ItemKind(item),
		AudioTrackID(item), WasRemoved(item) ? @", put back after Music removed it" : @"", track, ramps);
}

typedef struct { double t0, t1; float v0, v1; } Ramp;

// The mix for `item` from every armed pair it is in (incoming of one, outgoing of the next), at item time `t`.
// Returns nil when no pair uses the item. *sweep gets the filter value in use (NAN: none).
// The volume curve for `item` from every armed pair it is in: ramps (item time), the volume before the first one, whether
// it is a pair's incoming song (bLast, beatB: that pair's). Returns the number of ramps, -1 when no pair uses the item.
#define MAX_RAMPS (B_STEPS + 4)
static int CurveFor(AVPlayerItem *item, Ramp *ramps, float *startOut, BOOL *incomingOut, double *bLastOut, double *beatBOut) {
	int n = 0;
	BOOL hasIn = NO;
	float start = 1;
	BOOL used = NO, incoming = NO;
	double bLast = 0, beatB = 0;
	@synchronized (Pairs()) {
		for (BFLivePair *p in Pairs()) {
			if (p.state != LiveArmed) continue;
			if (p.b == item && !hasIn) {
				used = incoming = hasIn = YES;
				start = 0;
				bLast = p.bLast; beatB = p.beatB;
				// silence -> B_FROM_DB over the first step, then the same number of dB a second up to B_AT_SWAP_VOL at the swap
				double toDB = 20 * log10(B_AT_SWAP_VOL);
				float v = 0;
				for (int k = 1; k <= B_STEPS; k++) {
					float w = k == B_STEPS ? B_AT_SWAP_VOL : (float)pow(10, (B_FROM_DB + (toDB - B_FROM_DB) * (k - 1) / (B_STEPS - 1)) / 20);
					ramps[n++] = (Ramp){ p.bLast * (k - 1) / B_STEPS, p.bLast * k / B_STEPS, v, w };
					v = w;
				}
				ramps[n++] = (Ramp){ p.bLast, p.bLast + OPEN_BEATS * p.beatB, B_AT_SWAP_VOL, 1 };
			}
		}
		for (BFLivePair *p in Pairs()) {
			if (p.state != LiveArmed || p.a != item || n > B_STEPS + 1) continue;
			if (n && p.tIn < ramps[n - 1].t1) continue;   // a song too short for both: keep its way in
			used = YES;
			ramps[n++] = (Ramp){ p.tIn, p.tLast, 1, OUT_RECEDE };
			ramps[n++] = (Ramp){ p.tLast, p.tStop, OUT_RECEDE, 0 };
		}
	}
	*startOut = start; *incomingOut = incoming; *bLastOut = bLast; *beatBOut = beatB;
	return used ? n : -1;
}

// The curve's volume at item time t
static float CurveAt(const Ramp *ramps, int n, float start, double t) {
	float v = start;
	for (int i = 0; i < n; i++) {
		if (ramps[i].t1 <= ramps[i].t0) continue;
		if (t < ramps[i].t0) break;
		if (t < ramps[i].t1) return ramps[i].v0 + (ramps[i].v1 - ramps[i].v0) * (float)((t - ramps[i].t0) / (ramps[i].t1 - ramps[i].t0));
		v = ramps[i].v1;
	}
	return v;
}

static AVAudioMix *MixFor(AVPlayerItem *item, double t, float *sweep) {
	Ramp ramps[MAX_RAMPS];
	float start;
	BOOL incoming;
	double bLast, beatB;
	int n = CurveFor(item, ramps, &start, &incoming, &bLast, &beatB);
	if (sweep) *sweep = NAN;
	if (n < 0) return nil;
	AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParameters];
	int track = AudioTrackID(item);
	if (track != kCMPersistentTrackID_Invalid) params.trackID = track;   // the sweep filter only works on the real track
	[params setVolume:start atTime:kCMTimeZero];
	for (int i = 0; i < n; i++) {
		if (ramps[i].t1 <= ramps[i].t0) continue;
		[params setVolumeRampFromStartVolume:ramps[i].v0 toEndVolume:ramps[i].v1
			timeRange:CMTimeRangeMake(CMTimeMakeWithSeconds(ramps[i].t0, 1000000), CMTimeMakeWithSeconds(ramps[i].t1 - ramps[i].t0, 1000000))];
	}
	float cut, open;
	if (incoming && track != kCMPersistentTrackID_Invalid && SweepValues(&cut, &open)) {
		double end = bLast + OPEN_BEATS * beatB;
		if (!isfinite(t) || t < end) {
			double x = !isfinite(t) || t <= bLast ? 0 : (t - bLast) / (end - bLast);
			float value = (float)(cut + (open - cut) * x);
			id effect = SweepEffect(value);
			if (effect) { [params setEffectParameters:effect]; if (sweep) *sweep = value; }
		}
	}
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[params];
	NSMutableString *text = [NSMutableString stringWithFormat:@"start %.2f", start];
	for (int i = 0; i < n; i++) if (ramps[i].t1 > ramps[i].t0) [text appendFormat:@", %.2f->%.2f over %.2f..%.2fs", ramps[i].v0, ramps[i].v1, ramps[i].t0, ramps[i].t1];
	objc_setAssociatedObject(mix, &kRampsKey, text, OBJC_ASSOCIATION_COPY_NONATOMIC);
	return mix;
}

static void Apply(AVPlayerItem *item, float *sweep) {
	if (!item) return;
	LiveSetMix(item, MixFor(item, Sec(item.currentTime), sweep));
}

// Items whose gain we drive (weak): set back to Music's own gain once no armed pair uses them
static NSHashTable<AVPlayerItem *> *GainItems(void) {
	static NSHashTable *t;
	if (!t) t = [NSHashTable weakObjectsHashTable];
	return t;
}

static void SetGain(AVPlayerItem *item, float curve, NSString *why) {
	if (![item respondsToSelector:@selector(setVolumeAdjustment:)]) return;
	NSNumber *base = objc_getAssociatedObject(item, &kGainBaseKey);
	if (!base) {   // Music's own gain (Sound Check), taken once: ours multiplies it
		base = @(item.volumeAdjustment);
		objc_setAssociatedObject(item, &kGainBaseKey, base, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		[GainItems() addObject:item];
	}
	float value = base.floatValue * curve;
	if (fabsf(item.volumeAdjustment - value) < 0.002f) return;
	item.volumeAdjustment = value;
	// logged every 0.1 of change, and at silence and full
	NSNumber *last = objc_getAssociatedObject(item, &kGainLoggedKey);
	if (!last || fabsf(last.floatValue - curve) >= 0.1f || ((curve == 0 || curve == 1) && last.floatValue != curve)) {
		objc_setAssociatedObject(item, &kGainLoggedKey, @(curve), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		BFLog(@"live: gain on %p (%@ %@ at %.2fs): %.3f x Music's %.3f = %.3f, reads back %.3f%@", item, ItemKind(item),
			[item respondsToSelector:@selector(contentItemID)] ? [item performSelector:@selector(contentItemID)] : @"", Sec(item.currentTime),
			curve, base.floatValue, value, item.volumeAdjustment, why ?: @"");
	}
}

// Config liveHLSGain (default YES). NO leaves HLS items to the audio mix alone, to hear whether AVQueuePlayer applies it.
static BOOL HLSGainOn(void) {
	static int last = -1;
	NSNumber *value = Config()[@"liveHLSGain"];
	BOOL on = value ? value.boolValue : YES;
	if (last != on) { last = on; BFLog(@"live: HLS gain %@ (config liveHLSGain)", on ? @"on" : @"OFF: HLS items get the audio mix only"); }
	return on;
}

// Every tick: HLS items of armed pairs follow the curve; the others we drove get Music's gain back
static void DriveGains(void) {
	NSMutableSet<AVPlayerItem *> *live = [NSMutableSet set];
	@synchronized (Pairs()) {
		for (BFLivePair *p in Pairs()) {
			if (p.state != LiveArmed) continue;
			if (p.a && IsHLS(p.a)) [live addObject:p.a];
			if (p.b && IsHLS(p.b)) [live addObject:p.b];
		}
	}
	if (live.count && !HLSGainOn()) [live removeAllObjects];
	for (AVPlayerItem *item in live) {
		Ramp ramps[MAX_RAMPS];
		float start;
		BOOL incoming;
		double bLast, beatB;
		int n = CurveFor(item, ramps, &start, &incoming, &bLast, &beatB);
		if (n < 0) continue;
		double t = Sec(item.currentTime);
		SetGain(item, CurveAt(ramps, n, start, isfinite(t) ? t : 0), nil);
	}
	for (AVPlayerItem *item in GainItems().allObjects) {
		if ([live containsObject:item]) continue;
		NSNumber *base = objc_getAssociatedObject(item, &kGainBaseKey);
		if (base) item.volumeAdjustment = base.floatValue;
		BFLog(@"live: gain on %p (%@) back to Music's %.3f, reads back %.3f", item, ItemKind(item), base.floatValue, item.volumeAdjustment);
		objc_setAssociatedObject(item, &kGainBaseKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		objc_setAssociatedObject(item, &kGainLoggedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		[GainItems() removeObject:item];
	}
}

@implementation BFLive

// Synchronous: AVQueuePlayer takes the advance time when Music inserts the incoming item, right after this call, and
// ignores later changes; so the plan must exist before Music's own setAdvanceTimeForOverlappedPlayback (the hook swaps it).
+ (void)noteOutgoing:(id)outgoing incoming:(id)incoming {
	[self pairOutgoing:outgoing incoming:incoming];
}

// The item is in Music's queue (current or waiting). For B, its advance time on A is then fixed.
static BOOL Queued(AVPlayerItem *item) {
	AVPlayer *player = BFMusicPlayer();
	return item && [player isKindOfClass:[AVQueuePlayer class]] && [[(AVQueuePlayer *)player items] containsObject:item];
}

// A mix of ours is playing: a live pair whose A has reached its mix start and not yet ended (till tick marks it done),
// or the engine's seam. Its listener hears this pair: toasts of the pair after it wait (BFToastHoldWhile).
+ (BOOL)mixing {
	if ([BFTransition isPlayingSeam]) return YES;
	NSArray *pairs;
	@synchronized (Pairs()) { pairs = [Pairs() copy]; }
	for (BFLivePair *p in pairs) {
		if (p.state != LiveArmed || !p.a || !p.b) continue;
		double ta = Sec(p.a.currentTime);
		if (BFMusicPlayer().currentItem == p.b || (isfinite(ta) && ta >= p.tIn - 0.2)) return YES;
	}
	return NO;
}

+ (void)pairOutgoing:(id)outgoing incoming:(id)incoming {
	static dispatch_once_t once;
	dispatch_once(&once, ^{ BFToastHoldWhile(^BOOL { return [BFLive mixing]; }); });
	AVPlayerItem *a = [outgoing respondsToSelector:@selector(playerItem)] ? [outgoing playerItem] : nil;
	AVPlayerItem *b = [incoming respondsToSelector:@selector(playerItem)] ? [incoming playerItem] : nil;
	if (!a || !b || a == b) return;
	BFLivePair *again = nil;
	@synchronized (Pairs()) {
		for (BFLivePair *p in Pairs()) {
			if (p.a != a || p.b != b) continue;
			if (!(p.state == LiveDone && p.cancelled)) return;   // Music asks many times per pair
			again = p;
		}
		// After a seek Music clears A's advance and sets it again some 10 s later, asking about the pair first; AVQueuePlayer
		// then takes the new advance time even though B is queued. The cancelled pair is planned again (the toast says
		// "Too late" when there is no time left).
		if (again) [Pairs() removeObject:again];
	}
	if (again) BFLog(@"live: %@: Music asks again after the cancel: planned again", again.name ?: [NSString stringWithFormat:@"%@ -> %@", again.idA, again.idB]);
	NSNumber *on = Config()[@"live"];
	if (!BFEnabled() || (on && !on.boolValue)) return;
	NSString *idA = SongID(outgoing), *idB = SongID(incoming);
	NSString *pathA = [[BFEngine shared] localPathOf:a], *pathB = [[BFEngine shared] localPathOf:b];
	BOOL bothLocal = pathA && pathB;   // not supported: Music's own crossfade
	// Repeat One: Music queues the same song again as a new item
	BOOL sameSong = ((idA && [idA isEqual:idB]) || (pathA && [pathA isEqual:pathB])) && !BFMixSameSong();
	BFLivePair *pair = [BFLivePair new];
	pair.replan = again != nil;
	pair.a = a; pair.b = b; pair.mpavA = outgoing; pair.idA = idA; pair.idB = idB; pair.pathA = pathA; pair.pathB = pathB;
	pair.state = (idA || pathA) && (idB || pathB) && !bothLocal && !sameSong ? LiveWaiting : LiveDone;
	@synchronized (Pairs()) {
		// the queue changed under a pair that has not played yet: that one is off
		for (BFLivePair *p in Pairs()) if (p.a == a && p.state != LiveDone) [self drop:p why:@"Music queued another song after it"];
		[Pairs() addObject:pair];
		[Pairs() filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(BFLivePair *p, NSDictionary *bindings) { return p.a && p.b; }]];
	}
	NSString *sides = [NSString stringWithFormat:@"%@ -> %@", idA ?: pathA.lastPathComponent ?: @"none", idB ?: pathB.lastPathComponent ?: @"none"];
	if (pair.state == LiveDone) {
		if (sameSong) { BFLog(@"live: %@: the same song again, off in Settings: left to Music", sides); BFToastFallback(sides, pathA != nil, pathB != nil, @"Same song"); }
		else if (bothLocal) { BFLog(@"live: %@: two local files, not supported: Music's own crossfade", sides); BFToastFallback(sides, YES, YES, @"Not supported"); }
		else { BFLog(@"live: %@: neither a catalog song nor a local file: Music's own crossfade", sides); BFToastShow(sides, @"Crossfade", @"Not supported"); }
		return;
	}
	NSMutableArray<NSString *> *fetch = [NSMutableArray array];
	if (idA && ![[BFCatalog shared] recordFor:idA]) [fetch addObject:idA];
	if (idB && ![[BFCatalog shared] recordFor:idB]) [fetch addObject:idB];
	if (!fetch.count) {
		BFLog(@"live: pair %@ noted (B queued already: %d)", sides, Queued(b));
		[self plan:pair];
		return;
	}
	// not cached: fetched for the next time; this pair only if the records come before Music queues B (rare)
	BFLog(@"live: pair %@ noted, fetching Apple's analysis", sides);
	[[BFCatalog shared] fetch:fetch done:^{ [self plan:pair]; }];
}

// Any thread, once both records are on hand.
// The songs of a pair, for the toast: the same words for another pair still show
static NSString *PairKey(BFLivePair *p) {
	return [NSString stringWithFormat:@"%@ -> %@", p.idA ?: p.pathA.lastPathComponent, p.idB ?: p.pathB.lastPathComponent];
}

// A song's beats: Apple's analysis, else our own of the local file. `name` is set either way when known.
static BOOL SideSong(NSString *songID, NSString *path, bf_song *song, NSString **name, BOOL *local, NSString **why) {
	memset(song, 0, sizeof(*song));
	*local = NO;
	NSDictionary *r = songID ? [[BFCatalog shared] recordFor:songID] : nil;
	*name = r ? BFCatalogName(r) : path.lastPathComponent ?: songID;
	if (r && BFCatalogSong(r, song)) return YES;
	if (path) {
		*local = YES;
		if ([[BFEngine shared] copySongAtPath:path into:song]) return YES;
		*why = @"its local file is not analysed yet (started now)";
		return NO;
	}
	*why = @"Apple has no beats for it";
	return NO;
}

+ (void)plan:(BFLivePair *)pair {
	if (pair.state != LiveWaiting) return;
	AVPlayerItem *a = pair.a, *b = pair.b;
	bf_song sa, sb;
	NSString *nameA, *nameB, *whyA, *whyB;
	BOOL localA, localB;
	BOOL okA = SideSong(pair.idA, pair.pathA, &sa, &nameA, &localA, &whyA), okB = SideSong(pair.idB, pair.pathB, &sb, &nameB, &localB, &whyB);
	pair.name = [NSString stringWithFormat:@"\"%@\"%@ -> \"%@\"%@", nameA, localA ? @" (local)" : @"", nameB, localB ? @" (local)" : @""];
	if (!a || !b) { bf_song_free(&sa); bf_song_free(&sb); pair.state = LiveDone; BFLog(@"live: %@: the items are gone", pair.name); return; }
	if (!okA || !okB) {
		BFLog(@"live: %@: no beats for the %@: Music's own crossfade", pair.name,
			!okA && !okB ? [NSString stringWithFormat:@"two songs (%@; %@)", whyA, whyB] : !okA ? [@"outgoing: " stringByAppendingString:whyA] : [@"incoming: " stringByAppendingString:whyB]);
		bf_song_free(&sa); bf_song_free(&sb);
		pair.state = LiveDone;
		NSString *why = !okA ? whyA : whyB;
		BFToastFallback(PairKey(pair), pair.pathA != nil, pair.pathB != nil, [why containsString:@"not analysed"] ? @"Not analysed" : @"No beats");
		return;
	}
	bf_plan plan;
	int rc = bf_plan_make(&sa, &sb, BF_STYLE_RINGOUT, &plan);
	char note[512] = "";
	int rules = rc == 0 ? bf_plan_apple_rules(&sa, &sb, &plan, note, sizeof(note)) : 0;
	char vocalNote[256] = "";
	int vocalBars = rc == 0 && rules == 0 ? bf_plan_vocals(&sa, &sb, &plan, vocalNote, sizeof(vocalNote)) : -1;
	double firstBeatB = sb.beats[0];
	bf_song_free(&sa); bf_song_free(&sb);
	BOOL outLocal = pair.pathA != nil, inLocal = pair.pathB != nil;
	if (rc != 0) {
		BFLog(@"live: %@: no plan: Music's own crossfade", pair.name);
		pair.state = LiveDone;
		BFToastFallback(PairKey(pair), outLocal, inLocal, @"No plan");
		return;
	}
	if (rules != 0) {
		BFLog(@"live: %@: Apple's rules: %s: Music's own crossfade", pair.name, note);
		pair.state = LiveDone;
		BFToastFallback(PairKey(pair), outLocal, inLocal, strstr(note, "beats per bar") ? @"Not 4/4" : strstr(note, "seam limit") ? @"Too short" : @"Unsteady ending");
		return;
	}
	if (note[0]) BFLog(@"live: %@: Apple's rules: %s", pair.name, note);
	if (vocalNote[0]) BFLog(@"live: %@: %s", pair.name, vocalNote);
	else if (vocalBars < 0) BFLog(@"live: %@: vocals unknown (a record from before Update, or a local file): not checked", pair.name);
	double limit = BFTempoSkipLimit(), gap = BFTempoGap(plan.tempo_a, plan.tempo_b);
	if (!BFTempoGapTooBig(gap, limit) && BFShortUnmatched() && BFTempoGapTooBig(gap, BF_SHORT_FROM_GAP)) {
		// the two tempos are not stretched together: the beats drift apart over a long overlap
		char shortNote[160];
		if (bf_plan_cap_seam(&plan, BF_SHORT_SEAM_S, 2, shortNote, sizeof(shortNote)) > 0)
			BFLog(@"live: %@: tempo %.1f -> %.1f is %.0f %% apart: %s", pair.name, plan.tempo_a, plan.tempo_b, gap * 100, shortNote);
	}
	if (BFTempoGapTooBig(gap, limit)) {
		BFLog(@"live: %@: tempo %.1f -> %.1f is %.0f %% apart (limit %.0f %%): Music's own crossfade", pair.name, plan.tempo_a, plan.tempo_b, gap * 100, limit * 100);
		pair.state = LiveDone;
		BFToastFallback(PairKey(pair), outLocal, inLocal, [NSString stringWithFormat:@"Tempo gap %.0f%%", gap * 100]);
		return;
	}
	double offset = plan.t_in - firstBeatB, now = Sec(a.currentTime), end = ItemEnd(a);
	pair.offset = offset; pair.tIn = plan.t_in; pair.tLast = plan.t_last; pair.tStop = plan.t_stop;
	pair.bLast = plan.t_last - offset; pair.beatB = 60.0 / plan.tempo_b;
	NSString *numbers = [NSString stringWithFormat:@"tempo %.1f -> %.1f, B starts at A %.2fs (B's first beat %.2fs lands on t_in %.2fs), "
		"bass swap at A %.2fs (B %.2fs), A gone at %.2fs, %d bars of overlap, Music ends A at %.2fs", plan.tempo_a, plan.tempo_b, offset,
		firstBeatB, plan.t_in, plan.t_last, pair.bLast, plan.t_stop, plan.overlap_bars, end];
	if (offset < 0 || !isfinite(now) || offset < now + TOO_LATE_S) {
		BFLog(@"live: %@: too late (A at %.2fs): %@", pair.name, now, numbers);
		pair.state = LiveDone;
		BFToastFallback(PairKey(pair), outLocal, inLocal, @"Too late");
		return;
	}
	// B already queued: AVQueuePlayer took A's advance time then and ignores changes. Still ours when an earlier plan of
	// this pair set it (Music asks again when A becomes current); otherwise Music's crossfade stays.
	BOOL queued = Queued(b) && !pair.replan;
	if (queued) {
		double fixed = Sec(a.advanceTimeForOverlappedPlayback);
		if (!(isfinite(fixed) && fabs(fixed - offset) < 0.01)) {
			pair.state = LiveDone;
			BFLog(@"live: %@: Music queued B before the plan was ready (advance fixed at %.2fs, plan %.2fs): Music's own crossfade", pair.name, fixed, offset);
			BFToastFallback(PairKey(pair), outLocal, inLocal, @"Queued early");
			return;
		}
	}
	if (isfinite(end) && plan.t_stop > end) BFLog(@"live: %@: A's planned stop %.2fs is past where Music ends it (%.2fs)", pair.name, plan.t_stop, end);
	pair.state = LiveArmed;
	BFLog(@"live: armed %@%@: %@", pair.name, queued ? @" (B queued, our advance time already in place)" : @"", numbers);
	BFToastPair(PairKey(pair), outLocal, inLocal, plan.t_in);
	pair.toastWhilePlaying = BFMusicPlayer().currentItem == a;
	BFLog(@"live: %@: B volume: silence -> %.0f dB at B %.2fs, then %.1f dB/s to %.1f dB at the swap (B %.2fs), 0 dB %.2fs later", pair.name,
		B_FROM_DB, pair.bLast / B_STEPS, (20 * log10(B_AT_SWAP_VOL) - B_FROM_DB) / (pair.bLast * (B_STEPS - 1) / B_STEPS), 20 * log10(B_AT_SWAP_VOL),
		pair.bLast, OPEN_BEATS * pair.beatB);
	if (!queued) [a setAdvanceTimeForOverlappedPlayback:CMTimeMakeWithSeconds(offset, 1000000)];   // the hook keeps ours from now on
	Apply(a, NULL);
	float sweep;
	Apply(b, &sweep);
	pair.lastSweep = sweep;
}

// The "cancelled" toast, only for a cancel that holds: a skip to the next song by hand makes Music clear the advance
// time of the pair it had and set the queue up again (the same pair is armed again ~2 s later), and a pair whose A is
// no longer playing was left by the listener. Neither is news.
+ (void)toastCancelled:(BFLivePair *)p why:(NSString *)why {
	NSString *idA = p.idA, *idB = p.idB;
	__weak AVPlayerItem *wa = p.a;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		AVPlayerItem *a = wa;
		if (!a || BFMusicPlayer().currentItem != a) {
			BFLog(@"live: %@ -> %@ cancelled (%@), A no longer playing: no toast, its toast hidden if up", idA, idB, why);
			BFToastHideIfAbout([NSString stringWithFormat:@"%@ -> %@", idA, idB]);
			return;
		}
		@synchronized (Pairs()) {
			for (BFLivePair *q in Pairs())
				if (q.state != LiveDone && [q.idA isEqual:idA] && [q.idB isEqual:idB]) {
					BFLog(@"live: %@ -> %@ cancelled (%@) but set up again: no toast", idA, idB, why);
					return;
				}
		}
		BFToastCancelled([NSString stringWithFormat:@"%@ -> %@", idA, idB], why);
	});
}

+ (void)drop:(BFLivePair *)p why:(NSString *)why {
	if (p.state == LiveDone) return;
	BOOL wasArmed = p.state == LiveArmed;
	p.state = LiveDone;
	p.cancelled = wasArmed && [why containsString:@"moved to"];
	BFLog(@"live: dropped %@ (%@)", p.name ?: [NSString stringWithFormat:@"%@ -> %@", p.idA, p.idB], why);
	if (!wasArmed) return;
	[self toastCancelled:p why:[why hasPrefix:@"Music queued"] ? @"Queue changed" : [why containsString:@"moved to"] ? @"Song moved" : @"Queue changed"];
	AVPlayerItem *a = p.a, *b = p.b;
	// Music's default 4 s crossfade back, at the advance time AVQueuePlayer actually uses: ours (it took it when B was
	// queued and ignores later changes)
	double adv = p.offset, now = Sec(a.currentTime);
	if (isfinite(now) && adv > now + 0.5) {
		AVMutableAudioMixInputParameters *pa = [AVMutableAudioMixInputParameters audioMixInputParameters], *pb = [AVMutableAudioMixInputParameters audioMixInputParameters];
		[pa setVolumeRampFromStartVolume:1 toEndVolume:0 timeRange:CMTimeRangeMake(CMTimeMakeWithSeconds(adv, 1000000), CMTimeMakeWithSeconds(FALLBACK_FADE_S, 1000000))];
		[pb setVolumeRampFromStartVolume:0 toEndVolume:1 timeRange:CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(FALLBACK_FADE_S, 1000000))];
		AVMutableAudioMix *ma = [AVMutableAudioMix audioMix], *mb = [AVMutableAudioMix audioMix];
		ma.inputParameters = @[pa]; mb.inputParameters = @[pb];
		objc_setAssociatedObject(ma, &kRampsKey, [NSString stringWithFormat:@"dropped: 1->0 over %.2f..%.2fs", adv, adv + FALLBACK_FADE_S], OBJC_ASSOCIATION_COPY_NONATOMIC);
		objc_setAssociatedObject(mb, &kRampsKey, [NSString stringWithFormat:@"dropped: 0->1 over 0..%.2fs", FALLBACK_FADE_S], OBJC_ASSOCIATION_COPY_NONATOMIC);
		LiveSetMix(a, ma); LiveSetMix(b, mb);
	} else {
		LiveSetMix(a, MixFor(a, now, NULL));
		LiveSetMix(b, MixFor(b, Sec(b.currentTime), NULL));
	}
}

+ (NSNumber *)crossfadeSecondsFor:(id)mpavItem {
	@synchronized (Pairs()) {
		for (BFLivePair *p in Pairs()) {
			if (p.state != LiveArmed || p.mpavA != mpavItem) continue;
			double end = ItemEnd(p.a);
			return isfinite(end) && end > p.offset ? @(end - p.offset) : nil;
		}
	}
	return nil;
}

+ (CMTime)advanceTimeFor:(AVPlayerItem *)item proposed:(CMTime)proposed {
	BFLivePair *suspect = nil;
	CMTime result = kCMTimeInvalid;
	@synchronized (Pairs()) {
		for (BFLivePair *p in Pairs()) {
			if (p.a != item || p.state == LiveDone) continue;
			double t = Sec(proposed);
			if (!isfinite(t)) {
				// Music clearing A's advance before the overlap. Often only a reset: when a song becomes current (after a
				// crossfade, or a skip by hand) Music clears its advance and its mix and sets both again a millisecond
				// later. Only a clear that stays is a cancel. Once B plays, Music clearing A's advance is only tidying up.
				double now = Sec(item.currentTime);
				if (BFMusicPlayer().currentItem == item && !(isfinite(now) && now >= p.offset)) suspect = p;
				break;
			}
			if (p.state == LiveArmed) result = CMTimeMakeWithSeconds(p.offset, 1000000);
			break;
		}
	}
	if (suspect) {
		__weak BFLivePair *wp = suspect;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self checkCleared:wp]; });
	}
	return result;
}

// A second after Music cleared A's advance: a cancel if it is still cleared, else the reset it usually is
+ (void)checkCleared:(BFLivePair *)p {
	if (!p || p.state == LiveDone) return;
	AVPlayerItem *a = p.a;
	NSString *name = p.name ?: [NSString stringWithFormat:@"%@ -> %@", p.idA, p.idB];
	double adv = a ? Sec(a.advanceTimeForOverlappedPlayback) : NAN, now = a ? Sec(a.currentTime) : NAN;
	if (!a || BFMusicPlayer().currentItem != a || isfinite(adv) || (isfinite(now) && now >= p.offset)) {
		BFLog(@"live: %@: Music cleared its crossfade and set it again (advance %.2fs): kept", name, adv);
		return;
	}
	BOOL armed = p.state == LiveArmed;
	p.state = LiveDone;
	p.cancelled = armed;
	BFLog(@"live: dropped %@ (Music cancelled its crossfade)", name);
	if (armed) { LiveSetMix(p.a, nil); LiveSetMix(p.b, nil); [self toastCancelled:p why:@"Music cancelled"]; }
}

+ (void)reapply:(AVPlayerItem *)item {
	if (!item || ![self holdsItem:item]) return;
	BFLog(@"live: engine let go of %p: our mix set", item);
	Apply(item, NULL);
}

+ (BOOL)holdsItem:(AVPlayerItem *)item {
	if (!item) return NO;
	@synchronized (Pairs()) {
		for (BFLivePair *p in Pairs()) if (p.state == LiveArmed && (p.a == item || p.b == item)) return YES;
	}
	return NO;
}

+ (void)musicRemovedItems:(NSArray<AVPlayerItem *> *)items {
	for (AVPlayerItem *item in items) objc_setAssociatedObject(item, &kRemovedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (void)musicSeekedItem:(AVPlayerItem *)item to:(CMTime)time {
	if (BFInternalSeek || ![self holdsItem:item]) return;
	double t = Sec(time);
	dispatch_async(dispatch_get_main_queue(), ^{
		NSArray *pairs;
		@synchronized (Pairs()) { pairs = [Pairs() copy]; }
		for (BFLivePair *p in pairs) {
			if (p.state != LiveArmed) continue;
			// Music lining the incoming song up at its start, or the outgoing one moved to a point still before the overlap
			// (the mixes and the advance time are in the item's own clock, so nothing changes): fine
			BOOL fine = isfinite(t) && (p.b == item ? t < 1.0 : t < p.offset - TOO_LATE_S);
			if (!fine) [self drop:p why:[NSString stringWithFormat:@"%@ moved to %.2fs", p.a == item ? @"A" : @"B", t]];
		}
	});
}

+ (void)tick {
	NSArray *pairs;
	@synchronized (Pairs()) { pairs = [Pairs() copy]; }
	if (GainItems().count || pairs.count) DriveGains();
	if (!pairs.count) return;
	AVPlayer *music = BFMusicPlayer();
	AVPlayerItem *current = music.currentItem;
	for (BFLivePair *p in pairs) {
		if (p.state != LiveArmed) continue;
		AVPlayerItem *a = p.a, *b = p.b;
		// At the advance time AVQueuePlayer makes B its current item and A plays on beside it (out of the queue) to its
		// own end, faded out by our curve. A no longer running before its stop while B plays means there was no overlap.
		if (!p.cutLogged && b && current == b && music.rate > 0) {
			double ta = Sec(a.currentTime);
			if (!a || (!Running(a) && isfinite(ta) && ta < p.tStop - 0.5)) {
				p.cutLogged = YES;
				BFLog(@"live: %@: A stopped before its stop: B at %.2fs, A %@ (its stop %.2fs); A %@%@, B %@%@", p.name, Sec(b.currentTime),
					!a ? @"gone" : [NSString stringWithFormat:@"at %.2fs", ta], p.tStop,
					a ? ItemKind(a) : @"?", WasRemoved(a) ? @" (put back after Music removed it)" : @"",
					ItemKind(b), WasRemoved(b) ? @" (put back after Music removed it)" : @"");
			}
		}
		if (!a || !b) { [self drop:p why:@"the items are gone"]; continue; }
		if (current && current != a && current != b) {
			// A waiting its turn further down the queue (Music plans the pair after next too): keep the pair
			if (!Queued(a)) [self drop:p why:@"Music is playing another song"];
			continue;
		}
		// planned while A waited in the queue (its toast was held back as a repeat, or replaced): show it now A plays
		if (current == a && !p.toastWhilePlaying) {
			p.toastWhilePlaying = YES;
			BFLog(@"live: %@: A plays now, its toast again", p.name);
			BFToastPairAgain(PairKey(p), p.pathA != nil, p.pathB != nil, p.tIn);
		}
		if (!p.bTrackSeen && AudioTrackID(b) != kCMPersistentTrackID_Invalid) {
			p.bTrackSeen = YES;
			float sweep;
			Apply(b, &sweep);
			p.lastSweep = sweep;
		}
		double tb = Sec(b.currentTime);
		BOOL bOpen = current == b && isfinite(tb) && tb > p.bLast + OPEN_BEATS * p.beatB + 0.3;
		if (bOpen && !Running(a)) {
			p.state = LiveDone;
			BFLog(@"live: done %@ (B at %.2fs)", p.name, tb);
			LiveSetMix(a, nil);
			Apply(b, NULL);
			continue;
		}
		// the incoming bass opening: the filter value follows B's clock
		if (current == b && isfinite(tb) && tb <= p.bLast + OPEN_BEATS * p.beatB + 0.2) {
			float sweep;
			AVAudioMix *mix = MixFor(b, tb, &sweep);
			if (isfinite(sweep) && fabsf(sweep - p.lastSweep) >= 0.01f) { LiveSetMix(b, mix); p.lastSweep = sweep; }
		}
	}
	@synchronized (Pairs()) {
		[Pairs() filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(BFLivePair *p, NSDictionary *bindings) {
			return p.state != LiveDone || (p.a && p.b && p.a == current);   // done pairs stay while their A plays (one fetch per pair)
		}]];
	}
}

@end
