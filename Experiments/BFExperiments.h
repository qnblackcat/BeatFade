// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>

// Apple Music (FairPlay) experiments, RESEARCH.md section 15. All off unless config.plist (Hooks/BFHooks.h BFConfig) has the key.
//   X2  x2SecondPlayer = YES   a second AVPlayer plays Music's current protected song at x2Rate (default 0.94) for 10 s
//                              while Music's player is muted; x2Mode "asset" (default: Music's own AVURLAsset, keys
//                              included) or "url" (a fresh AVURLAsset from the same URL, no keys attached)
//   X3  x3AssetType = n        Music's asset type selector returns type n (1 = what Vocal Attenuation forces: not HLS)
//       x3Tap = YES            a pass-through tap on Music's current song logs the level of what it receives, so a
//                              silent (still encrypted or blocked) stream shows up as -inf dB

#ifdef __cplusplus
extern "C" {
#endif

BOOL BFX2IsOwnPlayer(AVPlayer *player);
void BFX2Tick(AVPlayer *music, NSDictionary *config);           // main thread, about every 100 ms

MTAudioProcessingTapRef BFX3CreateProbeTap(NSString *label);   // NULL on failure; release with CFRelease
void BFX3AttachProbe(AVPlayerItem *item);                       // replaces the item's mix (main thread)
BOOL BFX3HoldsItem(AVPlayerItem *item);                         // a probe is on it: Music's later mixes must not remove it

#ifdef __cplusplus
}
#endif
