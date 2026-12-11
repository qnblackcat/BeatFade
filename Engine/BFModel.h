// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>

// Where the separate package com.qn.beatfade.model installs the compiled Beat This! model
// (/Library/Application Support/BeatFade under the jailbreak root: /var/jb on rootless, jbroot on roothide).
// Tweak only: the path helper needs the iOS build (the Mac test CLI takes the model path as an argument).

// The compiled model, or nil when the model package is not installed.
NSURL *BFModelURL(void);

// The model version from the package's version file (e.g. "beatthis-final0-fp16-1"), or nil.
// Part of every cached analysis' key: an analysis made with another model is made again.
NSString *BFModelVersion(void);
