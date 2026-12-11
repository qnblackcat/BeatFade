// SPDX-License-Identifier: GPL-3.0-only
#import "BFModel.h"
#include <roothide.h>

static NSString *ModelDir(void) {
	return jbroot(@"/Library/Application Support/BeatFade");
}

NSURL *BFModelURL(void) {
	NSString *path = [ModelDir() stringByAppendingPathComponent:@"BeatThisFinal0.mlmodelc"];
	BOOL dir = NO;
	if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&dir] || !dir) return nil;
	return [NSURL fileURLWithPath:path isDirectory:YES];
}

NSString *BFModelVersion(void) {
	NSString *s = [NSString stringWithContentsOfFile:[ModelDir() stringByAppendingPathComponent:@"version"]
	                                        encoding:NSUTF8StringEncoding error:nil];
	s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	return s.length ? s : nil;
}
