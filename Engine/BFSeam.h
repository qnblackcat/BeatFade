// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#include "core/bf_seam.h"

// Renders the seam of a planned transition from the two local files: decodes the outgoing song over the seam, builds
// the incoming track (AVFoundation spectral time-pitch for the stretched bars), and mixes with the C core.
// Returns seam->frames interleaved stereo float32 frames at 44.1 kHz, or nil. seam receives the layout.
NSData *BFRenderSeam(NSURL *outgoing, NSURL *incoming, const bf_plan *plan, const bf_song *a, const bf_song *b,
                      bf_seam *seam, double *peakReductionDB, NSError **error);
