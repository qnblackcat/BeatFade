// SPDX-License-Identifier: GPL-3.0-only
#import "BFExperiments.h"
#import "BFLog.h"
#include <MediaToolbox/MediaToolbox.h>
#include <math.h>
#import <objc/runtime.h>

void BFSetMix(AVPlayerItem *item, AVAudioMix *mix);   // Hooks/BFHooks.m: sets a mix without going through the setAudioMix hook

// AVFCore private API (iOS 17.1.1 headers): the per-item gain Music sets (Sound Check and the like); a new item starts at none
@interface AVPlayerItem (BFExpLoudness)
- (float)soundCheckVolumeNormalization;
- (void)setSoundCheckVolumeNormalization:(float)value;
- (float)volumeAdjustment;
- (void)setVolumeAdjustment:(float)value;
- (id)loudnessInfo;
- (void)setLoudnessInfo:(id)info;
@end
@interface AVPlayerItemTrack (BFExpLoudness)
- (id)loudnessInfo;
- (void)setLoudnessInfo:(id)info;
@end

static NSString *Seconds(CMTime t) { return CMTIME_IS_NUMERIC(t) ? [NSString stringWithFormat:@"%.3fs", CMTimeGetSeconds(t)] : @"(n/a)"; }

static NSString *MetadataString(NSArray<AVMetadataItem *> *metadata, AVMetadataIdentifier identifier) {
	return [AVMetadataItem metadataItemsFromArray:metadata filteredByIdentifier:identifier].firstObject.stringValue;
}

static NSString *AssetDescription(AVAsset *asset) {
	NSURL *url = [asset isKindOfClass:[AVURLAsset class]] ? ((AVURLAsset *)asset).URL : nil;
	// "artist - title" from the asset's metadata (Music has loaded it by the time the tests run); the file name of a download is a number and a
	// stream URL carries tokens in its query, so only scheme and extension are logged
	NSArray<AVMetadataItem *> *metadata = asset.commonMetadata;
	NSString *title = MetadataString(metadata, AVMetadataCommonIdentifierTitle);
	NSString *artist = MetadataString(metadata, AVMetadataCommonIdentifierArtist);
	return [NSString stringWithFormat:@"\"%@ - %@\" %@ %@ .%@ protected %d", artist ?: @"?", title ?: @"?", NSStringFromClass([asset class]), url.scheme ?: @"-",
		url.pathExtension ?: @"", asset.hasProtectedContent];
}

static NSString *ErrorDescription(NSError *error) {
	if (!error) return @"none";
	NSError *under = error.userInfo[NSUnderlyingErrorKey];
	return [NSString stringWithFormat:@"%@ %ld (%@)%@", error.domain, (long)error.code, error.localizedDescription,
		under ? [NSString stringWithFormat:@" <- %@ %ld", under.domain, (long)under.code] : @""];
}

// ---------------------------------------------------------------------------------------------------------------- X2

#define X2_START_AFTER_S 5.0
#define X2_RUN_S 10.0
#define X2_READY_TIMEOUT_S 8.0

typedef NS_ENUM(int, X2Phase) { X2Loading, X2Playing };

static AVPlayer *gX2Player;
static __weak AVPlayerItem *gX2Source;     // the Music item the running test copies
static __weak AVPlayerItem *gX2Tested;     // one test per Music item
static __weak AVPlayer *gX2Music;
static X2Phase gX2Phase;
static CFAbsoluteTime gX2Since, gX2LastLog;
static float gX2MusicVolume;
static double gX2LastTime;
static AVPlayerItemStatus gX2LastStatus = -1;
static AVPlayerTimeControlStatus gX2LastControl = -1;

BOOL BFX2IsOwnPlayer(AVPlayer *player) { return player && player == gX2Player; }

static void X2Stop(NSString *why) {
	AVPlayerItem *item = gX2Player.currentItem;
	BFLog(@"X2: stop (%@): item status %ld, error %@, at %@; Music volume back to %.2f", why, (long)item.status, ErrorDescription(item.error),
		Seconds(item.currentTime), gX2MusicVolume);
	AVPlayerItemErrorLog *errors = item.errorLog;
	for (AVPlayerItemErrorLogEvent *event in errors.events) BFLog(@"X2: error log: %@ %ld %@", event.errorDomain, (long)event.errorStatusCode, event.errorComment);
	[gX2Player pause];
	[gX2Player replaceCurrentItemWithPlayerItem:nil];
	gX2Player = nil;
	gX2Music.volume = gX2MusicVolume;
}

static void X2Start(AVPlayer *music, AVPlayerItem *source, NSDictionary *config) {
	BOOL fresh = [config[@"x2Mode"] isEqual:@"url"];
	AVAsset *asset = source.asset;
	if (fresh) {
		if (![asset isKindOfClass:[AVURLAsset class]]) { BFLog(@"X2: Music's asset is %@, not a URL asset: url mode impossible", NSStringFromClass([asset class])); return; }
		asset = [AVURLAsset URLAssetWithURL:((AVURLAsset *)asset).URL options:nil];
	}
	AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
	// x2Algorithm: Spectral (default), TimeDomain or Varispeed; at 0.94 Spectral was heard as distorted
	NSDictionary *algorithms = @{ @"TimeDomain": AVAudioTimePitchAlgorithmTimeDomain, @"Varispeed": AVAudioTimePitchAlgorithmVarispeed };
	item.audioTimePitchAlgorithm = algorithms[config[@"x2Algorithm"]] ?: AVAudioTimePitchAlgorithmSpectral;
	// Music's item is louder or softer than a bare one by the gain it was given: copy it, or the second player is off by that much
	item.soundCheckVolumeNormalization = source.soundCheckVolumeNormalization;
	item.volumeAdjustment = source.volumeAdjustment;
	item.loudnessInfo = source.loudnessInfo;
	BFLog(@"X2: gain copied from Music's item: soundCheck %.4f, volumeAdjustment %.4f, loudnessInfo %@, algorithm %@", source.soundCheckVolumeNormalization,
		source.volumeAdjustment, [[source.loudnessInfo description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] ?: @"none", item.audioTimePitchAlgorithm);
	gX2Player = [AVPlayer playerWithPlayerItem:item];
	gX2Player.automaticallyWaitsToMinimizeStalling = NO;
	gX2Source = source; gX2Music = music; gX2Phase = X2Loading; gX2Since = CFAbsoluteTimeGetCurrent();
	gX2LastStatus = -1; gX2LastControl = -1;
	BFLog(@"X2: start, %@ asset: %@ (Music's: %@, Music at %@)", fresh ? @"fresh" : @"Music's own", AssetDescription(asset), AssetDescription(source.asset),
		Seconds(source.currentTime));
}

void BFX2Tick(AVPlayer *music, NSDictionary *config) {
	if (!gX2Player) {
		if (![config[@"x2SecondPlayer"] boolValue]) return;
		AVPlayerItem *current = music.currentItem;
		if (!current || current == gX2Tested || music.rate == 0 || CMTimeGetSeconds(current.currentTime) < X2_START_AFTER_S) return;
		gX2Tested = current;
		X2Start(music, current, config);
		return;
	}
	AVPlayerItem *item = gX2Player.currentItem;
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (item.status != gX2LastStatus || gX2Player.timeControlStatus != gX2LastControl) {
		gX2LastStatus = item.status; gX2LastControl = gX2Player.timeControlStatus;
		BFLog(@"X2: item status %ld, control %ld (waiting: %@), error %@, tracks %lu, duration %@", (long)item.status, (long)gX2LastControl,
			gX2Player.reasonForWaitingToPlay ?: @"-", ErrorDescription(item.error), (unsigned long)item.tracks.count, Seconds(item.duration));
	}
	if (item.status == AVPlayerItemStatusFailed) { X2Stop(@"failed"); return; }
	// the second player stands in for Music: it stops the moment Music pauses or moves to another song
	if (music.rate == 0 || music.currentItem != gX2Source) { X2Stop(music.rate == 0 ? @"Music paused" : @"Music changed song"); return; }
	if (gX2Phase == X2Loading) {
		if (item.status != AVPlayerItemStatusReadyToPlay) {
			if (now - gX2Since > X2_READY_TIMEOUT_S) X2Stop(@"never ready");
			return;
		}
		AVPlayerItem *source = gX2Source;
		NSNumber *rateValue = config[@"x2Rate"];
		float rate = rateValue ? rateValue.floatValue : 0.94f;
		double at = source ? CMTimeGetSeconds(source.currentTime) : 0;
		// per-track loudness, once both items have their tracks
		NSArray<AVPlayerItemTrack *> *mine = item.tracks, *theirs = source.tracks;
		for (NSUInteger i = 0; i < MIN(mine.count, theirs.count); i++) {
			id info = theirs[i].loudnessInfo;
			if (info) mine[i].loudnessInfo = info;
			BFLog(@"X2: track %lu loudnessInfo %@", (unsigned long)i, info ? [[info description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] : @"none");
		}
		gX2MusicVolume = music.volume;
		music.volume = 0;
		[gX2Player seekToTime:CMTimeMakeWithSeconds(at, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {}];
		gX2Player.rate = rate;
		gX2Phase = X2Playing; gX2Since = now; gX2LastLog = now; gX2LastTime = at;
		BFLog(@"X2: ready; Music muted, second player from %.2fs at rate %.2f (listen: the same song at the same loudness)", at, rate);
		return;
	}
	if (now - gX2LastLog >= 1.0) {
		double t = CMTimeGetSeconds(item.currentTime);
		BFLog(@"X2: playing: rate %.2f, control %ld, at %.3fs (+%.3f in %.2fs), loaded %@", gX2Player.rate, (long)gX2Player.timeControlStatus, t,
			t - gX2LastTime, now - gX2LastLog, item.loadedTimeRanges.count ? Seconds(CMTimeRangeGetEnd(item.loadedTimeRanges.lastObject.CMTimeRangeValue)) : @"none");
		gX2LastTime = t; gX2LastLog = now;
	}
	if (now - gX2Since >= X2_RUN_S) X2Stop(@"done");
}

// ---------------------------------------------------------------------------------------------------------------- X3

#define X3_REPORT_S 2.0

typedef struct {
	char label[32];
	double rate, peak, sum;
	long frames, total, buffers;
	int channels, interleaved, supported;
} Probe;

static void ProbeReport(const Probe *p, double itemTime, BOOL first) {
	double rms = p->frames ? sqrt(p->sum / (double)(p->frames * p->channels)) : 0;
	NSString *label = @(p->label);
	double peak = p->peak;
	long buffers = p->buffers, total = p->total;
	// the audio thread must not block on the log file
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		BFLog(@"X3 tap %@: %@ at item time %.2fs: peak %.1f dBFS, rms %.1f dBFS (%ld buffers, %ld frames so far)", label, first ? @"first buffer" : @"level",
			itemTime, 20 * log10(fmax(peak, 1e-12)), 20 * log10(fmax(rms, 1e-12)), buffers, total);
	});
}

static void ProbeInit(MTAudioProcessingTapRef tap, void *clientInfo, void **storageOut) { *storageOut = clientInfo; }
static void ProbeFinalize(MTAudioProcessingTapRef tap) { free(MTAudioProcessingTapGetStorage(tap)); }
static void ProbeUnprepare(MTAudioProcessingTapRef tap) {}

static void ProbePrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *format) {
	Probe *p = MTAudioProcessingTapGetStorage(tap);
	p->rate = format->mSampleRate;
	p->channels = (int)format->mChannelsPerFrame;
	p->interleaved = !(format->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
	p->supported = format->mFormatID == kAudioFormatLinearPCM && (format->mFormatFlags & kAudioFormatFlagIsFloat) && format->mBitsPerChannel == 32;
	NSString *label = @(p->label);
	double rate = p->rate;
	int channels = p->channels, supported = p->supported;
	unsigned flags = (unsigned)format->mFormatFlags;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		BFLog(@"X3 tap %@: prepare, %.0f Hz, %d ch, flags 0x%x, float32 %d", label, rate, channels, flags, supported);
	});
}

// Pass-through: the audio is not changed, only measured.
static void ProbeProcess(MTAudioProcessingTapRef tap, CMItemCount frames, MTAudioProcessingTapFlags flags, AudioBufferList *buffers,
		CMItemCount *framesOut, MTAudioProcessingTapFlags *flagsOut) {
	Probe *p = MTAudioProcessingTapGetStorage(tap);
	CMTimeRange range;
	if (MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) != noErr || !*framesOut || !p->supported) return;
	for (UInt32 b = 0; b < buffers->mNumberBuffers; b++) {
		const float *x = buffers->mBuffers[b].mData;
		long n = buffers->mBuffers[b].mDataByteSize / sizeof(float);
		for (long i = 0; i < n; i++) { double v = fabs(x[i]); if (v > p->peak) p->peak = v; p->sum += v * v; }
	}
	BOOL first = p->total == 0;
	p->frames += *framesOut; p->total += *framesOut; p->buffers++;
	if (first || p->frames >= (long)(X3_REPORT_S * p->rate)) {
		ProbeReport(p, CMTimeGetSeconds(range.start), first);
		p->peak = 0; p->sum = 0; p->frames = 0;
	}
}

MTAudioProcessingTapRef BFX3CreateProbeTap(NSString *label) {
	Probe *p = calloc(1, sizeof(Probe));
	if (!p) return NULL;
	strlcpy(p->label, label.UTF8String ?: "?", sizeof(p->label));
	MTAudioProcessingTapCallbacks callbacks = { kMTAudioProcessingTapCallbacksVersion_0, p, ProbeInit, ProbeFinalize, ProbePrepare, ProbeUnprepare, ProbeProcess };
	MTAudioProcessingTapRef tap = NULL;
	OSStatus status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap);
	if (status != noErr || !tap) { BFLog(@"X3: tap creation failed (%d)", (int)status); free(p); return NULL; }
	return tap;
}

BOOL BFX3HoldsItem(AVPlayerItem *item) { return item && objc_getAssociatedObject(item, @selector(BFX3HoldsItem)) != nil; }

void BFX3AttachProbe(AVPlayerItem *item) {
	if (!item) return;
	int track = 0;
	for (AVPlayerItemTrack *t in item.tracks) if ([t.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) { track = t.assetTrack.trackID; break; }
	NSString *label = [NSString stringWithFormat:@"%p", item];
	MTAudioProcessingTapRef tap = BFX3CreateProbeTap(label);
	if (!tap) return;
	AVMutableAudioMixInputParameters *parameters = [AVMutableAudioMixInputParameters audioMixInputParameters];
	if (track) parameters.trackID = track;
	parameters.audioTapProcessor = tap;
	CFRelease(tap);
	AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
	mix.inputParameters = @[parameters];
	BFSetMix(item, mix);
	objc_setAssociatedObject(item, @selector(BFX3HoldsItem), @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	BFLog(@"X3: probe tap %@ attached to the item at %@, audio track %d, %@; no 'X3 tap ... prepare' line after this = the tap never runs",
		label, Seconds(item.currentTime), track, AssetDescription(item.asset));
}
