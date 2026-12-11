// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#import "BFLog.h"
#include <roothide.h>

// Experiment E1 (RESEARCH.md): does Apple's catalog API return audio-analysis data to an iOS 17 client? Replays the request
// Music itself just made (same host and headers, in this process) with the parameters iOS 26 uses, and logs what comes back.
// Headers and tokens are never logged; only the shape of the response is.

static NSString *Shape(id value, int depth) {
	if ([value isKindOfClass:[NSDictionary class]]) {
		if (depth <= 0) return [NSString stringWithFormat:@"{%lu keys}", (unsigned long)[value count]];
		NSMutableArray *parts = [NSMutableArray array];
		for (NSString *key in [[value allKeys] sortedArrayUsingSelector:@selector(compare:)]) [parts addObject:[NSString stringWithFormat:@"%@:%@", key, Shape(value[key], depth - 1)]];
		return [NSString stringWithFormat:@"{%@}", [parts componentsJoinedByString:@", "]];
	}
	if ([value isKindOfClass:[NSArray class]]) return [NSString stringWithFormat:@"[%lu]%@", (unsigned long)[value count], [value count] ? Shape([value firstObject], depth - 1) : @""];
	if ([value isKindOfClass:[NSString class]]) return [NSString stringWithFormat:@"\"%@\"", [(NSString *)value length] > 40 ? [[value substringToIndex:40] stringByAppendingString:@"…"] : value];
	return [NSString stringWithFormat:@"%@", value];
}

static NSURLRequest *Make(NSURLRequest *seed, NSString *path, NSString *query) {
	NSURLComponents *components = [NSURLComponents componentsWithURL:seed.URL resolvingAgainstBaseURL:NO];
	components.path = path;
	components.percentEncodedQuery = query;
	NSMutableURLRequest *request = [seed mutableCopy];
	request.URL = components.URL;
	request.HTTPMethod = @"GET";
	request.HTTPBody = nil;
	[request setValue:nil forHTTPHeaderField:@"Content-Length"];
	return request;
}

static void Fetch(NSURLRequest *request, NSString *label, void (^done)(id json)) {
	NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		NSInteger status = [(NSHTTPURLResponse *)response statusCode];
		id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
		BFLog(@"E1 %@: HTTP %ld, %lu bytes, error %@", label, (long)status, (unsigned long)data.length, error.localizedDescription ?: @"none");
		if (done) done(json);
	}];
	[task resume];
}

// Fetches and summarises the analysis of one catalog song (once per song id and process).
void BFE1Song(NSURLRequest *seed, NSString *storefront, NSString *songID) {
	static NSMutableSet *done;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ done = [NSMutableSet set]; });
	@synchronized (done) { if ([done containsObject:songID]) return; [done addObject:songID]; }
	NSString *path = [NSString stringWithFormat:@"/v1/catalog/%@/songs/%@", storefront, songID];
	Fetch(Make(seed, path, @"include=audio-analysis,flexml-analysis&extend%5Baudio-analysis%5D=fades,loudnessCurve"), [NSString stringWithFormat:@"song %@", songID], ^(id r) {
		NSDictionary *song = [r[@"data"] firstObject];
		NSDictionary *attributes = song[@"attributes"], *rel = song[@"relationships"];
		NSDictionary *a = [rel[@"audio-analysis"][@"data"] firstObject][@"attributes"], *f = [rel[@"flexml-analysis"][@"data"] firstObject][@"attributes"];
		BFLog(@"E1 song %@ (%@ - %@, %@ ms): audio-analysis %@, flexml-analysis %@", songID, attributes[@"artistName"], attributes[@"name"], attributes[@"durationInMillis"], a ? @"PRESENT" : @"absent", f ? @"PRESENT" : @"absent");
		if (!a) { BFLog(@"E1 song %@: relationships %@", songID, Shape(rel, 2)); return; }
		BFLog(@"E1 song %@: bpm %@, %lu beats, %lu bars, %lu vocal spans, fades %@, entry %@, exit %@", songID, a[@"bpm"][@"main"], (unsigned long)[a[@"beats"][@"beatsInMilliseconds"] count],
			(unsigned long)[a[@"beats"][@"barsInMilliseconds"] count], (unsigned long)[a[@"vocalActivity"] count], Shape(a[@"fades"], 3), Shape(f[@"entryPoints"], 3), Shape(f[@"exitPoints"], 3));
		NSData *raw = [NSJSONSerialization dataWithJSONObject:r options:NSJSONWritingPrettyPrinted error:nil];
		[raw writeToFile:jbroot([NSString stringWithFormat:@"/var/mobile/Library/Caches/BeatFade/e1_%@.json", songID]) atomically:YES];
	});
}

// X1: the analysis of many catalog songs by id (config key e1Songs), 100 per request; each response is saved whole to
// e1_batch_<n>.json for the Mac (tests/compare_apple_beats.py), and how many songs have beats is logged.
void BFE1Songs(NSURLRequest *seed, NSString *storefront, NSArray<NSString *> *ids) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		for (NSUInteger start = 0, batch = 0; start < ids.count; start += 100, batch++) {
			NSArray *chunk = [ids subarrayWithRange:NSMakeRange(start, MIN(100, ids.count - start))];
			NSString *query = [NSString stringWithFormat:@"ids=%@&include=audio-analysis,flexml-analysis&extend%%5Baudio-analysis%%5D=fades,loudnessCurve", [chunk componentsJoinedByString:@","]];
			NSUInteger n = batch;
			Fetch(Make(seed, [NSString stringWithFormat:@"/v1/catalog/%@/songs", storefront], query), [NSString stringWithFormat:@"batch %lu", (unsigned long)n], ^(id r) {
				NSUInteger songs = 0, analysed = 0, withBeats = 0;
				for (NSDictionary *song in r[@"data"]) {
					songs++;
					NSDictionary *a = [song[@"relationships"][@"audio-analysis"][@"data"] firstObject][@"attributes"];
					if (a) analysed++;
					if ([a[@"beats"][@"beatsInMilliseconds"] count]) withBeats++;
				}
				BFLog(@"E1 batch %lu: %lu ids asked, %lu songs back, %lu with audio-analysis, %lu with beats", (unsigned long)n, (unsigned long)chunk.count,
					(unsigned long)songs, (unsigned long)analysed, (unsigned long)withBeats);
				NSData *raw = r ? [NSJSONSerialization dataWithJSONObject:r options:0 error:nil] : nil;
				[raw writeToFile:jbroot([NSString stringWithFormat:@"/var/mobile/Library/Caches/BeatFade/e1_batch_%lu.json", (unsigned long)n]) atomically:YES];
			});
		}
	});
}

// X1: look a song up by search term (config key e1Search, one string or a list) and fetch the analysis of the first hit.
// Each term once per process.
void BFE1Search(NSURLRequest *seed, NSString *storefront, NSString *term) {
	static NSMutableSet *done;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ done = [NSMutableSet set]; });
	@synchronized (done) { if ([done containsObject:term]) return; [done addObject:term]; }
	{
		NSString *encoded = [term stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
		Fetch(Make(seed, [NSString stringWithFormat:@"/v1/catalog/%@/search", storefront], [NSString stringWithFormat:@"term=%@&types=songs&limit=3", encoded]), @"search", ^(id json) {
			for (NSDictionary *song in json[@"results"][@"songs"][@"data"]) BFLog(@"E1 search \"%@\" hit: %@ - %@ (%@, %@ ms)", term, song[@"attributes"][@"artistName"], song[@"attributes"][@"name"], song[@"id"], song[@"attributes"][@"durationInMillis"]);
			NSString *songID = [json[@"results"][@"songs"][@"data"] firstObject][@"id"];
			if (songID) BFE1Song(seed, storefront, songID);
			else BFLog(@"E1 search \"%@\": no song found", term);
		});
	}
}
