// SPDX-License-Identifier: GPL-3.0-only
#import <AVFoundation/AVFoundation.h>

// An MTAudioProcessingTap that hands the bass from one song to the other during a transition. Both sides run a steep
// (24 dB/octave) high-pass at `cutoffHz` on the song's own clock: the outgoing song is dry until `swapSeconds` and
// high-passed after it, the incoming song the other way round, so the two kicks never play together. `swapSeconds` is
// in the item's own time. Returns NULL when the tap cannot be created.
MTAudioProcessingTapRef BFCreateBassSwapTap(double swapSeconds, BOOL outgoing, double cutoffHz);
