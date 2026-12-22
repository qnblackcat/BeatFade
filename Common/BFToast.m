// SPDX-License-Identifier: GPL-3.0-only
// The toast: a bubble just below the status bar with a waveform icon and two lines. It stays until it is tapped (or a
// newer toast takes its place); only the bubble takes touches, everything around it goes through to Music. The look comes from PasteBubble's pill (same author, GPL-3.0-only).
#import <UIKit/UIKit.h>
#import "BFToast.h"
#import "BFPrefs.h"
#import "BFLog.h"

// only touches on the toast land; everywhere else they go through to Music
@interface BFToastWindow : UIWindow
@property (nonatomic, weak) UIView *toast;
@end

@implementation BFToastWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
	UIView *toast = self.toast;
	if (!toast || toast.alpha < 0.5) return nil;
	CGPoint local = [toast convertPoint:point fromView:self];
	return CGRectContainsPoint(CGRectInset(toast.bounds, -8, -8), local) ? toast : nil;
}
@end

static void Hide(void);   // fades the toast out
static void Tapped(void);

@interface BFToastView : UIView
- (void)setTitle:(NSString *)title subtitle:(NSString *)subtitle;
@end

@implementation BFToastView {
	UIVisualEffectView *_material;
	UILabel *_title, *_subtitle;
	NSLayoutConstraint *_width;   // measured from the text: the labels' own intrinsic width came out too narrow
}

static NSArray<NSLayoutConstraint *> *Pin(UIView *view, UIView *container, UIEdgeInsets insets) {
	return @[
		[view.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:insets.left],
		[view.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-insets.right],
		[view.topAnchor constraintEqualToAnchor:container.topAnchor constant:insets.top],
		[view.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-insets.bottom],
	];
}

- (instancetype)init {
	self = [super initWithFrame:CGRectZero];
	if (!self) return nil;
	self.translatesAutoresizingMaskIntoConstraints = NO;
	self.layer.shadowColor = [UIColor blackColor].CGColor;
	self.layer.shadowOpacity = 0.18;
	self.layer.shadowRadius = 14;
	self.layer.shadowOffset = CGSizeMake(0, 4);

	_material = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
	_material.translatesAutoresizingMaskIntoConstraints = NO;
	_material.clipsToBounds = YES;
	_material.userInteractionEnabled = NO;
	_material.layer.cornerCurve = kCACornerCurveContinuous;
	_material.layer.borderWidth = 1.0 / [UIScreen mainScreen].scale;
	[self addSubview:_material];

	UIView *iconCircle = [UIView new];
	iconCircle.translatesAutoresizingMaskIntoConstraints = NO;
	iconCircle.layer.cornerRadius = 16;
	iconCircle.backgroundColor = [[UIColor systemPinkColor] colorWithAlphaComponent:0.18];
	UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
	UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform" withConfiguration:config]];
	icon.translatesAutoresizingMaskIntoConstraints = NO;
	icon.tintColor = [UIColor systemPinkColor];
	icon.contentMode = UIViewContentModeCenter;
	[iconCircle addSubview:icon];

	_title = [UILabel new];
	_title.textColor = [UIColor labelColor];
	_title.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
	_title.textAlignment = NSTextAlignmentCenter;
	_subtitle = [UILabel new];
	_subtitle.textColor = [UIColor secondaryLabelColor];
	_subtitle.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];   // digits of a progress don't jiggle the width
	_subtitle.textAlignment = NSTextAlignmentNatural;   // left, under the title
	_subtitle.lineBreakMode = NSLineBreakByTruncatingMiddle;
	for (UILabel *label in @[ _title, _subtitle ]) {
		[label setContentCompressionResistancePriority:UILayoutPriorityRequired - 1 forAxis:UILayoutConstraintAxisHorizontal];   // the toast is as wide as its text, only the screen margins cut it
		[label setContentHuggingPriority:UILayoutPriorityRequired - 1 forAxis:UILayoutConstraintAxisHorizontal];
	}

	UIStackView *lines = [[UIStackView alloc] initWithArrangedSubviews:@[ _title, _subtitle ]];
	lines.axis = UILayoutConstraintAxisVertical;
	lines.alignment = UIStackViewAlignmentFill;
	lines.spacing = 1;
	UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ iconCircle, lines ]];
	stack.axis = UILayoutConstraintAxisHorizontal;
	stack.alignment = UIStackViewAlignmentCenter;
	stack.spacing = 10;
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	[_material.contentView addSubview:stack];

	[NSLayoutConstraint activateConstraints:Pin(_material, self, UIEdgeInsetsZero)];
	[NSLayoutConstraint activateConstraints:Pin(stack, _material.contentView, UIEdgeInsetsMake(8, 8, 8, 16))];
	[NSLayoutConstraint activateConstraints:@[
		[iconCircle.widthAnchor constraintEqualToConstant:32],
		[iconCircle.heightAnchor constraintEqualToConstant:32],
		[icon.centerXAnchor constraintEqualToAnchor:iconCircle.centerXAnchor],
		[icon.centerYAnchor constraintEqualToAnchor:iconCircle.centerYAnchor],
	]];
	_width = [self.widthAnchor constraintEqualToConstant:200];
	_width.active = YES;
	[self updateBorderColor];
	return self;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
	[super traitCollectionDidChange:previous];
	[self updateBorderColor];
}
#pragma clang diagnostic pop

// CGColors don't follow dark mode by themselves
- (void)updateBorderColor {
	_material.layer.borderColor = [[UIColor separatorColor] resolvedColorWithTraitCollection:self.traitCollection].CGColor;
}

- (void)layoutSubviews {
	[super layoutSubviews];
	CGFloat radius = self.bounds.size.height / 2;
	_material.layer.cornerRadius = radius;
	self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius].CGPath;
}

+ (void)tapped { Tapped(); }

- (void)setTitle:(NSString *)title subtitle:(NSString *)subtitle {
	_title.text = title;
	_subtitle.text = subtitle;
	_subtitle.hidden = !subtitle.length;
	CGFloat text = ceil(MAX([title sizeWithAttributes:@{ NSFontAttributeName: _title.font }].width,
		subtitle.length ? [subtitle sizeWithAttributes:@{ NSFontAttributeName: _subtitle.font }].width : 0)) + 4;
	// icon 32 + gap 10 + margins 8 and 16, never wider than the screen minus 16 on each side
	CGFloat screen = [UIScreen mainScreen].bounds.size.width;
	_width.constant = MIN(8 + 32 + 10 + text + 16, screen - 32);
	[self setNeedsLayout];
	[self.superview setNeedsLayout];
}
@end

static BFToastWindow *gWindow;
static BFToastView *gView;
static NSLayoutConstraint *gTop;
static NSUInteger gGeneration;   // bumped on every show and hide: a fade-out that ends after a new show leaves it up

static UIWindowScene *ActiveScene(void) {
	for (UIScene *scene in [UIApplication sharedApplication].connectedScenes)
		if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive)
			return (UIWindowScene *)scene;
	return nil;
}

static BOOL EnsureWindow(void) {
	UIWindowScene *scene = ActiveScene();
	if (!scene) return NO;
	if (gWindow && gWindow.windowScene == scene) return YES;
	gWindow.hidden = YES;
	gWindow = [[BFToastWindow alloc] initWithWindowScene:scene];
	gWindow.windowLevel = UIWindowLevelStatusBar + 100;
	gWindow.backgroundColor = [UIColor clearColor];
	UIViewController *root = [UIViewController new];
	root.view.backgroundColor = [UIColor clearColor];
	gWindow.rootViewController = root;
	gView = [BFToastView new];
	[gView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:[BFToastView class] action:@selector(tapped)]];
	[root.view addSubview:gView];
	gWindow.toast = gView;
	gTop = [gView.topAnchor constraintEqualToAnchor:root.view.topAnchor];
	[NSLayoutConstraint activateConstraints:@[
		[gView.centerXAnchor constraintEqualToAnchor:root.view.centerXAnchor],
		gTop,
		[gView.leadingAnchor constraintGreaterThanOrEqualToAnchor:root.view.leadingAnchor constant:16],
	]];
	// as wide as its text, no wider than the screen minus the margins (a long line is cut with an ellipsis)
	[gView.trailingAnchor constraintLessThanOrEqualToAnchor:root.view.trailingAnchor constant:-16].active = YES;
	return YES;
}

static NSString *gShownPair;   // the pair of the toast on screen, nil once it is hidden
static CFAbsoluteTime gShownAt;

static void Hide(void) {
	NSUInteger generation = ++gGeneration;
	gShownPair = nil;
	if (!gWindow || gWindow.hidden) return;
	[UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
		gView.alpha = 0;
		gView.transform = CGAffineTransformMakeScale(0.85, 0.85);
	} completion:^(BOOL finished) {
		if (generation == gGeneration) gWindow.hidden = YES;
	}];
}

static BOOL (^gBusy)(void);
static NSArray *gPending;   // pair, title, subtitle, again (NSNumber) of the toast waiting for gBusy

void BFToastHoldWhile(BOOL (^busy)(void)) {
	dispatch_async(dispatch_get_main_queue(), ^{ gBusy = [busy copy]; });
}

static void Present(NSString *pair, NSString *title, NSString *subtitle, BOOL again);

static void WaitForQuiet(void) {
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (!gPending) return;
		if (gBusy && gBusy()) { WaitForQuiet(); return; }
		NSArray *p = gPending;
		gPending = nil;
		BFLog(@"toast: the mix is over, showing what waited");
		Present(p[0], p[1], p[2], [p[3] boolValue]);
	});
}

static void Show(NSString *pair, NSString *title, NSString *subtitle, BOOL again) {
	if (!BFToastEnabled()) return;
	dispatch_async(dispatch_get_main_queue(), ^{
		if (gBusy && gBusy()) {
			BOOL waiting = gPending != nil;
			gPending = @[pair ?: @"", title, subtitle ?: @"", @(again)];
			BFLog(@"toast: a mix is playing, waits: %@ (%@)", title, subtitle);
			if (!waiting) WaitForQuiet();
			return;
		}
		gPending = nil;   // a toast shown now makes an older waiting one stale
		Present(pair ?: @"", title, subtitle, again);
	});
}

void BFToastShow(NSString *pair, NSString *title, NSString *subtitle) { Show(pair, title, subtitle, NO); }

void BFToastHideIfAbout(NSString *pair) {
	if (!pair) return;
	dispatch_async(dispatch_get_main_queue(), ^{
		if (gPending && [gPending[0] isEqual:pair]) { gPending = nil; BFLog(@"toast: waiting one for %@ dropped, the pair is gone", pair); }
		if ([gShownPair isEqual:pair] && gWindow && !gWindow.hidden) { BFLog(@"toast: hidden, %@ is gone", pair); Hide(); }
	});
}

static void Present(NSString *pair, NSString *title, NSString *subtitle, BOOL again) {
	{
		// Music asks about the same pair again and again (each queue change): the same toast for the same pair within 10 s is
		// shown once; another pair with the same words (skipping through songs) shows its own
		static NSMutableDictionary<NSString *, NSNumber *> *shown;   // pair + toast -> when
		if (!shown) shown = [NSMutableDictionary new];
		NSString *key = [NSString stringWithFormat:@"%@\n%@\n%@", pair, title, subtitle];
		CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
		for (NSString *k in shown.allKeys) if (now - shown[k].doubleValue >= 10) [shown removeObjectForKey:k];
		BOOL up = [gShownPair isEqual:pair] && gWindow && !gWindow.hidden;
		if (again ? up : shown[key] != nil) { BFLog(@"toast: repeat for %@, not shown: %@ (%@)", pair, title, subtitle); return; }
		if (!EnsureWindow()) { BFLog(@"toast: Music not on screen, not shown: %@ (%@)", title, subtitle); return; }
		shown[key] = @(now);
		gShownPair = pair;
		gShownAt = now;
		gGeneration++;
		[gView setTitle:title subtitle:subtitle];
		gWindow.hidden = NO;
		// just below the status bar (as tall as the Dynamic Island / notch area); the safe area when it is hidden
		CGFloat statusBar = gWindow.windowScene.statusBarManager.statusBarFrame.size.height;
		gTop.constant = (statusBar > 0 ? statusBar : gWindow.safeAreaInsets.top) + 6;
		[gWindow layoutIfNeeded];
		gView.alpha = 0;
		gView.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.6, 0.6), CGAffineTransformMakeTranslation(0, -20));
		[UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
			gView.alpha = 1;
			gView.transform = CGAffineTransformIdentity;
		} completion:nil];
		BFLog(@"toast: %@ (%@)", title, subtitle);
	}
}

// A progress toast (a library scan): one toast that is updated in place, not shown anew each time.
static NSString *const kProgressPair = @"progress";
#define PAIR_TOAST_MIN_S 4.0     // a progress toast leaves the toast of a pair up at least this long
static BOOL gProgressTapped;     // tapped away: not shown again until this job is over

static void Tapped(void) {
	if ([gShownPair isEqual:kProgressPair]) gProgressTapped = YES;
	Hide();
}

void BFToastProgress(NSString *title, NSString *subtitle) {
	dispatch_async(dispatch_get_main_queue(), ^{
		if ([gShownPair isEqual:kProgressPair] && gWindow && !gWindow.hidden) {
			[gView setTitle:title subtitle:subtitle];
			gGeneration++;   // a pending auto-hide of an earlier "done" no longer applies
			[UIView animateWithDuration:0.2 animations:^{ [gWindow layoutIfNeeded]; }];
			return;
		}
		// not worth waiting for a mix to end, nor hiding a pair's toast that just came up: the next update shows it
		if (gProgressTapped || !BFToastEnabled() || (gBusy && gBusy())) return;
		if (gShownPair && CFAbsoluteTimeGetCurrent() - gShownAt < PAIR_TOAST_MIN_S) return;
		Present(kProgressPair, title, subtitle, NO);
	});
}

void BFToastProgressDone(NSString *title, NSString *subtitle) {
	BFToastProgress(title, subtitle);
	dispatch_async(dispatch_get_main_queue(), ^{
		gProgressTapped = NO;
		NSUInteger generation = gGeneration;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			if (generation == gGeneration && [gShownPair isEqual:kProgressPair]) Hide();
		});
	});
}

static NSString *Kinds(BOOL outgoingLocal, BOOL incomingLocal) {
	return [NSString stringWithFormat:@"%@ → %@", outgoingLocal ? @"Local" : @"DRM", incomingLocal ? @"Local" : @"DRM"];
}

void BFToastPair(NSString *pair, BOOL outgoingLocal, BOOL incomingLocal, double mixStart) {
	long s = isfinite(mixStart) && mixStart > 0 ? lround(mixStart) : 0;
	BFToastShow(pair, [@"BeatFade · " stringByAppendingString:Kinds(outgoingLocal, incomingLocal)], [NSString stringWithFormat:@"Mix at %ld:%02ld", s / 60, s % 60]);
}

void BFToastPairAgain(NSString *pair, BOOL outgoingLocal, BOOL incomingLocal, double mixStart) {
	long s = isfinite(mixStart) && mixStart > 0 ? lround(mixStart) : 0;
	Show(pair, [@"BeatFade · " stringByAppendingString:Kinds(outgoingLocal, incomingLocal)], [NSString stringWithFormat:@"Mix at %ld:%02ld", s / 60, s % 60], YES);
}

void BFToastFallback(NSString *pair, BOOL outgoingLocal, BOOL incomingLocal, NSString *why) {
	BFToastShow(pair, [@"Crossfade · " stringByAppendingString:Kinds(outgoingLocal, incomingLocal)], why);
}

void BFToastCancelled(NSString *pair, NSString *why) {
	BFToastShow(pair, @"BeatFade cancelled", why);
}
