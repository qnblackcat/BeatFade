// SPDX-License-Identifier: GPL-3.0-only
// Research probes: which asset flavour Music picks (X3 can force one), and whether Music ever attaches an audio tap (E4).
#import "BFHooks.h"
#import "BFLog.h"

// X3: which asset Music really loaded once the forced type had a chance to apply
static void BFX3LogLoadedTypeSoon(id item) {
	__weak id weakItem = item;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
		id strong = weakItem;
		if ([strong respondsToSelector:@selector(loadedAudioAssetType)]) BFLog(@"X3: %@ loadedAudioAssetType %lld", strong, [strong loadedAudioAssetType]);
	});
}

%group BFAssetType

%hook MPCAudioAssetTypeSelector

- (id)preferredAudioAssetTypeForItem:(id)item {
	id result = %orig;
	NSNumber *forced = BFConfig()[@"x3AssetType"];
	MPCAudioAssetTypeSelection *original = result;
	BFLog(@"MPCAudioAssetTypeSelector preferredAudioAssetTypeForItem:%@ -> type %lld (%@)", item, original.type, original.explanation);
	if (forced) {
		MPCAudioAssetTypeSelection *selection = [[%c(MPCAudioAssetTypeSelection) alloc] init];
		selection.type = forced.longLongValue;
		selection.explanation = @"BeatFade X3";
		selection.justification = original.justification;
		result = selection;
		BFLog(@"X3: asset type %lld -> %lld for %@", original.type, selection.type, item);
		BFX3LogLoadedTypeSoon(item);
	}
	return result;
}

%end

%end

// Installed only where Music has it: the iOS 16 runtime headers lack the class, yet 16.3.1 has it; the selector is checked too
%group BFTapProbe

%hook MPCSingleTrackAudioProcessor

- (BOOL)shouldAttachAudioTapToItem:(id)item {
	BOOL result = %orig;
	BFLog(@"MPCSingleTrackAudioProcessor shouldAttachAudioTapToItem:%@ -> %d", item, result);
	return result;
}

%end

%end

void BFInitProbeHooks(void) {
	%init(BFAssetType);
	BOOL tapProbe = [%c(MPCSingleTrackAudioProcessor) instancesRespondToSelector:@selector(shouldAttachAudioTapToItem:)];
	if (tapProbe) %init(BFTapProbe);
	BFLog(@"hook MPCSingleTrackAudioProcessor shouldAttachAudioTapToItem: %@", tapProbe ? @"installed" : @"skipped (not in this iOS)");
}
