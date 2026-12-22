// SPDX-License-Identifier: GPL-3.0-only
// Shared by the hook files (Hooks/*.x): private API declarations, the experiment config, log descriptions, the sweep
// filter helpers and the player Music plays through. Each hook file is one %group, initialised from Tweak.x's %ctor.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

// Private members seen in the iOS 17.1.1 class dumps (AVFCore, MediaPlaybackCore).
@interface AVQueuePlayer (BFPrivate)
@property (nonatomic) BOOL supportsAdvanceTimeForOverlappedPlayback;
@end

@interface AVPlayerItem (BFPrivate)
@property (nonatomic) CMTime advanceTimeForOverlappedPlayback;
@property (nonatomic, readonly) CMTime maximumTimePlayedToDuringOverlappedPlayback;
- (id)contentItemID; // category from MediaPlaybackCore
@end

@interface AVAudioMixInputParameters (BFPrivate)
- (id)effectParameters; // AVAudioMixSweepFilterEffectParameters on iOS 16 and 17
- (void)setEffectParameters:(id)parameters;
@end

@interface MPCAudioAssetTypeSelection : NSObject
@property (nonatomic) long long type;
@property (copy, nonatomic) NSString *explanation;
@property (copy, nonatomic) NSDictionary *justification;
@end

@interface NSObject (BFGenericAVItem)
- (long long)loadedAudioAssetType;   // MPCModelGenericAVItem
@end

@interface MPCCrossFadeParameters : NSObject
- (id)initWithDuration:(double)duration;
@end

// The private effect class is not in the SDK: find it by name and call its factory through this declaration.
@interface NSObject (BFSweepFactory)
+ (id)sweepFilterEffectParametersWithMinimumCutOffFrequency:(unsigned int)minimum maximumCutOffFrequency:(unsigned int)maximum bypassThreshold:(float)threshold sweepValue:(float)value;
@end

// Experiment switches, read from a plist on every use so they can change without a rebuild:
//   crossfadeSeconds (number)  replaces the duration Music asks for in MPCCrossFadeParameters
//   sweepTest (number)         attaches AVAudioMixSweepFilterEffectParameters with this sweepValue to every audio mix
//   sweepRampSeconds (number)  animates the sweep value 0 -> 1 -> 0 on the current item, this many seconds per leg
//   live (bool, default YES)   live transitions of Apple Music songs on Apple's beats (Live/BFLive.h)
//   liveSweepCut / liveSweepOpen (numbers 0...1)  sweep filter values that cut the incoming bass / leave it alone;
//                              the bass-cut on the incoming song is off unless both are set
//   liveHLSGain (bool, default YES)  volume curve of HLS items (.movpkg) through the item's gain; NO: audio mix only (test)
//   localMix                   no effect: Local -> Local transitions are commented out (Engine/BFEngine.m, Hooks/Tweak.x)
//   e1, e1Search, e1Songs, tapTest, x2*, x3*  experiments (Experiments/)
// An absent key or file means "do nothing". Path: jbroot /var/mobile/Library/Caches/BeatFade/config.plist
NSDictionary *BFConfig(void);
BOOL BFFlag(NSString *key, BOOL fallback);

// Log descriptions
NSString *BFTimeDescription(CMTime time);
NSString *BFItemDescription(AVPlayerItem *item);
NSString *BFEffectDescription(id effect);
NSString *BFMixDescription(AVAudioMix *mix);

// The item's real audio track id (0 when not known yet): the sweep filter does nothing on Music's trackID 0
int BFRealTrackID(AVPlayerItem *item);
// A copy of the mix (or a fresh one) with the sweep filter on every input
AVAudioMix *BFMixWithSweep(AVAudioMix *mix, float value, BOOL log, AVPlayerItem *item);
// Config sweepTest applied to one of Music's mixes
AVAudioMix *BFMixWithSweepTest(AVAudioMix *mix, AVPlayerItem *item);
// Config sweepRampSeconds, every 100 ms
void BFRampTick(void);

// YES while this tweak sets a mix itself (the setAudioMix hook lets those through)
BOOL BFApplyingMix(void);
// The queue player Music plays through (BFMusicPlayer() reads it)
void BFSetMusicPlayer(AVPlayer *player);

// One per hook file
void BFInitPlayerHooks(void);
void BFInitCrossfadeHooks(void);
void BFInitCatalogHooks(void);
void BFInitProbeHooks(void);
