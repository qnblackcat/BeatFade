// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#include "core/bf_song.h"

// Apple's own analysis of catalog songs (the `audio-analysis` relationship of amp-api.music.apple.com, RESEARCH.md
// section 15): beats, bars and a 0.5 s loudness curve. Requests are made as Music: a copy of Music's own catalog request
// (same host and headers) with another path. Headers and tokens are never logged or stored.
//
// Records are cached per song id in Music's Library/Application Support/BeatFade/catalog/<id>.plist, with only the fields
// used. A song Apple has no beats for is cached too (so it is not asked for again).
@interface BFCatalog : NSObject

+ (instancetype)shared;

// Music's own request to the catalog (any thread): the seed for ours. The first one also starts a prefetch of every
// catalog song in the library that has no record yet.
- (void)seenRequest:(NSURLRequest *)request storefront:(NSString *)storefront;

// The cached record of a song, or nil when it was never fetched (any thread).
- (NSDictionary *)recordFor:(NSString *)songID;

// Fetches the songs without a record (as soon as a seed is known), then calls `done` on the main queue. Songs already
// cached call it at once.
- (void)fetch:(NSArray<NSString *> *)songIDs done:(void (^)(void))done;

// Settings → Rescan: deletes every record, then fetches the library again (at once if Music already made a catalog
// request, else after its first one).
- (void)rescan;
// The engine's count of local files (BFEngine onLibraryProgress), for the status. Any thread.
- (void)setLocalTotal:(NSUInteger)total analysed:(NSUInteger)analysed failed:(NSUInteger)failed pending:(NSUInteger)pending;

// Settings → Update: fetches only the library songs (and songs of the library's playlists) without a record, or with
// one from before records kept the vocal spans.
- (void)update;

@end

// The planner's view of a record: beats, bars as downbeats, and the loudness curve as an energy envelope (bf_song.h).
// Returns NO (and leaves `song` empty) when the record has no usable beats. Free with bf_song_free.
BOOL BFCatalogSong(NSDictionary *record, bf_song *song);

// "artist - title" of a record, for the log
NSString *BFCatalogName(NSDictionary *record);
