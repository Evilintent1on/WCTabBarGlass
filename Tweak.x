#import <dlfcn.h>
#import <ptrauth.h>
#import <sys/sysctl.h>
#import <unistd.h>
#import "WCGSupportPanel.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "WCGAboutSection.h"

static NSString *const WCEnabled = @"com.mjh.wctabbarglass.enabled";
static NSString *const WCHideLargeText = @"com.mjh.wctabbarglass.hideLargeText";
static NSString *const WCChatInputEnabled = @"com.mjh.wctabbarglass.chatInput";
static NSString *const WCChatNavEnabled = @"com.mjh.wctabbarglass.chatNav";
static NSString *const WCChatTitleEnabled = @"com.mjh.wctabbarglass.chatTitle";
static char WCStateKey, WCGestureKey, WCBarSnapshotKey, WCCompositedSnapshotKey;
static NSHashTable<UIView *> *WCBars;

@interface WCBarSnapshotContext : NSObject
@property(nonatomic) UIEdgeInsets insets;
@property(nonatomic) NSUInteger itemCount;
@property(nonatomic) NSUInteger selectedIndex;
@end
@implementation WCBarSnapshotContext
@end

extern const unsigned char WCRimStart[], WCRimEnd[];
static UIImageView *WCArtwork(const unsigned char *start, const unsigned char *end, CGFloat cap) {
    NSData *data = [NSData dataWithBytesNoCopy:(void *)start length:(uintptr_t)end-(uintptr_t)start freeWhenDone:NO];
    UIImage *image = [UIImage imageWithData:data scale:3];
    return [[UIImageView alloc] initWithImage:[image resizableImageWithCapInsets:UIEdgeInsetsMake(0,cap,0,cap) resizingMode:UIImageResizingModeStretch]];
}

static void WCStopBlurAnimator(UIViewPropertyAnimator *animator) {
    if (animator.state == UIViewAnimatingStateActive) [animator stopAnimation:YES];
    else if (animator.state == UIViewAnimatingStateStopped) [animator finishAnimationAtPosition:UIViewAnimatingPositionCurrent];
}

@interface WCGlassState : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic,weak) UIView *bar;
@property(nonatomic,strong) UIView *plate;
@property(nonatomic,strong) UIVisualEffectView *blur;
@property(nonatomic,strong) UIView *baseFill;
@property(nonatomic,strong) UIViewPropertyAnimator *blurAnimator;
@property(nonatomic,strong) UIImageView *rim;
@property(nonatomic,strong) UIView *selection;
@property(nonatomic,strong) UIPanGestureRecognizer *pan;
@property(nonatomic,strong) UISelectionFeedbackGenerator *haptic;
@property(nonatomic) NSUInteger itemCount;
@property(nonatomic) CGFloat slotWidth;
@property(nonatomic) CGFloat slotStep;
@property(nonatomic) CGFloat dragOffsetX;
@property(nonatomic) NSUInteger dragTargetIndex;
@property(nonatomic) BOOL dragging;
@property(nonatomic) BOOL settling;
@property(nonatomic,strong) UITabBarAppearance *appearance;
@property(nonatomic,strong) UITabBarAppearance *scrollAppearance;
@property(nonatomic,strong) UIColor *background;
@property(nonatomic,strong) NSMapTable<UIView *,NSNumber *> *backgrounds;
@property(nonatomic,strong) NSMapTable<UIView *,NSValue *> *itemTransforms;
@property(nonatomic,strong) NSMapTable<UIView *,NSValue *> *iconTransforms;
@property(nonatomic,strong) NSMapTable<UIView *,NSValue *> *badgeCenters;
@property(nonatomic,strong) NSMapTable<UILabel *,UIFont *> *labelFonts;
@property(nonatomic,strong) NSMapTable<UILabel *,NSValue *> *labelFrames;
@property(nonatomic,strong) NSMapTable<UILabel *,NSNumber *> *labelHidden;
@property(nonatomic,strong) CAGradientLayer *wash;
@property(nonatomic) NSUInteger displayedIndex;
@property(nonatomic) BOOL updating;
@end
@implementation WCGlassState
- (void)dealloc {
    WCStopBlurAnimator(self.blurAnimator);
}
@end

static void WCInvalidateBlur(WCGlassState *state) {
    if (!state.wash) return;
    WCStopBlurAnimator(state.blurAnimator);
    state.blurAnimator = nil;
}

static void WCUpdateBlur(WCGlassState *state, CGFloat fraction) {
    if (!state.wash) return;
    BOOL rebuild = !state.blurAnimator || state.blurAnimator.state != UIViewAnimatingStateActive;
    if (rebuild) {
        WCInvalidateBlur(state);
        UIVisualEffectView *blurView = state.blur;
        blurView.effect = nil;
        UIViewPropertyAnimator *animator = [[UIViewPropertyAnimator alloc] initWithDuration:1 curve:UIViewAnimationCurveLinear animations:^{
            blurView.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
        }];
        animator.pausesOnCompletion = YES;
        [animator pauseAnimation];
        state.blurAnimator = animator;
    }
    if (rebuild || state.blurAnimator.fractionComplete != fraction) state.blurAnimator.fractionComplete = fraction;
}

typedef NS_ENUM(NSInteger, WCParameter) { WCDuration, WCTransparency, WCBlur, WCParameterCount };
static NSString *WCKey(WCParameter p) {
    return @[@"com.mjh.wctabbarglass.duration", @"com.mjh.wctabbarglass.transparency", @"com.mjh.wctabbarglass.blur"][p];
}
static const float WCMinimum[] = {0, 0, 0};
static const float WCMaximum[] = {0.6, 1, 1};
static const float WCDefault[] = {0.4, 0.4, 0.6};
static CGFloat WCValue(WCParameter p) {
    id saved = [NSUserDefaults.standardUserDefaults objectForKey:WCKey(p)];
    if (![saved respondsToSelector:@selector(doubleValue)]) return WCDefault[p];
    double value = [saved doubleValue];
    return isfinite(value) ? MIN(WCMaximum[p], MAX(WCMinimum[p], value)) : WCDefault[p];
}
static NSString *WCDisplay(WCParameter p, CGFloat value) {
    if (p == WCTransparency || p == WCBlur) return [NSString stringWithFormat:@"%.0f%%",value*100];
    if (p == WCDuration) return [NSString stringWithFormat:@"%.0f ms",value*1000];
    return [NSString stringWithFormat:@"%.0f pt",value];
}
static void WCRefresh(void);
@interface WCGlassSettings : UITableViewController
@end
@implementation WCGlassSettings
- (instancetype)init { return [self initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad { [super viewDidLoad]; self.title = @"微信底栏玻璃"; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 2) return WCGAboutRowCount;
    if (section == 1) return 3;
    return WCParameterCount+3;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return section == 2 ? @"关于与支持" : (section == 1 ? @"聊天页" : @"外观"); }
- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section { return section == 2 ? WCGAboutFooterView() : nil; }
- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section { return section == 2 ? WCGAboutFooterHeight() : 12; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)index {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:index.section == 2 ? UITableViewCellStyleValue1 : UITableViewCellStyleSubtitle reuseIdentifier:nil];
    if (index.section == 2) {
        cell.textLabel.text = WCGAboutTitle(index.row);
        cell.detailTextLabel.text = WCGAboutSubtitle(index.row);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (index.section == 1) {
        NSArray<NSString *> *titles = @[@"聊天输入框玻璃", @"顶栏按钮玻璃（返回 / 右上角）", @"昵称玻璃"];
        NSArray<NSString *> *keys = @[WCChatInputEnabled, WCChatNavEnabled, WCChatTitleEnabled];
        cell.textLabel.text = titles[index.row];
        UISwitch *toggle = [UISwitch new];
        toggle.tag = 10 + index.row;
        id saved = [NSUserDefaults.standardUserDefaults objectForKey:keys[index.row]];
        toggle.on = saved ? [saved boolValue] : YES;
        [toggle addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (index.row == 0 || index.row == 1) {
        BOOL isHideLarge = index.row == 1;
        cell.textLabel.text = isHideLarge ? @"隐藏底栏文字标签" : @"启用底栏玻璃";
        UISwitch *toggle = [UISwitch new];
        toggle.tag = index.row;
        toggle.on = [NSUserDefaults.standardUserDefaults boolForKey:isHideLarge ? WCHideLargeText : WCEnabled];
        [toggle addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    } else if (index.row == WCParameterCount+2) {
        cell.textLabel.text = @"恢复默认参数";
        cell.textLabel.textColor = self.view.tintColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        WCParameter p = (WCParameter)(index.row-2);
        cell.textLabel.text = @[@"换页动画时长",@"玻璃透明度",@"模糊程度"][p];
        cell.detailTextLabel.text = WCDisplay(p,WCValue(p));
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0,0,132,36)];
        slider.minimumValue = WCMinimum[p]; slider.maximumValue = WCMaximum[p];
        slider.value = WCValue(p);
        slider.tag = p;
        slider.accessibilityLabel = cell.textLabel.text;
        [slider addTarget:self action:@selector(slider:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = slider;
    }
    return cell;
}
- (void)toggle:(UISwitch *)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (sender.tag == 0) [defaults setBool:sender.on forKey:WCEnabled];
    else if (sender.tag == 1) [defaults setBool:sender.on forKey:WCHideLargeText];
    else if (sender.tag >= 10 && sender.tag <= 12) {
        NSArray<NSString *> *keys = @[WCChatInputEnabled, WCChatNavEnabled, WCChatTitleEnabled];
        [defaults setBool:sender.on forKey:keys[sender.tag - 10]];
    }
    WCRefresh();
}
- (void)slider:(UISlider *)sender {
    WCParameter p = (WCParameter)sender.tag;
    [NSUserDefaults.standardUserDefaults setFloat:sender.value forKey:WCKey(p)];
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:p+2 inSection:0]];
    cell.detailTextLabel.text = WCDisplay(p,sender.value);
    WCRefresh();
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)index {
    [tableView deselectRowAtIndexPath:index animated:YES];
    if (!index.section && index.row == WCParameterCount+2) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        for (WCParameter p=WCDuration; p<WCParameterCount; p++) [defaults removeObjectForKey:WCKey(p)];
        [defaults removeObjectForKey:WCHideLargeText];
        [defaults removeObjectForKey:@"com.mjh.wctabbarglass.inset"];
        [defaults removeObjectForKey:@"com.mjh.wctabbarglass.lensWidth"];
        [defaults removeObjectForKey:WCChatInputEnabled];
        [defaults removeObjectForKey:WCChatNavEnabled];
        [defaults removeObjectForKey:WCChatTitleEnabled];
        WCRefresh();
        [tableView reloadData];
    }
    if (index.section == 2) WCGAboutHandleTapFromView(index.row,self,[tableView cellForRowAtIndexPath:index]);
}
@end

static void WCHideDecoration(WCGlassState *state, UIView *view) {
    if (![state.backgrounds objectForKey:view]) [state.backgrounds setObject:@(view.hidden) forKey:view];
    if (!view.hidden) view.hidden = YES;
}

// Check plugin-owned entry points only. Host and other tweak implementations may change independently.
static BOOL WCSettingsMethodsAreLocal(void) {
    Dl_info plugin, method;
    if (!dladdr(ptrauth_strip(&WCSettingsMethodsAreLocal,ptrauth_key_function_pointer),&plugin)) return NO;
    for (NSString *name in @[@"slider:",@"toggle:",@"tableView:didSelectRowAtIndexPath:"]) {
        IMP imp = class_getMethodImplementation(WCGlassSettings.class,NSSelectorFromString(name));
        if (!dladdr(ptrauth_strip(imp,ptrauth_key_function_pointer),&method) || method.dli_fbase != plugin.dli_fbase) return NO;
    }
    return YES;
}
@interface WCTabBarView : UIView
@property(nonatomic,readonly) NSInteger tabBarItemCount;
@property(nonatomic,readonly) NSUInteger selectedIndex;
@property(nonatomic,readonly) UIView *backgroundContentView;
@property(nonatomic,readonly) NSArray<UITabBarItem *> *items;
- (UIView *)itemViewAtIndex:(NSUInteger)index;
- (void)onItemViewTouchUpInside:(UIView *)item;
@end

// UIKit recreates its glass filter when the appearance or platter geometry changes.
static char WCGOpticsKey;
static void WCGApplyOptics(CALayer *layer, CGFloat face, CGFloat blur) {
    NSArray *filters = layer.filters;
    for (NSUInteger i=0; i<filters.count; i++) {
        id filter = filters[i];
        @try {
            if (![[filter valueForKey:@"name"] isEqual:@"glassBackground"]) continue;
            NSDictionary *previous = objc_getAssociatedObject(layer,&WCGOpticsKey);
            NSMutableDictionary *state = [NSMutableDictionary dictionary];
            id copy = nil;
            for (NSString *key in @[@"inputFaceOpacity",@"inputBlurRadius"]) {
                NSNumber *current = [filter valueForKey:key];
                if (![current isKindOfClass:NSNumber.class]) continue;
                NSArray *record = previous[key];
                NSNumber *original = record && fabs(current.doubleValue-[record[1] doubleValue]) < 0.0001 ? record[0] : current;
                NSNumber *target = @(original.doubleValue * ([key isEqual:@"inputFaceOpacity"] ? face : blur));
                state[key] = @[original,target];
                if (fabs(current.doubleValue-target.doubleValue) > 0.0001) {
                    if (!copy) copy = [filter copy];
                    [copy setValue:target forKey:key];
                }
            }
            if (copy) {
                NSMutableArray *updated = [filters mutableCopy];
                updated[i] = copy;
                [CATransaction begin];
                @try {
                    [CATransaction setDisableActions:YES];
                    layer.filters = updated;
                } @finally { [CATransaction commit]; }
            }
            objc_setAssociatedObject(layer,&WCGOpticsKey,state,OBJC_ASSOCIATION_COPY_NONATOMIC);
        } @catch (NSException *exception) { /* Leave unsupported UIKit filters intact. */ }
    }
    for (CALayer *child in layer.sublayers) WCGApplyOptics(child,face,blur);
}

static void WCGSetLensTiming(UIView *view, CGFloat duration) {
    if ([NSStringFromClass(view.class) isEqualToString:@"_UILiquidLensView"]) {
        CALayer *layer = view.layer;
        CGFloat speed = duration > 0 ? 0.4 / duration : 1000;
        if (fabs(layer.speed-speed) > 0.001) {
            CFTimeInterval now = CACurrentMediaTime();
            CFTimeInterval local = [layer convertTime:now fromLayer:nil];
            layer.beginTime = [layer.superlayer convertTime:now fromLayer:nil];
            layer.timeOffset = local;
            layer.speed = speed;
        }
        return;
    }
    for (UIView *child in view.subviews) WCGSetLensTiming(child,duration);
}

@interface UIView (WCGUIKitInsets)
- (void)setSafeAreaInsets:(UIEdgeInsets)insets;
@end

@interface WCGNativeTabBar : UITabBar
@property(nonatomic) BOOL updatingGlassInsets;
- (void)applyParameters;
@end
static UIEdgeInsets WCGBarInsets(UIEdgeInsets insets, UIWindow *window) {
    // During an interactive pop the host can report hundreds of points of bottom inset.
    if (window) insets.bottom = MIN(insets.bottom, window.safeAreaInsets.bottom);
    return insets;
}

@implementation WCGNativeTabBar
- (void)applyParameters {
    BOOL solid = UIAccessibilityIsReduceTransparencyEnabled();
    WCGApplyOptics(self.layer,solid ? 1 : 1-WCValue(WCTransparency),solid ? 1 : WCValue(WCBlur));
    WCGSetLensTiming(self,WCValue(WCDuration));
}
- (void)layoutSubviews {
    WCTabBarView *host = (WCTabBarView *)self.superview;
    if (!self.updatingGlassInsets && self.window &&
        [host isKindOfClass:NSClassFromString(@"WCTabBarView")]) {
        self.updatingGlassInsets = YES;
        // UIKit's floating provider also uses the containing bar's safe area.
        for (UIView *view in @[host, self]) {
            UIEdgeInsets current = view.safeAreaInsets;
            UIEdgeInsets insets = WCGBarInsets(current, self.window);
            if (insets.bottom != current.bottom && [view respondsToSelector:@selector(setSafeAreaInsets:)]) {
                [view setSafeAreaInsets:insets];
            }
        }
        self.updatingGlassInsets = NO;
    }
    [super layoutSubviews];
    [self applyParameters];
}
@end

static UIColor *WCGHostTitleColor(UIView *view) {
    for (UIView *child in view.subviews) {
        if (child.class == UILabel.class) return ((UILabel *)child).textColor;
        if ([child isKindOfClass:NSClassFromString(@"MMTabBarItemView")]) return WCGHostTitleColor(child);
    }
    return nil;
}
static const CGFloat WCGMaxTabIconDimension = 26.0;
static const CGFloat WCGMaxLargeIconDimension = 34.0;
static UIImage *WCGNormalizeTabIcon(UIImage *image, CGFloat maxDimension, NSMapTable<UIImage *,UIImage *> *cache) {
    if (!image) return nil;
    CGSize size = image.size;
    if (!isfinite(size.width) || !isfinite(size.height) || size.width <= 0 || size.height <= 0) return nil;
    CGFloat maxSide = MAX(size.width, size.height);
    if (maxSide <= maxDimension + 0.5) return image;
    UIImage *cached = [cache objectForKey:image];
    if (cached) return cached;
    CGFloat scale = maxDimension / maxSide;
    CGSize target = CGSizeMake(round(size.width * scale * 2.0) / 2.0, round(size.height * scale * 2.0) / 2.0);
    target.width = MAX(0.5,target.width);
    target.height = MAX(0.5,target.height);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = image.scale > 0 ? image.scale : UIScreen.mainScreen.scale;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    UIImage *resized = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    }];
    if (image.renderingMode != resized.renderingMode) {
        resized = [resized imageWithRenderingMode:image.renderingMode];
    }
    [cache setObject:resized forKey:image];
    return resized;
}

static char WCNativeBridgeKey;
@interface WCGSystemTabs : NSObject <UITabBarDelegate>
@property(nonatomic,weak) WCTabBarView *host;
@property(nonatomic,strong) WCGNativeTabBar *bar;
@property(nonatomic,strong) NSMapTable<UIView *,NSNumber *> *hidden;
@property(nonatomic,strong) NSMapTable<UIImage *,UIImage *> *scaledIcons;
@property(nonatomic,strong) NSMapTable<UIImage *,UIImage *> *scaledLargeIcons;
@property(nonatomic,strong) UIColor *background;
@property(nonatomic) BOOL refreshing;
@property(nonatomic) UIEdgeInsets laidOutInsets;
@end
@implementation WCGSystemTabs
- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [tabBar.items indexOfObjectIdenticalTo:item];
    if (index >= self.host.items.count || index >= MAX(0,self.host.tabBarItemCount) ||
        !self.host.items[index].enabled) {
        [self.host setNeedsLayout];
        return;
    }
    if ([self.host respondsToSelector:@selector(itemViewAtIndex:)] && [self.host respondsToSelector:@selector(onItemViewTouchUpInside:)]) {
        UIView *button = [self.host itemViewAtIndex:index];
        if (button) [self.host onItemViewTouchUpInside:button];
    } else if ([self.host respondsToSelector:@selector(setSelectedIndex:)]) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(self.host, @selector(setSelectedIndex:), index);
    }
    [self.host setNeedsLayout];
}
- (void)refresh {
    WCTabBarView *host = self.host;
    NSArray<UITabBarItem *> *items = host.items;
    if (!self.scaledIcons) self.scaledIcons = [NSMapTable weakToStrongObjectsMapTable];
    if (!self.scaledLargeIcons) self.scaledLargeIcons = [NSMapTable weakToStrongObjectsMapTable];
    BOOL hideTitles = [NSUserDefaults.standardUserDefaults boolForKey:WCHideLargeText];
    CGFloat maxIconDim = hideTitles ? WCGMaxLargeIconDimension : WCGMaxTabIconDimension;
    NSMapTable<UIImage *,UIImage *> *iconCache = hideTitles ? self.scaledLargeIcons : self.scaledIcons;
    if (host.selectedIndex < items.count) {
        UIColor *green = [host respondsToSelector:@selector(itemViewAtIndex:)] ? WCGHostTitleColor([host itemViewAtIndex:host.selectedIndex]) : nil;
        if (!green) green = [UIColor colorWithRed:7/255.0 green:193/255.0 blue:96/255.0 alpha:1];
        if (![self.bar.tintColor isEqual:green]) self.bar.tintColor = green;
    }
    [self.bar applyParameters];
    BOOL rebuild = self.bar.items.count != items.count;
    NSMutableArray *copies = rebuild ? [NSMutableArray array] : nil;
    for (NSUInteger i=0;i<items.count;i++) {
        UITabBarItem *source = items[i];
        UITabBarItem *item = rebuild ? [UITabBarItem new] : self.bar.items[i];
        NSString *targetTitle = hideTitles ? nil : source.title;
        UIImage *image = WCGNormalizeTabIcon(source.image, maxIconDim, iconCache);
        UIImage *selectedImage = WCGNormalizeTabIcon(source.selectedImage, maxIconDim, iconCache);
        if (item.title != targetTitle && ![item.title isEqualToString:targetTitle]) item.title = targetTitle;
        NSString *spokenTitle = source.accessibilityLabel ?: source.title;
        if (item.accessibilityLabel != spokenTitle && ![item.accessibilityLabel isEqualToString:spokenTitle])
            item.accessibilityLabel = spokenTitle;
        if (item.image != image) item.image = image;
        if (item.selectedImage != selectedImage) item.selectedImage = selectedImage;
        if (item.badgeValue != source.badgeValue && ![item.badgeValue isEqualToString:source.badgeValue]) item.badgeValue = source.badgeValue;
        if (item.enabled != source.enabled) item.enabled = source.enabled;
        [copies addObject:item];
    }
    if (rebuild) [self.bar setItems:copies animated:NO];
    if (host.selectedIndex < items.count && self.bar.selectedItem != self.bar.items[host.selectedIndex])
        self.bar.selectedItem = self.bar.items[host.selectedIndex];
    if (!objc_getAssociatedObject(host,&WCBarSnapshotKey) && !objc_getAssociatedObject(self.bar,&WCGestureKey)) {
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self.bar action:@selector(wc_openGlass:)];
        hold.numberOfTouchesRequired = 2;
        hold.minimumPressDuration = 0.55;
        [self.bar addGestureRecognizer:hold];
        objc_setAssociatedObject(self.bar,&WCGestureKey,hold,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *view in host.subviews) {
        if (view == self.bar) continue;
        if (([host respondsToSelector:@selector(backgroundContentView)] && view == host.backgroundContentView) || [view isKindOfClass:NSClassFromString(@"MMMainTabBarItemView")] ||
            (view.class == UIView.class && view.frame.size.width == host.bounds.size.width && view.frame.size.height <= 1)) {
            if (![self.hidden objectForKey:view]) [self.hidden setObject:@(view.hidden) forKey:view];
            if (!view.hidden) view.hidden = YES;
        }
    }
    if (host.subviews.lastObject != self.bar) [host bringSubviewToFront:self.bar];
}
@end

static CGRect WCGSystemBarFrame(CGRect hostBounds, UIEdgeInsets insets) {
    CGFloat maxHeight = 49 + MAX(0, insets.bottom);
    CGFloat height = MIN(CGRectGetHeight(hostBounds), maxHeight);
    return CGRectMake(0, CGRectGetHeight(hostBounds) - height, CGRectGetWidth(hostBounds), height);
}

static BOOL WCGSystemLayout(WCTabBarView *host, BOOL enabled) {
    WCGSystemTabs *bridge = objc_getAssociatedObject(host,&WCNativeBridgeKey);
    if (bridge.refreshing) return YES;
    BOOL isIOS26 = NO;
    if (@available(iOS 26.0, *)) isIOS26 = YES;
    if (!isIOS26) return NO;
    // 8.0.79 hosts may lack itemViewAtIndex:/onItemViewTouchUpInside:;
    // selection forwarding and tint lookup fall back gracefully below.
    BOOL ready = enabled &&
                 host.items.count > 0 && host.items.count <= 5 &&
                 host.tabBarItemCount == (NSInteger)host.items.count &&
                 host.selectedIndex < host.items.count && !CGRectIsEmpty(host.bounds);
    if (!ready) {
        if (bridge) {
            bridge.refreshing = YES;
            [bridge.bar removeFromSuperview];
            for (UIView *v in bridge.hidden) v.hidden = [bridge.hidden objectForKey:v].boolValue;
            host.backgroundColor = bridge.background;
            objc_setAssociatedObject(host,&WCNativeBridgeKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        // 8.0.79 hosts lack the item-model API entirely; let the plate path try.
        if (!bridge && ![host respondsToSelector:@selector(itemViewAtIndex:)]) return NO;
        return YES;
    }
    WCBarSnapshotContext *snapshot = objc_getAssociatedObject(host,&WCBarSnapshotKey);
    if (!host.window && !snapshot) return YES;
    BOOL firstLayout = !bridge;
    UIEdgeInsets layoutInsets = snapshot ? snapshot.insets : WCGBarInsets(host.safeAreaInsets, host.window);
    CGRect targetFrame = WCGSystemBarFrame(host.bounds, layoutInsets);
    if (!bridge) {
        bridge = [WCGSystemTabs new];
        bridge.refreshing = YES;
        bridge.host = host;
        bridge.background = host.backgroundColor;
        bridge.hidden = [NSMapTable weakToStrongObjectsMapTable];
        bridge.bar = [[WCGNativeTabBar alloc] initWithFrame:targetFrame];
        bridge.bar.delegate = bridge;
        bridge.bar.backgroundColor = UIColor.clearColor;
        objc_setAssociatedObject(host,&WCNativeBridgeKey,bridge,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        host.backgroundColor = UIColor.clearColor;
    }
    bridge.refreshing = YES;
    BOOL geometryChanged = fabs(CGRectGetMinX(bridge.bar.frame) - CGRectGetMinX(targetFrame)) > 0.5 ||
                           fabs(CGRectGetMinY(bridge.bar.frame) - CGRectGetMinY(targetFrame)) > 0.5 ||
                           fabs(CGRectGetWidth(bridge.bar.frame) - CGRectGetWidth(targetFrame)) > 0.5 ||
                           fabs(CGRectGetHeight(bridge.bar.frame) - CGRectGetHeight(targetFrame)) > 0.5 ||
                           fabs(bridge.laidOutInsets.bottom - layoutInsets.bottom) > 0.5;
    if (firstLayout || geometryChanged || bridge.bar.items.count != host.items.count) {
        [UIView performWithoutAnimation:^{
            bridge.bar.frame = targetFrame;
            if (firstLayout) [host addSubview:bridge.bar];
            [bridge refresh];
            if (firstLayout || bridge.bar.items.count != host.items.count) {
                [bridge.bar setNeedsLayout];
                [bridge.bar layoutIfNeeded];
            }
        }];
        bridge.laidOutInsets = layoutInsets;
    } else {
        [bridge refresh];
    }
    bridge.refreshing = NO;
    return YES;
}

// 8.0.79's main bar is MMTabBar, a real UITabBar: give it the same native
// bridge treatment the 8.0.80 WCTabBarView host gets above. The bridge mirrors
// the host's items into a WCGNativeTabBar overlay, hides the host's own
// backgroundView and item views, and forwards selection through selectIndex:.
static char WCGMMBridgeKey;
@interface WCGMMBridge : NSObject <UITabBarDelegate>
@property(nonatomic,weak) UITabBar *host;
@property(nonatomic,strong) WCGNativeTabBar *bar;
@property(nonatomic,strong) NSMapTable<UIView *,NSNumber *> *hidden;
@property(nonatomic,strong) NSMapTable<UIImage *,UIImage *> *scaledIcons;
@property(nonatomic,strong) NSMapTable<UIImage *,UIImage *> *scaledLargeIcons;
@property(nonatomic,strong) UIColor *background;
@property(nonatomic) BOOL refreshing;
@end
static UIImage *WCGIconFromItemView(UIView *view) {
    UIImageView *best = nil;
    CGFloat bestArea = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:view];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:UIImageView.class] && !v.hidden && ((UIImageView *)v).image) {
            CGFloat area = CGRectGetWidth(v.frame) * CGRectGetHeight(v.frame);
            if (area > bestArea) { bestArea = area; best = (UIImageView *)v; }
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return best.image;
}

@implementation WCGMMBridge
- (void)selectBridgeIndex:(NSUInteger)index {
    UITabBar *host = self.host;
    if (!host || index >= host.items.count || !host.items[index].enabled) { [host setNeedsLayout]; return; }
    if ([host respondsToSelector:@selector(selectIndex:)]) {
        ((void (*)(id, SEL, long long))objc_msgSend)(host, @selector(selectIndex:), (long long)index);
    } else if (host.selectedItem != host.items[index]) {
        host.selectedItem = host.items[index];
        if ([host.delegate respondsToSelector:@selector(tabBar:didSelectItem:)]) [host.delegate tabBar:host didSelectItem:host.items[index]];
    }
    [host setNeedsLayout];
}
- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    [self selectBridgeIndex:[tabBar.items indexOfObjectIdenticalTo:item]];
}
- (void)wcg_bridgePan:(UIPanGestureRecognizer *)pan {
    if (pan.state != UIGestureRecognizerStateEnded && pan.state != UIGestureRecognizerStateCancelled) return;
    CGFloat dx = [pan translationInView:pan.view].x;
    UITabBar *host = self.host;
    if (fabs(dx) < 30 || !host) return;
    NSInteger index = (NSInteger)[host.items indexOfObjectIdenticalTo:host.selectedItem];
    if (index == NSNotFound) return;
    index += dx < 0 ? 1 : -1;
    if (index < 0 || index >= (NSInteger)host.items.count) return;
    [self selectBridgeIndex:(NSUInteger)index];
}
- (void)refresh {
    UITabBar *host = self.host;
    NSArray<UITabBarItem *> *items = host.items;
    if (!self.scaledIcons) self.scaledIcons = [NSMapTable weakToStrongObjectsMapTable];
    if (!self.scaledLargeIcons) self.scaledLargeIcons = [NSMapTable weakToStrongObjectsMapTable];
    BOOL hideTitles = [NSUserDefaults.standardUserDefaults boolForKey:WCHideLargeText];
    CGFloat maxIconDim = hideTitles ? WCGMaxLargeIconDimension : WCGMaxTabIconDimension;
    NSMapTable<UIImage *,UIImage *> *iconCache = hideTitles ? self.scaledLargeIcons : self.scaledIcons;
    NSUInteger selected = [items indexOfObjectIdenticalTo:host.selectedItem];
    NSArray *itemViews = nil;
    if ([host respondsToSelector:@selector(tabBarItemViews)])
        itemViews = ((NSArray *(*)(id, SEL))objc_msgSend)(host, @selector(tabBarItemViews));
    if (selected < items.count && selected < itemViews.count && [itemViews[selected] isKindOfClass:UIView.class]) {
        UIColor *green = WCGHostTitleColor(itemViews[selected]);
        if (!green) green = [UIColor colorWithRed:7/255.0 green:193/255.0 blue:96/255.0 alpha:1];
        if (![self.bar.tintColor isEqual:green]) self.bar.tintColor = green;
    }
    [self.bar applyParameters];
    BOOL rebuild = self.bar.items.count != items.count;
    NSMutableArray *copies = rebuild ? [NSMutableArray array] : nil;
    for (NSUInteger i = 0; i < items.count; i++) {
        UITabBarItem *source = items[i];
        UITabBarItem *item = rebuild ? [UITabBarItem new] : self.bar.items[i];
        NSString *targetTitle = hideTitles ? nil : source.title;
        // MMTabBar's items carry no images; the real icons live in its item
        // views and swap with selection, so harvest them on every pass.
        UIImage *harvested = nil;
        if (i < itemViews.count && [itemViews[i] isKindOfClass:UIView.class]) harvested = WCGIconFromItemView(itemViews[i]);
        UIImage *image = harvested ? WCGNormalizeTabIcon(harvested, maxIconDim, iconCache)
                                   : WCGNormalizeTabIcon(source.image, maxIconDim, iconCache);
        if (item.title != targetTitle && ![item.title isEqualToString:targetTitle]) item.title = targetTitle;
        NSString *spokenTitle = source.accessibilityLabel ?: source.title;
        if (item.accessibilityLabel != spokenTitle && ![item.accessibilityLabel isEqualToString:spokenTitle])
            item.accessibilityLabel = spokenTitle;
        if (image && item.image != image) item.image = image;
        if (image && item.selectedImage != image) item.selectedImage = image;
        if (item.badgeValue != source.badgeValue && ![item.badgeValue isEqualToString:source.badgeValue]) item.badgeValue = source.badgeValue;
        if (item.enabled != source.enabled) item.enabled = source.enabled;
        [copies addObject:item];
    }
    if (rebuild) [self.bar setItems:copies animated:NO];
    if (selected < items.count && self.bar.selectedItem != self.bar.items[selected])
        self.bar.selectedItem = self.bar.items[selected];
    if ([host respondsToSelector:@selector(backgroundView)]) {
        UIView *bg = ((UIView *(*)(id, SEL))objc_msgSend)(host, @selector(backgroundView));
        if ([bg isKindOfClass:UIView.class]) {
            if (![self.hidden objectForKey:bg]) [self.hidden setObject:@(bg.hidden) forKey:bg];
            if (!bg.hidden) bg.hidden = YES;
        }
    }
    for (UIView *view in itemViews) {
        if (![view isKindOfClass:UIView.class]) continue;
        if (![self.hidden objectForKey:view]) [self.hidden setObject:@(view.hidden) forKey:view];
        if (!view.hidden) view.hidden = YES;
    }
    // The bridge bar is a sibling overlay in the host's superview (the same
    // topology as the WCTabBarView bridge), not a subview of the tab bar:
    // a UITabBar nested inside another UITabBar breaks the floating
    // provider's geometry.
    UIView *parent = host.superview;
    if (parent && self.bar.superview != parent) [parent addSubview:self.bar];
    if (!parent && self.bar.superview != host) [host addSubview:self.bar];
    if (self.bar.superview == parent && parent) {
        CGRect frame = host.frame;
        CGFloat safeBottom = host.window ? host.window.safeAreaInsets.bottom : 0;
        CGFloat fullHeight = 49 + safeBottom;
        if (CGRectGetHeight(frame) < fullHeight)
            frame.size.height = MIN(fullHeight, CGRectGetHeight(parent.bounds) - CGRectGetMinY(frame));
        if (!CGRectEqualToRect(self.bar.frame, frame)) self.bar.frame = frame;
        if (parent.subviews.lastObject != self.bar) [parent bringSubviewToFront:self.bar];
    } else if (self.bar.superview == host) {
        if (!CGRectEqualToRect(self.bar.frame, host.bounds)) self.bar.frame = host.bounds;
        if (host.subviews.lastObject != self.bar) [host bringSubviewToFront:self.bar];
    }
}
@end

static BOOL WCGSystemLayoutMM(UITabBar *host, BOOL enabled) {
    BOOL isIOS26 = NO;
    if (@available(iOS 26.0, *)) isIOS26 = YES;
    if (!isIOS26) return NO;
    WCGMMBridge *bridge = objc_getAssociatedObject(host, &WCGMMBridgeKey);
    if (bridge.refreshing) return YES;
    BOOL ready = enabled && host.items.count > 0 && host.items.count <= 5 && !CGRectIsEmpty(host.bounds);
    if (!ready) {
        if (bridge) {
            bridge.refreshing = YES;
            [bridge.bar removeFromSuperview];
            for (UIView *view in bridge.hidden) view.hidden = [bridge.hidden objectForKey:view].boolValue;
            host.backgroundColor = bridge.background;
            objc_setAssociatedObject(host, &WCGMMBridgeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return YES;
        }
        return NO;
    }
    WCBarSnapshotContext *snapshot = objc_getAssociatedObject(host, &WCBarSnapshotKey);
    if (!host.window && !snapshot) return YES;
    BOOL firstLayout = !bridge;
    if (!bridge) {
        bridge = [WCGMMBridge new];
        bridge.refreshing = YES;
        bridge.host = host;
        bridge.background = host.backgroundColor;
        bridge.hidden = [NSMapTable weakToStrongObjectsMapTable];
        bridge.bar = [[WCGNativeTabBar alloc] initWithFrame:host.bounds];
        bridge.bar.delegate = bridge;
        bridge.bar.backgroundColor = UIColor.clearColor;
        objc_setAssociatedObject(host, &WCGMMBridgeKey, bridge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        host.backgroundColor = UIColor.clearColor;
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:bridge.bar action:@selector(wc_openGlass:)];
        hold.numberOfTouchesRequired = 2;
        hold.minimumPressDuration = 0.55;
        [bridge.bar addGestureRecognizer:hold];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:bridge action:@selector(wcg_bridgePan:)];
        [bridge.bar addGestureRecognizer:pan];
        // If the plate path rendered first (items not ready yet), hide its
        // plate so the two capsules do not stack.
        WCGlassState *plateState = objc_getAssociatedObject(host, &WCStateKey);
        if (plateState) { plateState.plate.hidden = YES; plateState.wash.hidden = YES; }
    }
    bridge.refreshing = YES;
    [bridge refresh];
    bridge.refreshing = NO;
    (void)firstLayout;
    return YES;
}
static BOOL WCGIsBadgeLikeView(UIView *view) {
    NSString *name = NSStringFromClass(view.class);
    return [name rangeOfString:@"Badge" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [name rangeOfString:@"RedDot" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [name rangeOfString:@"Unread" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void WCGInspectFallback(UIView *root, UIView *current, UIView *skipBadge, NSString *expectedTitle,
                               UILabel *__strong *titleLabel, UIView *__strong *iconView, CGRect *iconRect, UIView *__strong *badgeView) {
    CGFloat rootMidX = CGRectGetMidX(root.bounds);
    for (UIView *child in current.subviews) {
        if (child == skipBadge || WCGIsBadgeLikeView(child)) {
            if (!*badgeView && !child.hidden && child.alpha >= 0.01 && !CGRectIsEmpty(child.frame)) *badgeView = child;
            continue;
        }
        if (child.hidden || child.alpha < 0.01 || CGRectIsEmpty(child.frame)) continue;
        CGRect rect = [root convertRect:child.frame fromView:current];
        if ([child isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)child;
            if (!*titleLabel && expectedTitle.length > 0 && [label.text isEqualToString:expectedTitle]) {
                *titleLabel = label;
            }
            continue;
        }
        if ([child isKindOfClass:UIImageView.class]) {
            UIImageView *imgView = (UIImageView *)child;
            CGFloat w = CGRectGetWidth(rect), h = CGRectGetHeight(rect);
            BOOL centered = fabs(CGRectGetMidX(rect) - rootMidX) <= 8.0;
            if (centered && imgView.image && w >= 16 && h >= 16 && w <= CGRectGetWidth(root.bounds) * 0.85 &&
                fabs(w - h) <= MAX(w, h) * 0.45) {
                if (CGRectIsEmpty(*iconRect) || w * h > CGRectGetWidth(*iconRect) * CGRectGetHeight(*iconRect)) {
                    *iconView = child;
                    *iconRect = rect;
                }
            }
            continue;
        }
        WCGInspectFallback(root, child, skipBadge, expectedTitle, titleLabel, iconView, iconRect, badgeView);
    }
}

static void WCGInspectItemContent(UIView *root, NSString *expectedTitle,
                                  UILabel *__strong *titleLabel, UIView *__strong *iconView, CGRect *iconRect, UIView *__strong *badgeOut) {
    UIView *inner = root;
    SEL itemViewSel = NSSelectorFromString(@"itemView");
    if ([root respondsToSelector:itemViewSel]) {
        id candidate = ((id (*)(id, SEL))objc_msgSend)(root, itemViewSel);
        if ([candidate isKindOfClass:UIView.class]) inner = candidate;
    }
    UIView *badgeView = nil;
    SEL badgeSel = NSSelectorFromString(@"badgeView");
    if ([inner respondsToSelector:badgeSel]) {
        id candidate = ((id (*)(id, SEL))objc_msgSend)(inner, badgeSel);
        if ([candidate isKindOfClass:UIView.class]) badgeView = candidate;
    }
    if (badgeView && !badgeView.hidden && badgeView.alpha >= 0.01 && !CGRectIsEmpty(badgeView.frame)) {
        *badgeOut = badgeView;
    }
    SEL textLabelSel = NSSelectorFromString(@"textLabel");
    if ([inner respondsToSelector:textLabelSel]) {
        id candidate = ((id (*)(id, SEL))objc_msgSend)(inner, textLabelSel);
        if ([candidate isKindOfClass:UILabel.class]) {
            *titleLabel = (UILabel *)candidate;
        }
    }
    for (NSString *selName in @[@"customIconView", @"imageView"]) {
        SEL iconSel = NSSelectorFromString(selName);
        if (![inner respondsToSelector:iconSel]) continue;
        id candidate = ((id (*)(id, SEL))objc_msgSend)(inner, iconSel);
        if (![candidate isKindOfClass:UIView.class]) continue;
        UIView *candidateView = (UIView *)candidate;
        if (candidateView == badgeView || candidateView.hidden || candidateView.alpha < 0.01 || CGRectIsEmpty(candidateView.frame) || !candidateView.superview) continue;
        if ([candidateView isKindOfClass:UIImageView.class] && !((UIImageView *)candidateView).image) continue;
        *iconView = candidateView;
        *iconRect = [root convertRect:candidateView.frame fromView:candidateView.superview];
        break;
    }
    if (!*titleLabel || CGRectIsEmpty(*iconRect) || !*badgeOut) {
        WCGInspectFallback(root, inner, badgeView, expectedTitle, titleLabel, iconView, iconRect, badgeOut);
    }
}

static void WCLayout(UIView *bar);

@implementation WCGlassState (WCGDrag)
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.pan) return YES;
    UIView *bar = self.bar;
    if (!bar || self.plate.superview != bar || self.selection.hidden || self.itemCount < 2) return NO;
    CGPoint loc = [gestureRecognizer locationInView:bar];
    if (!CGRectContainsPoint(CGRectInset(self.plate.frame, -8, -8), loc)) return NO;
    CGPoint vel = [self.pan velocityInView:bar];
    return fabs(vel.x) >= fabs(vel.y) * 0.45;
}

- (NSUInteger)wcg_indexForCenterX:(CGFloat)centerX {
    NSUInteger count = self.itemCount;
    if (count <= 1 || self.slotStep <= 0) return 0;
    CGFloat raw = (centerX - (3.0 + self.slotWidth * 0.5)) / self.slotStep;
    NSInteger physical = (NSInteger)llround(raw);
    if (physical < 0) physical = 0;
    if ((NSUInteger)physical >= count) physical = (NSInteger)(count - 1);
    BOOL rtl = self.bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    return rtl ? (count - 1 - (NSUInteger)physical) : (NSUInteger)physical;
}

- (CGFloat)wcg_centerXForIndex:(NSUInteger)index {
    NSUInteger count = self.itemCount;
    BOOL rtl = self.bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    NSUInteger physical = rtl ? (count - 1 - index) : index;
    return 3.0 + physical * self.slotStep + self.slotWidth * 0.5;
}

- (void)wcg_selectTabAtIndex:(NSUInteger)index {
    UIView *bar = self.bar;
    if (!bar || index >= self.itemCount) return;
    if ([bar isKindOfClass:NSClassFromString(@"WCTabBarView")]) {
        WCTabBarView *custom = (WCTabBarView *)bar;
        if (index >= custom.items.count || index >= MAX(0,custom.tabBarItemCount) || !custom.items[index].enabled) return;
        if (custom.selectedIndex != index &&
            [custom respondsToSelector:@selector(itemViewAtIndex:)] &&
            [custom respondsToSelector:@selector(onItemViewTouchUpInside:)]) {
            UIView *btn = [custom itemViewAtIndex:index];
            if (btn) [custom onItemViewTouchUpInside:btn];
        }
    } else if ([bar isKindOfClass:UITabBar.class]) {
        UITabBar *system = (UITabBar *)bar;
        if (index >= system.items.count || !system.items[index].enabled) return;
        UITabBarController *tbc = nil;
        if ([system.delegate isKindOfClass:UITabBarController.class]) {
            tbc = (UITabBarController *)system.delegate;
        } else {
            for (UIResponder *r = system.nextResponder; r; r = r.nextResponder) {
                if ([r isKindOfClass:UITabBarController.class]) {
                    tbc = (UITabBarController *)r;
                    break;
                }
            }
        }
        if (tbc) {
            if (index < tbc.viewControllers.count && tbc.selectedIndex != index) {
                UIViewController *vc = tbc.viewControllers[index];
                BOOL allow = YES;
                if ([tbc.delegate respondsToSelector:@selector(tabBarController:shouldSelectViewController:)]) {
                    allow = [tbc.delegate tabBarController:tbc shouldSelectViewController:vc];
                }
                if (allow && index < tbc.viewControllers.count && tbc.viewControllers[index] == vc) {
                    tbc.selectedIndex = index;
                    if ([tbc.delegate respondsToSelector:@selector(tabBarController:didSelectViewController:)]) {
                        [tbc.delegate tabBarController:tbc didSelectViewController:vc];
                    }
                }
            }
        } else if (index < system.items.count) {
            UITabBarItem *target = system.items[index];
            if (system.selectedItem != target) {
                system.selectedItem = target;
                if ([system.delegate respondsToSelector:@selector(tabBar:didSelectItem:)]) {
                    [system.delegate tabBar:system didSelectItem:target];
                }
            }
        }
    }
}

- (void)wcg_handlePan:(UIPanGestureRecognizer *)pan {
    UIView *bar = self.bar;
    if (!bar || self.plate.superview != bar || self.itemCount < 2) {
        if (self.dragging || self.settling) {
            self.dragging = NO;
            self.settling = NO;
            [self.selection.layer removeAllAnimations];
            self.selection.transform = CGAffineTransformIdentity;
            self.selection.layer.borderWidth = 0;
            if (bar && self.plate.superview == bar) WCLayout(bar);
        }
        return;
    }
    BOOL dark = bar.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    CGFloat minX = 3.0 + self.slotWidth * 0.5;
    CGFloat maxX = MAX(minX, CGRectGetWidth(self.plate.bounds) - 3.0 - self.slotWidth * 0.5);
    CGFloat midY = CGRectGetMidY(self.plate.bounds);
    CGPoint loc = [pan locationInView:self.plate];

    if (pan.state == UIGestureRecognizerStateBegan) {
        self.dragging = YES;
        self.settling = NO;
        CALayer *lens = self.selection.layer;
        CGFloat currentX = lens.presentationLayer ? lens.presentationLayer.position.x : self.selection.center.x;
        [lens removeAllAnimations];
        self.selection.center = CGPointMake(currentX, midY);
        BOOL touchedLens = fabs(loc.x - currentX) <= self.slotWidth * 0.65;
        self.dragOffsetX = touchedLens ? (currentX - loc.x) : 0;
        self.dragTargetIndex = [self wcg_indexForCenterX:currentX];
        if (!self.haptic) self.haptic = [UISelectionFeedbackGenerator new];
        [self.haptic prepare];
        CGFloat targetX = MAX(minX, MIN(maxX, loc.x + self.dragOffsetX));
        NSUInteger newIdx = [self wcg_indexForCenterX:targetX];
        if (newIdx != self.dragTargetIndex) {
            self.dragTargetIndex = newIdx;
            [self.haptic selectionChanged];
        }
        [UIView animateWithDuration:reduceMotion ? 0.1 : 0.22 delay:0 usingSpringWithDamping:0.74 initialSpringVelocity:0.6 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
            self.selection.center = CGPointMake(targetX, midY);
            if (!reduceMotion) self.selection.transform = CGAffineTransformMakeScale(1.06, 1.08);
            self.selection.backgroundColor = dark ? [UIColor colorWithWhite:1 alpha:0.16] : [UIColor colorWithWhite:0 alpha:0.09];
            self.selection.layer.borderWidth = 0.75;
            self.selection.layer.borderColor = [UIColor colorWithWhite:1 alpha:dark ? 0.28 : 0.75].CGColor;
        } completion:nil];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (!self.dragging) return;
        CGFloat rawX = loc.x + self.dragOffsetX;
        CGFloat x = rawX;
        if (rawX < minX) x = minX + (rawX - minX) * 0.18;
        else if (rawX > maxX) x = maxX + (rawX - maxX) * 0.18;
        self.selection.center = CGPointMake(x, midY);
        NSUInteger hoverIdx = [self wcg_indexForCenterX:MAX(minX, MIN(maxX, rawX))];
        if (hoverIdx != self.dragTargetIndex) {
            self.dragTargetIndex = hoverIdx;
            [self.haptic selectionChanged];
        }
    } else {
        if (!self.dragging) return;
        self.dragging = NO;
        NSUInteger finalIndex = self.dragTargetIndex;
        if (pan.state == UIGestureRecognizerStateEnded) {
            CGFloat velX = [pan velocityInView:self.plate].x;
            CGFloat projectedX = self.selection.center.x + velX * 0.04;
            finalIndex = [self wcg_indexForCenterX:MAX(minX, MIN(maxX, projectedX))];
        } else {
            finalIndex = self.displayedIndex < self.itemCount ? self.displayedIndex : self.dragTargetIndex;
        }
        self.settling = YES;
        if (pan.state == UIGestureRecognizerStateEnded) [self wcg_selectTabAtIndex:finalIndex];
        if ([bar isKindOfClass:UITabBar.class]) {
            UITabBar *system = (UITabBar *)bar;
            finalIndex = [system.items indexOfObjectIdenticalTo:system.selectedItem];
        } else if ([bar respondsToSelector:@selector(selectedIndex)]) {
            finalIndex = ((WCTabBarView *)bar).selectedIndex;
        }
        self.displayedIndex = finalIndex;
        CGFloat finalX = finalIndex < self.itemCount ? [self wcg_centerXForIndex:finalIndex] : self.selection.center.x;
        [UIView animateWithDuration:reduceMotion ? 0.12 : 0.34 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0.5 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
            self.selection.transform = CGAffineTransformIdentity;
            self.selection.center = CGPointMake(finalX, midY);
            self.selection.backgroundColor = [UIColor colorWithWhite:0 alpha:dark ? 0.4 : 15.0/255.0];
            self.selection.layer.borderWidth = 0;
            self.selection.layer.borderColor = nil;
        } completion:^(BOOL finished) {
            self.settling = NO;
            if (!self.dragging && self.bar) WCLayout(self.bar);
        }];
    }
}
@end

static void WCLayout(UIView *bar) {
    WCTabBarView *custom = [bar isKindOfClass:NSClassFromString(@"WCTabBarView")] ? (WCTabBarView *)bar : nil;
    UITabBar *system = [bar isKindOfClass:UITabBar.class] ? (UITabBar *)bar : nil;
    WCBarSnapshotContext *snapshot = objc_getAssociatedObject(bar,&WCBarSnapshotKey);
    WCGlassState *state = objc_getAssociatedObject(bar, &WCStateKey);
    if (state.updating) return;
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] && WCSettingsMethodsAreLocal();
    // 8.0.79 adaptation: backgroundContentView is an 8.0.80-only structure.
    // Require only the item-model API; background hiding below is guarded.
    if (custom && (![custom respondsToSelector:@selector(items)] ||
                   ![custom respondsToSelector:@selector(tabBarItemCount)] ||
                   ![custom respondsToSelector:@selector(selectedIndex)])) enabled = NO;
    if (custom && WCGSystemLayout(custom,enabled)) return;
    if (system && WCGSystemLayoutMM(system,enabled)) return;
    if (!enabled) {
        if (!state) return;
        state.updating = YES;
        system.standardAppearance = state.appearance;
        if (@available(iOS 15.0,*)) system.scrollEdgeAppearance = state.scrollAppearance;
        bar.backgroundColor = state.background;
        for (UIView *view in state.backgrounds) view.hidden = [state.backgrounds objectForKey:view].boolValue;
        for (UIView *icon in state.iconTransforms) icon.transform = [state.iconTransforms objectForKey:icon].CGAffineTransformValue;
        for (UIView *badge in state.badgeCenters) badge.center = [state.badgeCenters objectForKey:badge].CGPointValue;
        for (UILabel *label in state.labelFonts) label.font = [state.labelFonts objectForKey:label];
        for (UILabel *label in state.labelFrames) label.frame = [state.labelFrames objectForKey:label].CGRectValue;
        for (UILabel *label in state.labelHidden) label.hidden = [state.labelHidden objectForKey:label].boolValue;
        for (UIView *view in state.itemTransforms) {
            view.layer.sublayerTransform = [state.itemTransforms objectForKey:view].CATransform3DValue;
            [view setNeedsLayout];
        }
        WCStopBlurAnimator(state.blurAnimator);
        if (state.pan) [bar removeGestureRecognizer:state.pan];
        [state.wash removeFromSuperlayer];
        [state.plate removeFromSuperview];
        objc_setAssociatedObject(bar,&WCStateKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (!bar.window && !snapshot) return;
    if (!state) {
        state = [WCGlassState new];
        state.bar = bar;
        state.updating = YES;
        state.displayedIndex = NSNotFound;
        state.appearance = [system.standardAppearance copy];
        if (@available(iOS 15.0,*)) state.scrollAppearance = [system.scrollEdgeAppearance copy];
        state.background = bar.backgroundColor;
        state.backgrounds = [NSMapTable weakToStrongObjectsMapTable];
        state.itemTransforms = [NSMapTable weakToStrongObjectsMapTable];
        state.iconTransforms = [NSMapTable weakToStrongObjectsMapTable];
        state.badgeCenters = [NSMapTable weakToStrongObjectsMapTable];
        state.labelFonts = [NSMapTable weakToStrongObjectsMapTable];
        state.labelFrames = [NSMapTable weakToStrongObjectsMapTable];
        state.labelHidden = [NSMapTable weakToStrongObjectsMapTable];
        state.plate = [UIView new];
        state.plate.userInteractionEnabled = NO;
        state.plate.accessibilityElementsHidden = YES;
        // The native tab-bar bridge handles supported iOS 26 hosts. Stand-alone
        // plates use an adjustable blur, including MMTabBar on newer systems.
        state.wash = [CAGradientLayer layer];
        [bar.layer insertSublayer:state.wash atIndex:0];
        UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:nil];
        state.blur = blurView;
        state.baseFill = [UIView new];
        [state.plate addSubview:blurView];
        [state.plate addSubview:state.baseFill];
        state.rim = WCArtwork(WCRimStart,WCRimEnd,32);
        [state.plate addSubview:state.rim];
        state.selection = [UIView new];
        [state.plate addSubview:state.selection];
        if (!snapshot) {
            state.pan = [[UIPanGestureRecognizer alloc] initWithTarget:state action:@selector(wcg_handlePan:)];
            state.pan.maximumNumberOfTouches = 1;
            state.pan.cancelsTouchesInView = YES;
            state.pan.delegate = state;
            [bar addGestureRecognizer:state.pan];
        }
        objc_setAssociatedObject(bar,&WCStateKey,state,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UITabBarAppearance *clear = [system.standardAppearance copy];
        [clear configureWithTransparentBackground];
        system.standardAppearance = clear;
        if (@available(iOS 15.0,*)) system.scrollEdgeAppearance = clear;
        bar.backgroundColor = UIColor.clearColor;
    }
    state.updating = YES;
    BOOL solid = UIAccessibilityIsReduceTransparencyEnabled();
    CGFloat opacity = solid ? 1 : 1-WCValue(WCTransparency);
    CGFloat fraction = WCValue(WCBlur)*opacity;
    WCUpdateBlur(state,fraction);
    [UIView performWithoutAnimation:^{
        BOOL hideTitles = [NSUserDefaults.standardUserDefaults boolForKey:WCHideLargeText];
        if (!hideTitles && state.labelHidden.count) {
            for (UILabel *label in state.labelHidden) label.hidden = [state.labelHidden objectForKey:label].boolValue;
            [state.labelHidden removeAllObjects];
        }
        CGFloat barWidth = CGRectGetWidth(bar.bounds);
        CGFloat barHeight = CGRectGetHeight(bar.bounds);
        CGFloat safeBottom = snapshot ? snapshot.insets.bottom : WCGBarInsets(bar.safeAreaInsets,bar.window).bottom;
        CGFloat height = MIN(60, barHeight);
        CGFloat y = safeBottom > 0 ? barHeight - MAX(0, safeBottom - 10) - height : barHeight - height;
        CGFloat inset = 21;
        CGRect frame = CGRectMake(CGRectGetMinX(bar.bounds)+inset, CGRectGetMinY(bar.bounds)+y, MAX(0,barWidth-2*inset),height);
        NSUInteger count = snapshot ? snapshot.itemCount : (custom ? MAX(0,custom.tabBarItemCount) : system.items.count);
        NSString *itemClass = custom ? @"MMMainTabBarItemView" : @"MMTabBarItemView";
        CGFloat width = count ? MIN(84,MAX(0,(CGRectGetWidth(frame)-6)/count)) : 0;
        CGFloat step = count > 1 ? (CGRectGetWidth(frame)-6-width)/(count-1) : 0;
        BOOL hasItems = NO;
        for (UIView *view in bar.subviews) {
            if ([NSStringFromClass(view.class) isEqualToString:itemClass]) hasItems = YES;
        }
        UIView *customBG = (custom && [custom respondsToSelector:@selector(backgroundContentView)]) ? custom.backgroundContentView : nil;
        UIView *mmBG = nil;
        if (system && [system respondsToSelector:@selector(backgroundView)]) {
            UIView *candidate = ((UIView *(*)(id, SEL))objc_msgSend)(system, @selector(backgroundView));
            if ([candidate isKindOfClass:UIView.class] && candidate.superview == bar) mmBG = candidate;
        }
        for (UIView *view in bar.subviews) {
            NSString *name = NSStringFromClass(view.class);
            // MMTabBar's plain UIView snapshot contains item images plus its own backdrop/divider.
            if (snapshot && !custom && view != state.plate && ![view isKindOfClass:UIImageView.class])
                WCHideDecoration(state,view);
            if (mmBG && view == mmBG) WCHideDecoration(state,view);
            if (custom && (view == customBG ||
                (view.class == UIView.class && CGRectGetWidth(view.frame) == barWidth &&
                 CGRectGetMinY(view.frame) == 0 && CGRectGetHeight(view.frame) <= 1)))
                WCHideDecoration(state,view);
            if ([name isEqualToString:@"_UIBarBackground"]) WCHideDecoration(state,view);
            if (view != state.plate && view.class == UIView.class && CGRectEqualToRect(view.frame,bar.bounds) && view.subviews.count == 1) {
                UIView *effect = view.subviews.firstObject;
                if ([effect isKindOfClass:UIVisualEffectView.class] && CGRectEqualToRect(CGRectIntegral(effect.frame),CGRectIntegral(view.bounds))) WCHideDecoration(state,effect);
            }
            if (hasItems && [name isEqualToString:@"UITabBarButton"]) {
                for (UIView *label in view.subviews)
                    if ([NSStringFromClass(label.class) isEqualToString:@"UITabBarButtonLabel"]) WCHideDecoration(state,label);
            }
            if (count && barWidth > 0 && [name isEqualToString:itemClass]) {
                NSUInteger index = MIN(count-1,(NSUInteger)MAX(0,floor((view.center.x-CGRectGetMinX(bar.bounds))*count/barWidth)));
                CGFloat center = CGRectGetMinX(frame)+3+width/2+index*step;
                NSValue *original = [state.itemTransforms objectForKey:view];
                if (!original) {
                    original = [NSValue valueWithCATransform3D:view.layer.sublayerTransform];
                    [state.itemTransforms setObject:original forKey:view];
                }
                // convertRect includes the previous layout's sublayer transform.
                if (!CATransform3DEqualToTransform(view.layer.sublayerTransform, original.CATransform3DValue))
                    view.layer.sublayerTransform = original.CATransform3DValue;
                NSArray<UITabBarItem *> *tabItems = custom ? custom.items : system.items;
                NSString *expectedTitle = index < tabItems.count ? tabItems[index].title : nil;
                UILabel *titleLabel = nil;
                UIView *iconView = nil;
                UIView *badgeView = nil;
                CGRect iconRect = CGRectNull;
                WCGInspectItemContent(view, expectedTitle, &titleLabel, &iconView, &iconRect, &badgeView);
                CGFloat rawIconMaxSide = iconView ? MAX(iconView.bounds.size.width, iconView.bounds.size.height) : 0;
                CGFloat maxIconDim = hideTitles ? WCGMaxLargeIconDimension : WCGMaxTabIconDimension;
                BOOL resizedIcon = NO;
                if (iconView && iconView.superview) {
                    if (rawIconMaxSide > maxIconDim + 0.5) {
                        NSValue *origIconVal = [state.iconTransforms objectForKey:iconView];
                        if (!origIconVal) {
                            origIconVal = [NSValue valueWithCGAffineTransform:iconView.transform];
                            [state.iconTransforms setObject:origIconVal forKey:iconView];
                        }
                        CGFloat iconScale = maxIconDim / rawIconMaxSide;
                        CGAffineTransform targetTransform = CGAffineTransformScale(origIconVal.CGAffineTransformValue, iconScale, iconScale);
                        if (!CGAffineTransformEqualToTransform(iconView.transform, targetTransform)) {
                            iconView.transform = targetTransform;
                        }
                        iconRect = [view convertRect:iconView.frame fromView:iconView.superview];
                        resizedIcon = YES;
                    } else {
                        NSValue *origIconVal = [state.iconTransforms objectForKey:iconView];
                        if (origIconVal) {
                            iconView.transform = origIconVal.CGAffineTransformValue;
                            [state.iconTransforms removeObjectForKey:iconView];
                            iconRect = [view convertRect:iconView.frame fromView:iconView.superview];
                        }
                    }
                }
                CGRect labelRect = CGRectNull;
                if (titleLabel && titleLabel.superview) {
                    if (hideTitles) {
                        if (![state.labelHidden objectForKey:titleLabel]) {
                            [state.labelHidden setObject:@(titleLabel.hidden) forKey:titleLabel];
                        }
                        if (!titleLabel.hidden) titleLabel.hidden = YES;
                    } else {
                        if (!titleLabel.hidden && titleLabel.alpha >= 0.01) {
                            static const CGFloat kMaxTitleFontSize = 10.5;
                            BOOL resizedFont = NO;
                            if (titleLabel.font.pointSize > kMaxTitleFontSize + 0.01) {
                                if (![state.labelFonts objectForKey:titleLabel]) {
                                    [state.labelFonts setObject:titleLabel.font forKey:titleLabel];
                                }
                                titleLabel.font = [titleLabel.font fontWithSize:kMaxTitleFontSize];
                                resizedFont = YES;
                            }
                            labelRect = [view convertRect:titleLabel.frame fromView:titleLabel.superview];
                            CGFloat maxLabelWidth = MAX(width - 4, 24);
                            CGSize fit = [titleLabel sizeThatFits:CGSizeMake(maxLabelWidth, CGFLOAT_MAX)];
                            CGFloat targetWidth = MIN(maxLabelWidth, ceil(fit.width));
                            CGFloat targetHeight = ceil(fit.height);
                            BOOL tooFar = !CGRectIsEmpty(iconRect) && (CGRectGetMinY(labelRect) - CGRectGetMaxY(iconRect) > 3.5);
                            if (resizedIcon || resizedFont || tooFar || CGRectGetWidth(labelRect) > maxLabelWidth + 0.5) {
                                if (![state.labelFrames objectForKey:titleLabel]) {
                                    [state.labelFrames setObject:[NSValue valueWithCGRect:titleLabel.frame] forKey:titleLabel];
                                }
                                CGFloat targetMidX = !CGRectIsEmpty(iconRect) ? CGRectGetMidX(iconRect) : CGRectGetMidX(view.bounds);
                                CGFloat targetY = !CGRectIsEmpty(iconRect) ? CGRectGetMaxY(iconRect) + 2.5 : CGRectGetMinY(labelRect);
                                CGRect targetInItem = CGRectMake(targetMidX - targetWidth * 0.5, targetY, targetWidth, targetHeight);
                                CGRect targetInSuper = [titleLabel.superview convertRect:targetInItem fromView:view];
                                if (fabs(targetInSuper.origin.x - titleLabel.frame.origin.x) > 0.5 ||
                                    fabs(targetInSuper.origin.y - titleLabel.frame.origin.y) > 0.5 ||
                                    fabs(targetInSuper.size.width - titleLabel.frame.size.width) > 0.5 ||
                                    fabs(targetInSuper.size.height - titleLabel.frame.size.height) > 0.5) {
                                    titleLabel.frame = targetInSuper;
                                }
                                labelRect = targetInItem;
                            }
                        }
                    }
                }
                CGRect contentRect = CGRectNull;
                if (!CGRectIsEmpty(iconRect) && !CGRectIsEmpty(labelRect)) contentRect = CGRectUnion(iconRect, labelRect);
                else if (!CGRectIsEmpty(iconRect)) contentRect = iconRect;
                else if (!CGRectIsEmpty(labelRect)) contentRect = labelRect;

                CGFloat contentMidY = CGRectIsEmpty(contentRect) ? 25.5 : CGRectGetMidY(contentRect);
                CGFloat dx = center - view.center.x;
                CGFloat dy = CGRectGetMidY(frame) - (CGRectGetMinY(view.frame) + contentMidY);
                CGFloat scale = 1.0;
                CGFloat maxContentHeight = MAX(0, height - 12);
                if (!CGRectIsEmpty(contentRect) && maxContentHeight > 0 && CGRectGetHeight(contentRect) > maxContentHeight) {
                    scale = MAX(0.75, maxContentHeight / CGRectGetHeight(contentRect));
                }
                CATransform3D transform = original.CATransform3DValue;
                if (scale < 0.999) {
                    CGFloat cx = CGRectGetMidX(contentRect);
                    CGFloat cy = contentMidY;
                    CGFloat ox = CGRectGetMidX(view.bounds);
                    CGFloat oy = CGRectGetMidY(view.bounds);
                    transform = CATransform3DTranslate(transform, dx + (cx - ox) * (1.0 - scale), dy + (cy - oy) * (1.0 - scale), 0);
                    transform = CATransform3DScale(transform, scale, scale, 1.0);
                } else {
                    transform = CATransform3DTranslate(transform, dx, dy, 0);
                }
                if (badgeView && badgeView.superview) {
                    CGRect badgeRectInView = [view convertRect:badgeView.frame fromView:badgeView.superview];
                    CGFloat renderedBadgeMinY = CGRectGetMinY(view.frame) + (CGRectGetMinY(badgeRectInView) - contentMidY) * scale + contentMidY + dy;
                    CGFloat safeTopInBar = CGRectGetMinY(frame) + 2.5;
                    if (renderedBadgeMinY < safeTopInBar - 0.5) {
                        if (![state.badgeCenters objectForKey:badgeView]) {
                            [state.badgeCenters setObject:[NSValue valueWithCGPoint:badgeView.center] forKey:badgeView];
                        }
                        CGFloat pushDown = (safeTopInBar - renderedBadgeMinY) / scale;
                        CGPoint c = badgeView.center;
                        c.y += pushDown;
                        badgeView.center = c;
                    }
                }
                view.layer.sublayerTransform = transform;
            }
        }
        if (state.plate.superview != bar) [bar insertSubview:state.plate atIndex:0];
        if (!CGRectEqualToRect(state.plate.frame,frame)) state.plate.frame = frame;
        CGFloat radius = height * 0.5;
        state.plate.layer.cornerRadius = radius;
        state.plate.layer.cornerCurve = kCACornerCurveContinuous;
        BOOL dark = bar.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
        state.blur.frame = state.plate.bounds;
        state.blur.layer.cornerRadius = radius;
        state.blur.clipsToBounds = state.blurAnimator != nil;
        if (state.blurAnimator) {
            UIColor *washColor = dark ? UIColor.blackColor : UIColor.whiteColor;
            state.wash.frame = CGRectMake(CGRectGetMinX(bar.bounds),CGRectGetMinY(frame)-15.5,barWidth,barHeight-y+15.5);
            state.wash.locations = @[@0.18296,@0.97128];
            state.wash.colors = @[(id)[washColor colorWithAlphaComponent:0].CGColor,(id)[washColor colorWithAlphaComponent:0.6].CGColor];
            if (state.wash != bar.layer.sublayers.firstObject) [bar.layer insertSublayer:state.wash atIndex:0];
            state.rim.frame = CGRectInset(state.plate.bounds,-2,-2);
            state.wash.opacity = opacity;
            state.rim.alpha = opacity;
            state.blur.hidden = solid || fraction == 0;
            UIColor *neutral = [UIColor colorWithWhite:dark ? 0.12 : 1 alpha:1];
            state.baseFill.frame = state.plate.bounds;
            state.baseFill.layer.cornerRadius = radius;
            state.baseFill.backgroundColor = [neutral colorWithAlphaComponent:solid ? 1 : opacity*opacity];
        }
        state.itemCount = count;
        state.slotWidth = width;
        state.slotStep = step;
        NSUInteger selected = snapshot ? snapshot.selectedIndex : (custom ? custom.selectedIndex : [system.items indexOfObjectIdenticalTo:system.selectedItem]);
        if (selected < count) {
            NSUInteger physical = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? count-1-selected : selected;
            CGFloat x = 3 + physical * step;
            CGRect target = CGRectMake(x,3,width,height-6);
            CALayer *lens = state.selection.layer;
            NSString *key = @"wc.selection.slide";
            BOOL changed = state.displayedIndex != NSNotFound && state.displayedIndex != selected;
            BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
            if (!state.dragging && !state.settling) {
                if (!CGRectEqualToRect(state.selection.frame,target)) {
                    BOOL animating = [lens animationForKey:key] != nil;
                    CGFloat start = lens.position.x;
                    if (animating && lens.presentationLayer)
                        start = lens.presentationLayer.position.x;
                    BOOL hadSize = !CGRectIsEmpty(state.selection.bounds);
                    BOOL slide = (changed || animating) && hadSize && !reduceMotion;
                    state.selection.frame = target;
                    if (slide && WCValue(WCDuration) > 0 && fabs(start - CGRectGetMidX(target)) > 0.5) {
                        CABasicAnimation *motion = [CABasicAnimation animationWithKeyPath:@"position.x"];
                        motion.fromValue = @(start);
                        motion.toValue = @(CGRectGetMidX(target));
                        motion.duration = WCValue(WCDuration);
                        motion.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                        [lens addAnimation:motion forKey:key];
                    } else if (!animating || reduceMotion || WCValue(WCDuration) <= 0) {
                        [lens removeAnimationForKey:key];
                    }
                }
                if (reduceMotion) [lens removeAnimationForKey:key];
                state.displayedIndex = selected;
                state.selection.layer.cornerRadius = (height-6)/2;
                state.selection.backgroundColor = [UIColor colorWithWhite:0 alpha:dark ? 0.4 : 15.0/255.0];
            }
            state.selection.hidden = NO;
        } else {
            if (count == 0) state.displayedIndex = NSNotFound;
            state.selection.hidden = YES;
        }
    }];
    state.updating = NO;
}
#pragma mark - Chat page glass (fork addition, 8.0.79)

// Chat-page pieces follow XHSNative's plateOn pattern: a plate stored as an
// associated object on an owner view, re-inserted directly below its target on
// every layout pass and hidden whenever its frame is empty. The plate itself
// uses the same recipe as the tab bar: fraction-driven blur + tint + rim art.

static NSHashTable<UIView *> *WCGChatHosts;

static BOOL WCGChatMasterOn(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] && WCSettingsMethodsAreLocal();
}
static BOOL WCGChatFeatureOn(NSString *key) {
    if (!WCGChatMasterOn()) return NO;
    id saved = [NSUserDefaults.standardUserDefaults objectForKey:key];
    return saved ? [saved boolValue] : YES;
}
static void WCGRegisterChatHost(UIView *host) {
    if (!host) return;
    if (!WCGChatHosts) WCGChatHosts = [NSHashTable weakObjectsHashTable];
    [WCGChatHosts addObject:host];
}

@interface WCGChatPlate : UIView
@property(nonatomic,strong) UIVisualEffectView *blur;
@property(nonatomic,strong) UIView *fill;
@property(nonatomic,strong) UIImageView *rim;
@property(nonatomic,strong) UIViewPropertyAnimator *blurAnimator;
- (void)refresh;
@end
@implementation WCGChatPlate
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.accessibilityElementsHidden = YES;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.12;
        self.layer.shadowRadius = 10;
        self.layer.shadowOffset = CGSizeMake(0, 3);
        _blur = [[UIVisualEffectView alloc] initWithEffect:nil];
        _blur.userInteractionEnabled = NO;
        _blur.clipsToBounds = YES;
        _blur.layer.cornerCurve = kCACornerCurveContinuous;
        [self addSubview:_blur];
        _fill = [UIView new];
        _fill.userInteractionEnabled = NO;
        [self addSubview:_fill];
        _rim = WCArtwork(WCRimStart, WCRimEnd, 32);
        _rim.userInteractionEnabled = NO;
        [self addSubview:_rim];
    }
    return self;
}
- (void)dealloc { WCStopBlurAnimator(self.blurAnimator); }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat radius = CGRectGetHeight(self.bounds) * 0.5;
    self.blur.frame = self.bounds;
    self.blur.layer.cornerRadius = radius;
    self.fill.frame = self.bounds;
    self.fill.layer.cornerRadius = radius;
    self.rim.frame = CGRectInset(self.bounds, -2, -2);
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius].CGPath;
}
- (void)refresh {
    BOOL solid = UIAccessibilityIsReduceTransparencyEnabled();
    CGFloat opacity = solid ? 1 : 1 - WCValue(WCTransparency);
    CGFloat fraction = MIN(1, WCValue(WCBlur) * opacity * 1.4);
    if (!self.blurAnimator || self.blurAnimator.state != UIViewAnimatingStateActive) {
        WCStopBlurAnimator(self.blurAnimator);
        UIVisualEffectView *blurView = self.blur;
        blurView.effect = nil;
        UIViewPropertyAnimator *animator = [[UIViewPropertyAnimator alloc] initWithDuration:1 curve:UIViewAnimationCurveLinear animations:^{
            blurView.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
        }];
        animator.pausesOnCompletion = YES;
        [animator pauseAnimation];
        self.blurAnimator = animator;
    }
    if (self.blurAnimator.fractionComplete != fraction) self.blurAnimator.fractionComplete = fraction;
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    UIColor *neutral = [UIColor colorWithWhite:dark ? 0.12 : 1 alpha:1];
    self.fill.backgroundColor = [neutral colorWithAlphaComponent:solid ? 1 : opacity * opacity];
    self.rim.alpha = opacity;
    self.blur.hidden = solid || fraction == 0;
}
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self refresh];
}
@end

static char WCGInputPlateKey, WCGBackPlateKey, WCGTitlePlateKey, WCGRightPlateKey;

static WCGChatPlate *WCGPlateOn(UIView *owner, const void *key, UIView *below, CGRect frame) {
    WCGChatPlate *plate = objc_getAssociatedObject(owner, key);
    if (!plate) {
        plate = [[WCGChatPlate alloc] initWithFrame:frame];
        objc_setAssociatedObject(owner, key, plate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL empty = CGRectIsEmpty(frame) || !below || !below.superview;
    if (plate.hidden != empty) plate.hidden = empty;
    if (empty) return plate;
    UIView *parent = below.superview;
    NSArray<UIView *> *siblings = parent.subviews;
    NSUInteger index = [siblings indexOfObjectIdenticalTo:below];
    if (plate.superview != parent || index == 0 || siblings[index - 1] != plate)
        [parent insertSubview:plate belowSubview:below];
    if (!CGRectEqualToRect(plate.frame, frame)) plate.frame = frame;
    [plate refresh];
    return plate;
}
static void WCGHidePlate(UIView *owner, const void *key) {
    WCGChatPlate *plate = objc_getAssociatedObject(owner, key);
    if (plate && !plate.hidden) plate.hidden = YES;
}

@interface WCGInputState : NSObject
@property(nonatomic,strong) NSMapTable<UIView *, NSNumber *> *hidden;
@property(nonatomic,strong) UIColor *toolColor;
@property(nonatomic) BOOL colorRecorded;
@end
@implementation WCGInputState
@end
static char WCGInputStateKey;

static void WCGLayoutChatInput(UIView *tool) {
    WCGRegisterChatHost(tool);
    WCGInputState *state = objc_getAssociatedObject(tool, &WCGInputStateKey);
    UIView *bar = nil;
    Ivar ivar = class_getInstanceVariable(tool.class, "_toolView");
    if (ivar) {
        id candidate = object_getIvar(tool, ivar);
        if ([candidate isKindOfClass:UIView.class]) bar = candidate;
    }
    // On 8.0.79 _toolView can span the whole input area; the visible strip is
    // the union of the text view and the tool buttons, so size the plate to it.
    CGRect strip = CGRectNull;
    if (bar) {
        for (NSString *name in @[@"_textView", @"_inputModeChangeButton", @"_expressionButton", @"_attachmentButton", @"_recordButton", @"_sendButton", @"_fullScreenButton"]) {
            Ivar field = class_getInstanceVariable(tool.class, name.UTF8String);
            if (!field) continue;
            id candidate = object_getIvar(tool, field);
            if (![candidate isKindOfClass:UIView.class]) continue;
            UIView *part = candidate;
            if (part.hidden || part.alpha < 0.01 || CGRectIsEmpty(part.frame) || !part.superview) continue;
            CGRect frame = [tool convertRect:part.bounds fromView:part];
            strip = CGRectIsNull(strip) ? frame : CGRectUnion(strip, frame);
        }
    }
    if (!WCGChatFeatureOn(WCChatInputEnabled) || !bar || CGRectIsNull(strip)) {
        if (state) {
            for (UIView *view in state.hidden) view.hidden = [state.hidden objectForKey:view].boolValue;
            [state.hidden removeAllObjects];
            if (state.colorRecorded) { bar.backgroundColor = state.toolColor; state.colorRecorded = NO; }
        }
        WCGHidePlate(tool, &WCGInputPlateKey);
        return;
    }
    if (!state) {
        state = [WCGInputState new];
        state.hidden = [NSMapTable weakToStrongObjectsMapTable];
        objc_setAssociatedObject(tool, &WCGInputStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGRect stripInBar = [bar convertRect:strip fromView:tool];
    for (UIView *view in bar.subviews) {
        BOOL backdrop = (view.class == UIView.class || [view isKindOfClass:UIVisualEffectView.class]) &&
                        CGRectContainsRect(CGRectInset(view.frame, -1, -1), stripInBar);
        if (backdrop) {
            if (![state.hidden objectForKey:view]) [state.hidden setObject:@(view.hidden) forKey:view];
            if (!view.hidden) view.hidden = YES;
        }
    }
    if (!state.colorRecorded) { state.toolColor = bar.backgroundColor; state.colorRecorded = YES; }
    if (bar.backgroundColor) bar.backgroundColor = UIColor.clearColor;
    WCGPlateOn(tool, &WCGInputPlateKey, bar, CGRectInset(strip, -8, -6));
}
@interface WCGNavState : NSObject
@property(nonatomic,strong) NSMapTable<UIView *, NSNumber *> *hidden;
@property(nonatomic) BOOL applied;
@property(nonatomic) BOOL blurHiddenRecorded;
@property(nonatomic) BOOL blurHiddenOriginal;
@end
@implementation WCGNavState
@end
static char WCGNavStateKey;

@interface WCGNavBarCompat : UINavigationBar
@property(nonatomic) BOOL customBlurEffectHidden;
@property(nonatomic,strong) UIView *effectSubview;
- (UIViewController *)currentViewController;
- (UIView *)navigationContentView;
@end

static BOOL WCGBarIsChat(UIView *bar) {
    Class chatClass = NSClassFromString(@"BaseMsgContentViewController");
    if (!chatClass) return NO;
    UIViewController *controller = nil;
    if ([bar respondsToSelector:@selector(currentViewController)])
        controller = ((WCGNavBarCompat *)bar).currentViewController;
    if (![controller isKindOfClass:UIViewController.class]) {
        controller = nil;
        for (UIResponder *responder = bar.nextResponder; responder; responder = responder.nextResponder)
            if ([responder isKindOfClass:UIViewController.class]) { controller = (UIViewController *)responder; break; }
    }
    return [controller isKindOfClass:chatClass];
}

static UIView *WCGDirectChild(UIView *ancestor, UIView *view) {
    UIView *child = view;
    while (child && child.superview && child.superview != ancestor) child = child.superview;
    return (child && child.superview == ancestor) ? child : nil;
}

static void WCGCollectControls(UIView *view, NSMutableArray<UIView *> *buttons, NSMutableArray<UILabel *> *labels) {
    for (UIView *child in view.subviews) {
        if (child.hidden || child.alpha < 0.01 || CGRectIsEmpty(child.frame)) continue;
        if ([child isKindOfClass:UIControl.class] ||
            [NSStringFromClass(child.class) rangeOfString:@"Button" options:NSCaseInsensitiveSearch].location != NSNotFound) { [buttons addObject:child]; continue; }
        if ([child isKindOfClass:UILabel.class]) [labels addObject:(UILabel *)child];
        WCGCollectControls(child, buttons, labels);
    }
}

static CGRect WCGPillFrame(CGRect target, CGFloat extraWidth, CGFloat minWidth) {
    CGFloat height = 40;
    CGFloat width = MAX(CGRectGetWidth(target) + extraWidth, minWidth);
    return CGRectMake(CGRectGetMidX(target) - width / 2, CGRectGetMidY(target) - height / 2, width, height);
}

static void WCGLayoutChatNav(UIView *barView) {
    WCGRegisterChatHost(barView);
    UINavigationBar *bar = (UINavigationBar *)barView;
    WCGNavState *state = objc_getAssociatedObject(bar, &WCGNavStateKey);
    BOOL chat = WCGBarIsChat(bar);
    BOOL navOn = chat && WCGChatFeatureOn(WCChatNavEnabled);
    BOOL titleOn = chat && WCGChatFeatureOn(WCChatTitleEnabled);
    if (!navOn && !titleOn) {
        if (state && state.applied) {
            for (UIView *view in state.hidden) view.hidden = [state.hidden objectForKey:view].boolValue;
            [state.hidden removeAllObjects];
            if (state.blurHiddenRecorded && [bar respondsToSelector:@selector(setCustomBlurEffectHidden:)])
                ((WCGNavBarCompat *)bar).customBlurEffectHidden = state.blurHiddenOriginal;
            state.applied = NO;
        }
        WCGHidePlate(bar, &WCGBackPlateKey);
        WCGHidePlate(bar, &WCGTitlePlateKey);
        WCGHidePlate(bar, &WCGRightPlateKey);
        return;
    }
    if (!state) {
        state = [WCGNavState new];
        state.hidden = [NSMapTable weakToStrongObjectsMapTable];
        objc_setAssociatedObject(bar, &WCGNavStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!state.applied) {
        state.applied = YES;
        if ([bar respondsToSelector:@selector(customBlurEffectHidden)] && [bar respondsToSelector:@selector(setCustomBlurEffectHidden:)]) {
            state.blurHiddenOriginal = ((WCGNavBarCompat *)bar).customBlurEffectHidden;
            state.blurHiddenRecorded = YES;
            ((WCGNavBarCompat *)bar).customBlurEffectHidden = YES;
        }
        NSMutableArray<UIView *> *backdrops = [NSMutableArray array];
        if ([bar respondsToSelector:@selector(effectSubview)]) {
            UIView *effect = ((WCGNavBarCompat *)bar).effectSubview;
            if ([effect isKindOfClass:UIView.class]) [backdrops addObject:effect];
        }
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithArray:bar.subviews];
        while (stack.count) {
            UIView *view = stack.lastObject;
            [stack removeLastObject];
            if ([view isKindOfClass:WCGChatPlate.class]) continue;
            if ([view isKindOfClass:UIVisualEffectView.class]) [backdrops addObject:view];
            [stack addObjectsFromArray:view.subviews];
        }
        for (UIView *view in bar.subviews) {
            NSString *name = NSStringFromClass(view.class);
            BOOL fullSize = CGRectGetWidth(view.frame) >= CGRectGetWidth(bar.bounds) - 1 &&
                            CGRectGetHeight(view.frame) >= CGRectGetHeight(bar.bounds) * 0.8;
            if ([name isEqualToString:@"_UIBarBackground"] ||
                (fullSize && ![name isEqualToString:@"_UINavigationBarContentView"] && ![view isKindOfClass:UIControl.class]))
                [backdrops addObject:view];
        }
        for (UIView *view in backdrops) {
            if (![state.hidden objectForKey:view]) [state.hidden setObject:@(view.hidden) forKey:view];
            if (!view.hidden) view.hidden = YES;
        }
    }
    // Scan the whole bar: on 8.0.79 some chat buttons (e.g. the "..." more
    // button) live outside the navigation content view.
    UIView *content = bar;
    if (CGRectIsEmpty(content.bounds)) {
        WCGHidePlate(bar, &WCGBackPlateKey);
        WCGHidePlate(bar, &WCGTitlePlateKey);
        WCGHidePlate(bar, &WCGRightPlateKey);
        return;
    }
    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    WCGCollectControls(content, buttons, labels);
    CGFloat width = CGRectGetWidth(content.bounds);
    UIView *back = nil;
    CGRect backFrame = CGRectNull;
    UIView *rightmost = nil;
    CGRect rightUnion = CGRectNull;
    for (UIView *button in buttons) {
        CGRect frame = [content convertRect:button.bounds fromView:button];
        CGFloat midX = CGRectGetMidX(frame);
        if (midX < width * 0.3) {
            if (!back || CGRectGetMinX(frame) < CGRectGetMinX(backFrame)) { back = button; backFrame = frame; }
        } else if (midX > width * 0.65) {
            rightUnion = CGRectIsNull(rightUnion) ? frame : CGRectUnion(rightUnion, frame);
            if (!rightmost || CGRectGetMaxX(frame) > CGRectGetMaxX([content convertRect:rightmost.bounds fromView:rightmost])) rightmost = button;
        }
    }
    if (navOn && back) {
        UIView *below = WCGDirectChild(content, back);
        if (below) WCGPlateOn(bar, &WCGBackPlateKey, below, WCGPillFrame(backFrame, 18, 52));
        else WCGHidePlate(bar, &WCGBackPlateKey);
    } else WCGHidePlate(bar, &WCGBackPlateKey);
    if (navOn && rightmost && !CGRectIsNull(rightUnion)) {
        UIView *below = WCGDirectChild(content, rightmost);
        if (below) WCGPlateOn(bar, &WCGRightPlateKey, below, WCGPillFrame(rightUnion, 20, 52));
        else WCGHidePlate(bar, &WCGRightPlateKey);
    } else WCGHidePlate(bar, &WCGRightPlateKey);
    UIView *title = nil;
    CGRect titleFrame = CGRectNull;
    UIView *titleView = bar.topItem.titleView;
    if ([titleView isKindOfClass:UIView.class] && [titleView isDescendantOfView:content] && !titleView.hidden && titleView.alpha >= 0.01 && !CGRectIsEmpty(titleView.frame)) {
        title = titleView;
        // A custom title view is often wider than the nickname itself; hug the
        // label inside it when there is one.
        NSMutableArray<UILabel *> *inner = [NSMutableArray array];
        NSMutableArray<UIView *> *unused = [NSMutableArray array];
        WCGCollectControls(titleView, unused, inner);
        for (UILabel *label in inner) {
            if (!label.text.length) continue;
            title = label;
            titleFrame = [content convertRect:label.bounds fromView:label];
            if (CGRectGetWidth(titleFrame) > 200 && label.font) {
                CGSize text = [label.text sizeWithAttributes:@{NSFontAttributeName: label.font}];
                titleFrame = CGRectMake(CGRectGetMidX(titleFrame) - text.width / 2, CGRectGetMinY(titleFrame), text.width, CGRectGetHeight(titleFrame));
            }
            break;
        }
        if (title == titleView) titleFrame = [content convertRect:titleView.bounds fromView:titleView];
    }
    if (!title) {
        CGFloat centerX = width / 2;
        CGFloat bestDistance = CGFLOAT_MAX;
        for (UILabel *label in labels) {
            if (!label.text.length) continue;
            CGRect frame = [content convertRect:label.bounds fromView:label];
            CGFloat midX = CGRectGetMidX(frame);
            if (midX <= width * 0.3 || midX >= width * 0.7) continue;
            CGFloat distance = fabs(midX - centerX);
            if (distance < bestDistance) { bestDistance = distance; title = label; }
        }
    }
    if (titleOn && title) {
        UIView *below = WCGDirectChild(content, title);
        CGRect frame = CGRectIsNull(titleFrame) ? [content convertRect:title.bounds fromView:title] : titleFrame;
        if (below) WCGPlateOn(bar, &WCGTitlePlateKey, below, WCGPillFrame(frame, 24, 0));
        else WCGHidePlate(bar, &WCGTitlePlateKey);
    } else WCGHidePlate(bar, &WCGTitlePlateKey);
}

static void WCRefresh(void) {
    for (UIView *bar in WCBars.allObjects) WCLayout(bar);
    for (UIView *host in WCGChatHosts.allObjects) {
        if ([host isKindOfClass:NSClassFromString(@"MMInputToolView")]) WCGLayoutChatInput(host);
        else if ([host isKindOfClass:NSClassFromString(@"MMUINavigationBar")]) WCGLayoutChatNav(host);
    }
}
static void WCRefreshAfterActivation(void) {
    for (UIView *bar in WCBars.allObjects) {
        WCGlassState *state = objc_getAssociatedObject(bar,&WCStateKey);
        if (!state.wash) continue;
        // Foregrounding can replace the backdrop even when the animator's fraction is unchanged.
        WCInvalidateBlur(state);
        WCLayout(bar);
    }
}

@interface UIView (WCGlassEntry)
- (void)wc_openGlass:(UILongPressGestureRecognizer *)gesture;
@end
@implementation UIView (WCGlassEntry)
- (void)wc_openGlass:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || !self.window) return;
    UIViewController *top = self.window.rootViewController;
    while (top) {
        if (top.presentedViewController) top = top.presentedViewController;
        else if ([top isKindOfClass:UITabBarController.class]) top = ((UITabBarController *)top).selectedViewController;
        else if ([top isKindOfClass:UINavigationController.class]) top = ((UINavigationController *)top).visibleViewController;
        else break;
    }
    if (top && ![top isKindOfClass:WCGlassSettings.class]) [top.navigationController pushViewController:[WCGlassSettings new] animated:YES];
}
@end

%hook MMUINavigationController
- (void)pushViewController:(UIViewController *)controller animated:(BOOL)animated {
    UINavigationController *destination = WCGRewardDestination(controller);
    if (destination && destination != (id)self) {
        [destination pushViewController:controller animated:animated];
        return;
    }
    %orig;
}
%end

static void WCConnectBar(UIView *bar) {
    if (objc_getAssociatedObject(bar,&WCBarSnapshotKey)) { WCLayout(bar); return; }
    if (bar.window) WCInvalidateBlur(objc_getAssociatedObject(bar,&WCStateKey));
    if (!WCBars) WCBars = [NSHashTable weakObjectsHashTable];
    [WCBars addObject:bar];
    if (!objc_getAssociatedObject(bar,&WCGestureKey)) {
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:bar action:@selector(wc_openGlass:)];
        hold.numberOfTouchesRequired = 2;
        hold.minimumPressDuration = 0.55;
        [bar addGestureRecognizer:hold];
        objc_setAssociatedObject(bar,&WCGestureKey,hold,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    WCLayout(bar);
}
static UIView *WCPrepareBarSnapshot(UIView *view, UIView *bar) {
    if (!view || view == bar || CGRectIsEmpty(bar.bounds)) return view;
    if (![NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] || !WCSettingsMethodsAreLocal()) return view;
    WCTabBarView *custom = [bar isKindOfClass:NSClassFromString(@"WCTabBarView")] ? (WCTabBarView *)bar : nil;
    // Preserve WeChat's fresh item/badge copies; only style its known transition view shapes.
    if (custom ? ![view isKindOfClass:NSClassFromString(@"WCTabBarView")] : view.class != UIView.class) return view;
    if (custom && (![custom respondsToSelector:@selector(tabBarItemCount)] ||
                   ![custom respondsToSelector:@selector(selectedIndex)])) return view;
    UITabBar *system = custom ? nil : (UITabBar *)bar;
    WCBarSnapshotContext *context = [WCBarSnapshotContext new];
    context.insets = WCGBarInsets(bar.safeAreaInsets,bar.window);
    context.itemCount = custom ? MAX(0,custom.tabBarItemCount) : system.items.count;
    context.selectedIndex = custom ? custom.selectedIndex : [system.items indexOfObjectIdenticalTo:system.selectedItem];
    objc_setAssociatedObject(view,&WCBarSnapshotKey,context,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.overrideUserInterfaceStyle = bar.traitCollection.userInterfaceStyle;
    view.semanticContentAttribute = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ? UISemanticContentAttributeForceRightToLeft : UISemanticContentAttributeForceLeftToRight;
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
    // A transition view must be ready before attachment; the real bar may stay hidden throughout.
    WCLayout(view);
    return view;
}
static UIImage *WCCaptureCompositedBar(UIView *bar) {
    if (![NSThread isMainThread] || ![NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] || !WCSettingsMethodsAreLocal()) return nil;
    if (![bar isKindOfClass:NSClassFromString(@"WCTabBarView")] && ![bar isKindOfClass:NSClassFromString(@"MMTabBar")]) return nil;
    if (!objc_getAssociatedObject(bar,&WCStateKey) && !objc_getAssociatedObject(bar,&WCNativeBridgeKey)) return nil;
    UIWindow *window = bar.window;
    if (!window || CGRectIsEmpty(bar.bounds)) return nil;
    for (UIView *ancestor = bar; ancestor; ancestor = ancestor.superview) {
        if (ancestor.hidden || ancestor.alpha <= 0) return nil;
    }
    CGRect rect = [bar convertRect:bar.bounds toView:window];
    if (CGRectIsEmpty(rect) || !CGRectContainsRect(window.bounds,rect)) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = window.screen.scale;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:rect.size format:format];
    __block BOOL drawn = NO;
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        // CUtility's default CALayer render loses backdrop filters; include the live window hierarchy.
        drawn = [window drawViewHierarchyInRect:CGRectOffset(window.bounds,-rect.origin.x,-rect.origin.y) afterScreenUpdates:NO];
    }];
    return drawn ? image : nil;
}
static char WCPreparedTabBarImageKey, WCSidebarCompositionKey;
static char WCPreparedHomePageKey, WCSidebarPageKey;

// The animator moves a single image of Home. A settled window frame already
// contains the list, the backdrop sampled by the capsule, and the bottom inset.
static UIImage *WCGVisibleHomePage(UIView *bar, UIView *home) {
    if (![bar isKindOfClass:UIView.class]) return nil;
    WCGlassState *state = objc_getAssociatedObject(bar,&WCStateKey);
    UIWindow *window = bar.window;
    if (![NSThread isMainThread] || !state.wash || !window || CGRectIsEmpty(window.bounds) ||
        ![NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] || !WCSettingsMethodsAreLocal()) return nil;
    if (home && home.window != window) return nil;
    for (UIView *v = bar; v; v = v.superview) if (v.hidden || v.alpha <= 0.01) return nil;
    CGRect plate = [state.plate convertRect:state.plate.bounds toView:window];
    if (CGRectIsEmpty(plate) || !CGRectContainsRect(window.bounds,plate)) return nil;
    UIView *hit = [window hitTest:CGPointMake(CGRectGetMidX(plate),CGRectGetMidY(plate)) withEvent:nil];
    BOOL visibleCopy = home && objc_getAssociatedObject(bar,&WCBarSnapshotKey) &&
                       [bar isDescendantOfView:home] && [hit isDescendantOfView:home];
    // UIKit can suspend hit testing during an interactive transition.
    if (hit && ![hit isDescendantOfView:bar] && !visibleCopy) return nil;
    if (home) {
        UIView *content = [window hitTest:CGPointMake(CGRectGetMidX(window.bounds),CGRectGetMidY(window.bounds)) withEvent:nil];
        if (content && ![content isDescendantOfView:home]) return nil;
        for (UIView *v = home; v; v = v.superview) if (v.hidden || v.alpha <= 0.01) return nil;
    }
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = window.screen.scale;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:window.bounds.size format:format];
    __block BOOL drawn = NO;
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        drawn = [window drawViewHierarchyInRect:(CGRect){CGPointZero,window.bounds.size} afterScreenUpdates:NO];
    }];
    return drawn ? image : nil;
}

static UIImage *WCGPageBeforeSwap(UIView *bar, id transition) {
    SEL selector = NSSelectorFromString(@"destinationViewController");
    if (![transition respondsToSelector:selector]) return nil;
    UIViewController *destination = ((id (*)(id,SEL))objc_msgSend)(transition,selector);
    if ([destination isKindOfClass:UINavigationController.class]) destination = ((UINavigationController *)destination).topViewController;
    if (![destination isKindOfClass:NSClassFromString(@"ChatBotTransitionBaseViewController")] &&
        ![destination isKindOfClass:NSClassFromString(@"ChatBotBrandBaseVoIPViewController")]) return nil;
    return WCGVisibleHomePage(bar,nil);
}

static UIImage *WCGPageForSidebar(id<UIViewControllerContextTransitioning> context, UITabBarController *tabs) {
    if (![NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] || !WCSettingsMethodsAreLocal()) return nil;
    UIViewController *from = [context viewControllerForKey:UITransitionContextFromViewControllerKey];
    UITabBarController *sourceTabs = [from isKindOfClass:UITabBarController.class] ? (UITabBarController *)from : from.tabBarController;
    UITabBarController *owner = sourceTabs ?: tabs;
    SEL active = NSSelectorFromString(@"activeNavigationTransition");
    id transition = [owner respondsToSelector:active] ? ((id (*)(id,SEL))objc_msgSend)(owner,active) : nil;
    if (transition) {
        UIImage *page = objc_getAssociatedObject(transition,&WCPreparedHomePageKey);
        if (page) return page;
    }
    if (!from.viewIfLoaded.window) return nil;
    SEL live = NSSelectorFromString(@"tabBarView");
    UIView *bar = [owner respondsToSelector:live] ? ((id (*)(id,SEL))objc_msgSend)(owner,live) : owner.tabBar;
    UIImage *page = WCGVisibleHomePage(bar,from.viewIfLoaded);
    SEL snapshot = NSSelectorFromString(@"snapshot");
    if (!page && [transition respondsToSelector:snapshot]) {
        UIView *copy = ((id (*)(id,SEL))objc_msgSend)(transition,snapshot);
        if ([copy isKindOfClass:UIView.class] && objc_getAssociatedObject(copy,&WCBarSnapshotKey))
            page = WCGVisibleHomePage(copy,from.viewIfLoaded);
    }
    return page;
}

static BOOL WCGPageFits(UIImage *page, CGFloat width, CGFloat height) {
    return page && width > 0 && height > 0 && fabs(page.size.width-width)*page.scale < 1 &&
           fabs(page.size.height-height)*page.scale < 1;
}


@interface WCTabBarController : UITabBarController
@property(nonatomic,readonly) UIView *tabBarView;
@end

%hook WCTabBarController
- (void)prepareTabBarForTransition:(id)transition {
    // The live bar still has its settled backdrop before WeChat swaps in its copies.
    UIView *bar = [(id)self respondsToSelector:@selector(tabBarView)] ? self.tabBarView : nil;
    UIImage *page = WCGPageBeforeSwap(bar,transition);
    UIImage *image = WCCaptureCompositedBar(bar);
    %orig;
    if (transition) {
        objc_setAssociatedObject(transition,&WCPreparedHomePageKey,page,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(transition,&WCPreparedTabBarImageKey,image,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}
%end

static UIImage *WCCaptureSidebarBar(UITabBarController *controller, UIView *requestedBar) {
    SEL active = NSSelectorFromString(@"activeNavigationTransition");
    SEL target = NSSelectorFromString(@"transitionTabBarView");
    SEL visible = NSSelectorFromString(@"snapshot");
    if ([controller respondsToSelector:active]) {
        id transition = ((id (*)(id,SEL))objc_msgSend)(controller,active);
        UIImage *prepared = objc_getAssociatedObject(transition,&WCPreparedTabBarImageKey);
        if (prepared && [NSUserDefaults.standardUserDefaults boolForKey:WCEnabled] &&
            (!requestedBar || ([transition respondsToSelector:target] &&
             ((id (*)(id,SEL))objc_msgSend)(transition,target) == requestedBar))) return prepared;
        if (requestedBar && [transition respondsToSelector:target] && [transition respondsToSelector:visible] &&
            ((id (*)(id,SEL))objc_msgSend)(transition,target) == requestedBar) {
            // WeChat returns the detached copy through tabBar; its other copy is visible on Home.
            UIView *source = ((id (*)(id,SEL))objc_msgSend)(transition,visible);
            UIImage *image = WCCaptureCompositedBar(source);
            if (image) return image;
        }
    }
    return WCCaptureCompositedBar(requestedBar);
}
%hook CUtility
+ (UIImage *)snapshotForUIView:(UIView *)view opaque:(BOOL)opaque checkCustomImpl:(BOOL)checkCustomImpl renderWithLayer:(BOOL)renderWithLayer {
    UIImage *image = objc_getAssociatedObject(view,&WCCompositedSnapshotKey) ?: WCCaptureCompositedBar(view);
    return image ?: %orig;
}
%end

%hook ChatBotPushAnimator
- (void)animateTransition:(id<UIViewControllerContextTransitioning>)transition {
    UIViewController *controller = [transition viewControllerForKey:UITransitionContextToViewControllerKey];
    UITabBarController *tabs = controller.tabBarController;
    UIView *bar = (UIView *)tabs.tabBar;
    UIImage *image = WCCaptureSidebarBar(tabs,bar);
    NSThread *thread = NSThread.currentThread;
    UIImage *page = WCGPageForSidebar(transition,tabs);
    UIImage *outerPage = objc_getAssociatedObject(thread,&WCSidebarPageKey);
    objc_setAssociatedObject(thread,&WCSidebarPageKey,page,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIImage *outerImage = objc_getAssociatedObject(thread,&WCSidebarCompositionKey);
    objc_setAssociatedObject(thread,&WCSidebarCompositionKey,image,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIImage *previous = objc_getAssociatedObject(bar,&WCCompositedSnapshotKey);
    if (bar) objc_setAssociatedObject(bar,&WCCompositedSnapshotKey,image,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // WeChat hides Home before requesting the bar image; retain this frame only for that call.
    @try { %orig; }
    @finally {
        if (bar) objc_setAssociatedObject(bar,&WCCompositedSnapshotKey,previous,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(thread,&WCSidebarPageKey,outerPage,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(thread,&WCSidebarCompositionKey,outerImage,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}
%end

%hook ChatBotTransitionAnimatorHelper
+ (UIImage *)buildFakeSnapshotImageWithContent:(UIImage *)content navBarSnapshot:(UIImage *)nav
                                   navBarFrame:(CGRect)frame tabBarSnapshot:(UIImage *)tab
                                     pageWidth:(CGFloat)width pageHeight:(CGFloat)height {
    UIImage *page = objc_getAssociatedObject(NSThread.currentThread,&WCSidebarPageKey);
    if (WCGPageFits(page,width,height)) return page;
    // WeChat also calls the compositor when it skipped the individual tab-bar snapshot.
    UIImage *prepared = objc_getAssociatedObject(NSThread.currentThread,&WCSidebarCompositionKey);
    return %orig(content,nav,frame,prepared ?: tab,width,height);
}
%end

%hook WCTabBarView
- (void)didMoveToWindow { %orig; WCConnectBar((UIView *)self); }
- (void)layoutSubviews { %orig; WCLayout((UIView *)self); }
- (void)setSelectedIndex:(NSUInteger)index { %orig; WCLayout((UIView *)self); }
- (UIView *)snapshotViewAfterScreenUpdates:(BOOL)afterUpdates {
    return WCPrepareBarSnapshot(%orig, (UIView *)self);
}
%end

%hook MMTabBar
- (void)didMoveToWindow { %orig; WCConnectBar((UIView *)self); }
- (void)layoutSubviews { %orig; WCLayout((UITabBar *)self); }
- (void)setSelectedItem:(UITabBarItem *)item { %orig; WCLayout((UITabBar *)self); }
- (UIView *)snapshotViewAfterScreenUpdates:(BOOL)afterUpdates {
    return WCPrepareBarSnapshot(%orig, (UIView *)self);
}
%end

%hook MMInputToolView
- (void)layoutSubviews { %orig; WCGLayoutChatInput((UIView *)self); }
%end

%hook MMUINavigationBar
- (void)layoutSubviews { %orig; WCGLayoutChatNav((UIView *)self); }
%end

static BOOL WCRegisterSettings(void) {
    static BOOL registered;
    if (registered) return YES;
    Class cls = NSClassFromString(@"WCPluginsMgr");
    SEL shared = NSSelectorFromString(@"sharedInstance");
    if (![cls respondsToSelector:shared]) return NO;
    id manager = ((id (*)(id,SEL))objc_msgSend)(cls,shared);
    SEL add = NSSelectorFromString(@"registerControllerWithTitle:version:controller:");
    if (![manager respondsToSelector:add]) return NO;
    ((void (*)(id,SEL,id,id,id))objc_msgSend)(manager,add,@"微信底栏玻璃",WCGVersion,NSStringFromClass(WCGlassSettings.class));
    registered = YES;
    return YES;
}

@protocol WCGSettingsSection <NSObject>
+ (instancetype)defaultSection;
- (void)addCell:(id)cell;
@end
@protocol WCGSettingsCell <NSObject>
+ (instancetype)normalCellForSel:(SEL)selector target:(id)target title:(NSString *)title;
@end
@protocol WCGSettingsTable <NSObject>
- (NSArray *)getAllSections;
- (void)insertSection:(id)section At:(unsigned int)index;
- (void)removeSectionAt:(NSUInteger)index;
- (UITableView *)getTableView;
@end

static char WCGSettingsSectionKey;

%hook NewSettingViewController
- (void)reloadTableData {
    %orig;
    Ivar ivar = class_getInstanceVariable(object_getClass(self),"m_tableViewMgr");
    id<WCGSettingsTable> manager = ivar ? object_getIvar(self,ivar) : nil;
    if (![manager respondsToSelector:@selector(getAllSections)] ||
        ![manager respondsToSelector:@selector(insertSection:At:)] ||
        ![manager respondsToSelector:@selector(removeSectionAt:)] ||
        ![manager respondsToSelector:@selector(getTableView)]) return;
    id section = objc_getAssociatedObject(manager,&WCGSettingsSectionKey);
    NSArray *sections = [manager getAllSections];
    NSUInteger index = section && sections ? [sections indexOfObjectIdenticalTo:section] : NSNotFound;
    BOOL collected = WCRegisterSettings();
    if (!collected && index == 0) return;
    if (index != NSNotFound) [manager removeSectionAt:index];
    if (!collected) {
        if (!section) {
            Class<WCGSettingsSection> sectionsClass = NSClassFromString(@"WCTableViewSectionManager");
            Class<WCGSettingsCell> cellsClass = NSClassFromString(@"WCTableViewCellManager");
            if (![sectionsClass respondsToSelector:@selector(defaultSection)] ||
                ![cellsClass respondsToSelector:@selector(normalCellForSel:target:title:)]) return;
            section = [sectionsClass defaultSection];
            id cell = [cellsClass normalCellForSel:@selector(wcg_showTabGlassSettings) target:self title:@"微信底栏玻璃"];
            if (![section respondsToSelector:@selector(addCell:)] || !cell) return;
            [section addCell:cell];
            objc_setAssociatedObject(manager,&WCGSettingsSectionKey,section,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [manager insertSection:section At:0];
    } else if (index == NSNotFound) return;
    [[manager getTableView] reloadData];
}
%new
- (void)wcg_showTabGlassSettings {
    UINavigationController *nav = [(UIViewController *)self navigationController];
    if (![nav.topViewController isKindOfClass:WCGlassSettings.class]) [nav pushViewController:[WCGlassSettings new] animated:YES];
}
%end

%group WCGNativeDesign
%hook UITabBar
+ (Class)_visualProviderClassForTabBar:(UITabBar *)bar {
    if (![bar isKindOfClass:WCGNativeTabBar.class]) return %orig;
    // The factory selects the floating provider directly, without global UIKit design flags.
    Class factory = NSClassFromString(@"_UITabBarVisualProviderFactory");
    SEL sel = NSSelectorFromString(@"visualProviderClassForIdiom:");
    if ([factory respondsToSelector:sel]) {
        Class cls = ((Class (*)(id, SEL, NSInteger))objc_msgSend)(factory, sel, 0);
        if (cls) return cls;
    }
    return %orig;
}
%end
%end

%ctor {
    struct kinfo_proc process = {0};
    int keys[] = {CTL_KERN,KERN_PROC,KERN_PROC_PID,getpid()};
    size_t length = sizeof(process);
    if (sysctl(keys,4,&process,&length,NULL,0) == 0 && (process.kp_proc.p_flag & P_TRACED)) return;
    if (@available(iOS 26.0,*)) {
        %init(WCGNativeDesign);
    }
    %init;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        WCRefreshAfterActivation();
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{ WCRegisterSettings(); });
}
