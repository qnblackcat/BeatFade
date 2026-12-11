// SPDX-License-Identifier: GPL-3.0-only
// Apple Music catalog requests (Live/BFCatalog, and the E1/X1 experiments). Music's own request to
// amp-api.music.apple.com is the seed: same host and headers (its tokens), so our requests are made as Music.
// Nothing from the headers or the query is logged.
#import "BFHooks.h"
#import "BFLog.h"
#import "BFCatalog.h"

void BFE1Song(NSURLRequest *seed, NSString *storefront, NSString *songID);
void BFE1Search(NSURLRequest *seed, NSString *storefront, NSString *term);
void BFE1Songs(NSURLRequest *seed, NSString *storefront, NSArray<NSString *> *ids);

static void BFSeenRequest(NSURLRequest *request) {
	NSURL *url = request.URL;
	if (![url.host isEqualToString:@"amp-api.music.apple.com"]) return;
	static NSRegularExpression *catalog, *song;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		catalog = [NSRegularExpression regularExpressionWithPattern:@"^/v1/catalog/([a-z]{2})/" options:0 error:nil];
		song = [NSRegularExpression regularExpressionWithPattern:@"^/v1/catalog/([a-z]{2})/songs/(\\d+)$" options:0 error:nil];
	});
	NSString *path = url.path ?: @"";
	NSTextCheckingResult *match = [catalog firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
	if (!match) return;
	NSString *storefront = [path substringWithRange:[match rangeAtIndex:1]];
	NSURLRequest *seed = [request copy];
	[[BFCatalog shared] seenRequest:seed storefront:storefront];
	id terms = BFConfig()[@"e1Search"];
	if ([terms isKindOfClass:[NSString class]]) terms = @[terms];
	if ([terms isKindOfClass:[NSArray class]] && [terms count]) {
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			for (NSString *term in terms) if ([term isKindOfClass:[NSString class]] && term.length) BFE1Search(seed, storefront, term);
		});
	}
	NSArray *ids = BFConfig()[@"e1Songs"];
	if ([ids isKindOfClass:[NSArray class]] && ids.count) {
		NSMutableArray<NSString *> *strings = [NSMutableArray array];
		for (id value in ids) [strings addObject:[value description]];
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ BFE1Songs(seed, storefront, strings); });
	}
	NSTextCheckingResult *songMatch = [song firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
	if (songMatch && BFFlag(@"e1", NO)) {
		NSString *songID = [path substringWithRange:[songMatch rangeAtIndex:2]];
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ BFE1Song(seed, storefront, songID); });
	}
}

%group BFCatalogHooks

%hook NSURLSession

- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler {
	BFSeenRequest(request);
	return %orig;
}

- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request {
	BFSeenRequest(request);
	return %orig;
}

%end

%end

void BFInitCatalogHooks(void) {
	%init(BFCatalogHooks);
}
