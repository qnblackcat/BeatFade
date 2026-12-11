// SPDX-License-Identifier: GPL-3.0-only
#import "BFCatalog.h"
#import "BFLog.h"
#import "BFToast.h"
#import <MediaPlayer/MediaPlayer.h>
#include <notify.h>
#include "core/bf_mel.h"
#include <math.h>

#define BATCH 100                 // ids per request (the catalog's limit for ?ids=)
#define LOUDNESS_STEP 0.5         // seconds per loudnessCurve value
#define RECORD_VERSION 2          // 2: the record keeps the sung spans ("vocals")
#define NO_DATA_DB -60.0          // level where the loudness curve has no value

@implementation BFCatalog {
	dispatch_queue_t _q;          // serialises everything below
	NSURLRequest *_seed;
	NSString *_storefront;
	NSMutableDictionary<NSString *, NSDictionary *> *_records;
	NSMutableSet<NSString *> *_inFlight;
	NSMutableArray<NSDictionary *> *_waiting;   // { ids: NSSet, done: block } until their records exist
	BOOL _prefetched;
	NSOrderedSet<NSString *> *_library;         // catalog ids of the library, from the last scan
	NSDate *_lastScan;
	NSString *_lastError;
	BOOL _scanning;
	BOOL _announce;                             // the scan was asked for in Settings: shows its progress as a toast
	NSDictionary *_local;                        // the engine's counts, BF_STATUS_LOCAL* keys
}

+ (instancetype)shared {
	static BFCatalog *catalog;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ catalog = [BFCatalog new]; });
	return catalog;
}

- (instancetype)init {
	if ((self = [super init])) {
		_q = dispatch_queue_create("com.qn.beatfade.catalog", DISPATCH_QUEUE_SERIAL);
		_records = [NSMutableDictionary dictionary];
		_inFlight = [NSMutableSet set];
		_waiting = [NSMutableArray array];
		_lastScan = [NSDictionary dictionaryWithContentsOfFile:BFLibraryStatusPath()][BF_STATUS_LAST_SCAN];
	}
	return self;
}

static NSString *Dir(void) {
	static NSString *dir;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
		dir = [base stringByAppendingPathComponent:@"BeatFade/catalog"];
		[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
	});
	return dir;
}

static NSString *PathFor(NSString *songID) { return [Dir() stringByAppendingPathComponent:[songID stringByAppendingPathExtension:@"plist"]]; }

// Apple's vocalActivity spans ({strength, startInMilliseconds, endInMilliseconds}; strength very-low, low, medium, high,
// very-high) -> the sung ones, medium or stronger, as start, end pairs in ms; spans under 0.3 s apart are joined.
static NSArray<NSNumber *> *SungSpans(NSArray *spans) {
	NSMutableArray<NSNumber *> *out = [NSMutableArray array];
	NSSet *sung = [NSSet setWithObjects:@"medium", @"high", @"very-high", nil];
	for (NSDictionary *v in spans) {
		if (![v isKindOfClass:[NSDictionary class]] || ![sung containsObject:v[@"strength"]]) continue;
		double s = [v[@"startInMilliseconds"] doubleValue], e = [v[@"endInMilliseconds"] doubleValue];
		if (!(e > s)) continue;
		if (out.count && s - out.lastObject.doubleValue < 300 && s >= out[out.count - 2].doubleValue) {
			if (e > out.lastObject.doubleValue) out[out.count - 1] = @(e);
		} else {
			[out addObject:@(s)]; [out addObject:@(e)];
		}
	}
	return out;
}

// On _q: a record fetched before it kept the vocal spans; Update fetches it again.
- (BOOL)stale:(NSDictionary *)r {
	return r && ![r[@"missing"] boolValue] && [r[@"v"] intValue] < RECORD_VERSION;
}

// On _q.
- (NSDictionary *)cached:(NSString *)songID {
	NSDictionary *r = _records[songID];
	if (!r && (r = [NSDictionary dictionaryWithContentsOfFile:PathFor(songID)])) _records[songID] = r;
	return r;
}

- (NSDictionary *)recordFor:(NSString *)songID {
	if (!songID.length) return nil;
	__block NSDictionary *r;
	dispatch_sync(_q, ^{ r = [self cached:songID]; });
	return r;
}

#pragma mark Requests

- (void)seenRequest:(NSURLRequest *)request storefront:(NSString *)storefront {
	dispatch_async(_q, ^{
		BOOL first = !self->_seed;
		self->_seed = request; self->_storefront = storefront;
		if (first) BFLog(@"catalog: seed request seen (storefront %@)", storefront);
		[self requestMissing];
		if (!self->_prefetched) { self->_prefetched = YES; [self prefetchLibrary]; }
	});
}

- (void)fetch:(NSArray<NSString *> *)songIDs done:(void (^)(void))done {
	dispatch_async(_q, ^{
		NSMutableSet<NSString *> *missing = [NSMutableSet set];
		for (NSString *songID in songIDs) if (songID.length && ![self cached:songID]) [missing addObject:songID];
		if (!missing.count) { if (done) dispatch_async(dispatch_get_main_queue(), done); return; }
		[self->_waiting addObject:@{ @"ids": missing, @"done": (id)(done ?: ^{}) }];
		if (!self->_seed) BFLog(@"catalog: %lu song(s) wanted, waiting for Music to make a catalog request", (unsigned long)missing.count);
		[self requestMissing];
	});
}

// On _q: requests every wanted id that has no record and is not being fetched.
- (void)requestMissing {
	if (!_seed) return;
	NSMutableOrderedSet<NSString *> *ids = [NSMutableOrderedSet orderedSet];
	for (NSDictionary *w in _waiting)
		for (NSString *songID in w[@"ids"]) if (![self cached:songID] && ![_inFlight containsObject:songID]) [ids addObject:songID];
	[self request:ids.array];
}

// On _q.
- (void)request:(NSArray<NSString *> *)ids {
	for (NSUInteger start = 0; start < ids.count; start += BATCH) {
		NSArray<NSString *> *chunk = [ids subarrayWithRange:NSMakeRange(start, MIN(BATCH, ids.count - start))];
		[_inFlight addObjectsFromArray:chunk];
		NSURLComponents *components = [NSURLComponents componentsWithURL:_seed.URL resolvingAgainstBaseURL:NO];
		components.path = [NSString stringWithFormat:@"/v1/catalog/%@/songs", _storefront];
		components.percentEncodedQuery = [NSString stringWithFormat:@"ids=%@&include=audio-analysis&extend%%5Baudio-analysis%%5D=loudnessCurve",
			[chunk componentsJoinedByString:@","]];
		NSMutableURLRequest *request = [_seed mutableCopy];
		request.URL = components.URL;
		request.HTTPMethod = @"GET";
		request.HTTPBody = nil;
		[request setValue:nil forHTTPHeaderField:@"Content-Length"];
		CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
		[[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
			NSInteger status = [(NSHTTPURLResponse *)response statusCode];
			id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
			dispatch_async(self->_q, ^{ [self received:json status:status error:error asked:chunk seconds:CFAbsoluteTimeGetCurrent() - t]; });
		}] resume];
	}
}

// On _q.
- (void)received:(id)json status:(NSInteger)status error:(NSError *)error asked:(NSArray<NSString *> *)asked seconds:(double)seconds {
	for (NSString *songID in asked) [_inFlight removeObject:songID];
	if (status != 200 || ![json isKindOfClass:[NSDictionary class]]) {
		// not cached: asked again with the next seed
		BFLog(@"catalog: request for %lu song(s) failed: HTTP %ld, %@", (unsigned long)asked.count, (long)status, error.localizedDescription ?: @"no JSON");
		_lastError = error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status];
		[self writeStatus];
		return;
	}
	NSUInteger withBeats = 0;
	NSMutableSet<NSString *> *answered = [NSMutableSet set];
	for (NSDictionary *song in json[@"data"]) {
		NSString *songID = [song[@"id"] description];
		if (!songID) continue;
		NSDictionary *attributes = song[@"attributes"];
		NSDictionary *a = [song[@"relationships"][@"audio-analysis"][@"data"] firstObject][@"attributes"];
		NSMutableDictionary *r = [NSMutableDictionary dictionary];
		r[@"name"] = attributes[@"name"] ?: @"?";
		r[@"artist"] = attributes[@"artistName"] ?: @"?";
		r[@"durationMs"] = attributes[@"durationInMillis"] ?: @0;
		NSArray *beats = a[@"beats"][@"beatsInMilliseconds"], *bars = a[@"beats"][@"barsInMilliseconds"];
		if (beats.count && bars.count) { r[@"beats"] = beats; r[@"bars"] = bars; withBeats++; }
		NSArray *loudness = a[@"loudnessCurve"][@"value"];
		if ([loudness isKindOfClass:[NSArray class]]) r[@"loudness"] = loudness;
		NSArray *vocal = a[@"vocalActivity"];
		if ([vocal isKindOfClass:[NSArray class]]) r[@"vocals"] = SungSpans(vocal);
		r[@"v"] = @RECORD_VERSION;
		_records[songID] = r;
		[r writeToFile:PathFor(songID) atomically:YES];
		[answered addObject:songID];
	}
	// ids the catalog did not return (gone, or answered under another id): cached as "nothing" so they are not asked again
	for (NSString *songID in asked) {
		if ([answered containsObject:songID]) continue;
		NSDictionary *r = @{ @"name": @"?", @"artist": @"?", @"missing": @YES };
		_records[songID] = r;
		[r writeToFile:PathFor(songID) atomically:YES];
	}
	BFLog(@"catalog: %lu song(s) asked, %lu returned, %lu with beats (%.2fs)", (unsigned long)asked.count, (unsigned long)answered.count,
		(unsigned long)withBeats, seconds);
	NSMutableArray *ready = [NSMutableArray array];
	for (NSDictionary *w in _waiting) {
		BOOL all = YES;
		for (NSString *songID in w[@"ids"]) if (![self cached:songID]) { all = NO; break; }
		if (all) [ready addObject:w];
	}
	[_waiting removeObjectsInArray:ready];
	for (NSDictionary *w in ready) dispatch_async(dispatch_get_main_queue(), w[@"done"]);
	[self writeStatus];
}

// On _q: the library status for Settings (BFPrefs.h), then BF_NOTIFY_STATUS.
- (void)writeStatus {
	NSMutableDictionary *status = [NSMutableDictionary dictionary];
	if (_lastScan) status[BF_STATUS_LAST_SCAN] = _lastScan;
	if (_local) [status addEntriesFromDictionary:_local];
	if (!_library) {
		status[BF_STATUS_STATE] = BF_STATE_WAITING;
	} else {
		NSUInteger withBeats = 0, noBeats = 0, notFetched = 0, fetching = 0;
		for (NSString *songID in _library) {
			NSDictionary *r = [self cached:songID];
			if (!r) { notFetched++; if ([_inFlight containsObject:songID]) fetching++; }
			else if ([r[@"beats"] count] && [r[@"bars"] count]) withBeats++;
			else noBeats++;
		}
		if (_announce && _library.count) {   // a scan asked for in Settings: a toast with its percentage
			NSUInteger done = _library.count - notFetched;
			NSUInteger percent = done * 100 / _library.count;
			if (_scanning && fetching) BFToastProgress(@"BeatFade · Scanning library", [NSString stringWithFormat:@"%lu%% · %lu of %lu", (unsigned long)percent, (unsigned long)done, (unsigned long)_library.count]);
		}
		if (_scanning && !fetching) {   // this scan is over (what failed is fetched again with the next seed)
			_scanning = NO;
			_lastScan = [NSDate date];
			status[BF_STATUS_LAST_SCAN] = _lastScan;
			if (!notFetched) _lastError = nil;
			if (_announce) {
				_announce = NO;
				BFToastProgressDone(notFetched ? @"BeatFade · Scan incomplete" : @"BeatFade · Scan finished",
					[NSString stringWithFormat:@"%lu song(s)%@", (unsigned long)_library.count, notFetched ? [NSString stringWithFormat:@", %lu not fetched", (unsigned long)notFetched] : @""]);
			}
			BFLog(@"catalog: scan finished: %lu song(s), %lu with beats, %lu without, %lu not fetched", (unsigned long)_library.count,
				(unsigned long)withBeats, (unsigned long)noBeats, (unsigned long)notFetched);
		}
		status[BF_STATUS_STATE] = _scanning ? BF_STATE_SCANNING : BF_STATE_DONE;
		status[BF_STATUS_LIBRARY] = @(_library.count);
		status[BF_STATUS_WITH_BEATS] = @(withBeats);
		status[BF_STATUS_NO_BEATS] = @(noBeats);
		status[BF_STATUS_NOT_FETCHED] = @(notFetched);
	}
	if (_lastError) status[BF_STATUS_ERROR] = _lastError;
	[status writeToFile:BFLibraryStatusPath() atomically:YES];
	notify_post(BF_NOTIFY_STATUS);
}

- (void)rescan {
	dispatch_async(_q, ^{
		[self->_records removeAllObjects];
		NSFileManager *manager = [NSFileManager defaultManager];
		NSUInteger n = 0;
		for (NSString *name in [manager contentsOfDirectoryAtPath:Dir() error:NULL])
			if ([name.pathExtension isEqualToString:@"plist"] && [manager removeItemAtPath:[Dir() stringByAppendingPathComponent:name] error:NULL]) n++;
		BFLog(@"catalog: rescan: %lu record(s) deleted%@", (unsigned long)n, self->_seed ? @"" : @", the library is fetched after Music's first catalog request");
		self->_prefetched = self->_seed != nil;
		self->_announce = YES;
		if (self->_seed) [self prefetchLibrary];
		else { self->_library = nil; [self writeStatus]; }
	});
}

- (void)setLocalTotal:(NSUInteger)total analysed:(NSUInteger)analysed failed:(NSUInteger)failed pending:(NSUInteger)pending {
	dispatch_async(_q, ^{
		self->_local = @{ BF_STATUS_LOCAL_TOTAL: @(total), BF_STATUS_LOCAL: @(analysed), BF_STATUS_LOCAL_FAILED: @(failed), BF_STATUS_LOCAL_PENDING: @(pending) };
		[self writeStatus];
	});
}

- (void)update {
	dispatch_async(_q, ^{
		BFLog(@"catalog: update%@", self->_seed ? @"" : @": after Music's first catalog request");
		self->_prefetched = self->_seed != nil;
		self->_announce = YES;
		if (self->_seed) [self prefetchLibrary];
	});
}

// On _q: every catalog song in the library without a record, so most transitions find their data on disk.
- (void)prefetchLibrary {
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		NSMutableOrderedSet<NSString *> *ids = [NSMutableOrderedSet orderedSet];
		void (^add)(MPMediaItem *) = ^(MPMediaItem *item) {
			NSString *songID = item.playbackStoreID;
			if (songID.length && ![songID isEqualToString:@"0"]) [ids addObject:songID];
		};
		for (MPMediaItem *item in [MPMediaQuery songsQuery].items) add(item);
		NSUInteger songs = ids.count, playlists = 0;
		// an Apple Music playlist added to the library brings its songs only as the playlist's (unless Settings → Music →
		// Add Playlist Songs is on): not in the songs query, so they are read from every playlist too
		for (MPMediaItemCollection *playlist in [MPMediaQuery playlistsQuery].collections) {
			playlists++;
			for (MPMediaItem *item in playlist.items) add(item);
		}
		BFLog(@"catalog: %lu library song(s), %lu more from %lu playlist(s)", (unsigned long)songs, (unsigned long)(ids.count - songs), (unsigned long)playlists);
		dispatch_async(self->_q, ^{
			NSMutableArray<NSString *> *todo = [NSMutableArray array];
			NSUInteger stale = 0;
			for (NSString *songID in ids) {
				if ([self->_inFlight containsObject:songID]) continue;
				NSDictionary *r = [self cached:songID];
				if (!r || [self stale:r]) [todo addObject:songID];
				if (r && [self stale:r]) stale++;
			}
			BFLog(@"catalog: library has %lu catalog song(s), %lu without a record, %lu with an old one (no vocal spans)", (unsigned long)ids.count,
				(unsigned long)(todo.count - stale), (unsigned long)stale);
			self->_library = ids;
			self->_scanning = YES;   // finished (and dated) by writeStatus once nothing is in flight
			[self request:todo];
			[self writeStatus];
		});
	});
}

@end

#pragma mark - Records

static double *Seconds(NSArray *ms, size_t *n) {
	*n = 0;
	if (![ms isKindOfClass:[NSArray class]] || !ms.count) return NULL;
	double *t = malloc(sizeof(double) * ms.count);
	double last = -1;
	for (NSNumber *v in ms) {
		double s = v.doubleValue / 1000.0;
		if (s > last) { t[(*n)++] = s; last = s; }   // ascending, no duplicates
	}
	return t;
}

BOOL BFCatalogSong(NSDictionary *r, bf_song *s) {
	memset(s, 0, sizeof(*s));
	if (!r || [r[@"missing"] boolValue]) return NO;
	s->duration = [r[@"durationMs"] doubleValue] / 1000.0;
	s->beats = Seconds(r[@"beats"], &s->nbeats);
	s->downbeats = Seconds(r[@"bars"], &s->ndownbeats);
	if (s->duration <= 0 || s->nbeats < 8 || s->ndownbeats < 4) { bf_song_free(s); return NO; }
	// loudness curve (dB per 0.5 s) -> mean square per 20 ms frame: only differences in dB matter to the planner
	NSArray *loudness = r[@"loudness"];
	size_t n = (size_t)ceil(s->duration * BF_FPS);
	s->energy = malloc(sizeof(float) * (n + 1));
	s->nenergy = n;
	for (size_t i = 0; i < n; i++) {
		size_t k = (size_t)((double)i / BF_FPS / LOUDNESS_STEP);
		double db = k < loudness.count ? [loudness[k] doubleValue] : NO_DATA_DB;
		s->energy[i] = (float)pow(10.0, db / 10.0);
	}
	s->head_end = s->duration;   // Apple's beats cover the whole song
	s->tail_start = 0;
	NSArray *vocals = r[@"vocals"];
	if ([vocals isKindOfClass:[NSArray class]]) {
		s->vocals_known = 1;
		s->nvocals = vocals.count / 2;
		s->vocals = malloc(sizeof(double) * 2 * s->nvocals + 1);
		for (size_t i = 0; i < 2 * s->nvocals; i++) s->vocals[i] = [vocals[i] doubleValue] / 1000.0;
	}
	return YES;
}

NSString *BFCatalogName(NSDictionary *r) {
	return r ? [NSString stringWithFormat:@"%@ - %@", r[@"artist"], r[@"name"]] : @"?";
}
