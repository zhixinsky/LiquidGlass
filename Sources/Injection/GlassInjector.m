//
//  GlassInjector.m
//  LiquidGlass for Douyin & WeChat
//
//  注入层实现：只做两件不破坏功能的事——给 UITabBar / UINavigationBar 加玻璃背景，
//  以及按 config.json 的开关决定是否加。页面级布局改动留给后续按真实类名接线。
//

#import "GlassInjector.h"

#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kLGWeChatBundleID = @"com.tencent.xin";
static NSString *const kLGDouyinBundleID = @"com.ss.iphone.ugc.Aweme";
static NSString *const kLGConfigRelativePath = @"Library/Application Support/LiquidGlass/config.json";

static char kLGGlassViewKey;
static char kLGOriginalStateKey;

#pragma mark - 配置

/// 读容器里的 config.json，按 mtime 缓存；没有配置时按全开处理
BOOL LGLiquidGlassEnabled(NSString *pageID) {
    static NSDictionary *cachedConfig;
    static NSTimeInterval cachedStamp;
    static NSLock *configLock;

    static dispatch_once_t once;
    dispatch_once(&once, ^{ configLock = [NSLock new]; });
    [configLock lock];

    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:kLGConfigRelativePath];
    NSDate *mtime = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL][NSFileModificationDate];
    NSTimeInterval stamp = mtime ? mtime.timeIntervalSince1970 : 0;
    if (!cachedConfig || stamp != cachedStamp) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        NSDictionary *config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        cachedConfig = [config isKindOfClass:[NSDictionary class]] ? config : @{};
        cachedStamp = stamp;
    }

    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
    id apps = cachedConfig[@"apps"];
    NSDictionary *app = [apps isKindOfClass:[NSDictionary class]] ? apps[bundleID] : nil;
    BOOL enabled = YES;
    if ([app isKindOfClass:[NSDictionary class]]) {
        enabled = app[@"enabled"] ? [app[@"enabled"] boolValue] : YES;
        NSDictionary *pages = app[@"pages"];
        // pageID 为 nil 时只按 App 级开关判断
        if (enabled && pageID && [pages isKindOfClass:[NSDictionary class]] && pages[pageID]) {
            enabled = [pages[pageID] boolValue];
        }
    }
    [configLock unlock];
    return enabled;
}

static BOOL LGAppGlassEnabled(void) {
    return LGLiquidGlassEnabled(nil);
}

static BOOL LGIsTargetApp(void) {
    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
    return [bundleID isEqualToString:kLGWeChatBundleID] || [bundleID isEqualToString:kLGDouyinBundleID];
}

/// 标签页下标 → 页面 id；微信、抖音的底部标签顺序是稳定的，不依赖私有类名
static NSString *LGPageForTabIndex(NSInteger index) {
    BOOL wechat = [[NSBundle mainBundle].bundleIdentifier isEqualToString:kLGWeChatBundleID];
    if (wechat) {
        switch (index) {
            case 0: return @"wechat.chatList";
            case 2: return @"wechat.discover";
            default: return nil;
        }
    }
    switch (index) {
        case 0: return @"douyin.feed";
        case 3: return @"douyin.messages";
        case 4: return @"douyin.profile";
        default: return nil;
    }
}

static UITabBarController *LGFindTabBarController(UIViewController *controller) {
    if (!controller) return nil;
    if ([controller isKindOfClass:[UITabBarController class]]) {
        return (UITabBarController *)controller;
    }
    UITabBarController *presented = LGFindTabBarController(controller.presentedViewController);
    if (presented) return presented;
    for (UIViewController *child in controller.childViewControllers) {
        UITabBarController *found = LGFindTabBarController(child);
        if (found) return found;
    }
    return nil;
}

/// 栏该不该有玻璃：先看当前选中标签对应的页面，映射不到就只看 App 级开关
static BOOL LGGlassEnabledForBar(UIView *bar) {
    UITabBarController *tabController = LGFindTabBarController(bar.window.rootViewController);
    if (!tabController) return LGAppGlassEnabled();
    NSString *page = LGPageForTabIndex(tabController.selectedIndex);
    return page ? LGLiquidGlassEnabled(page) : LGAppGlassEnabled();
}

#pragma mark - 玻璃视图

static UIView *LGMakeGlassView(void) {
    // iOS 26 起优先用系统液态玻璃，编译期不依赖新 SDK
    Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
    SEL factory = NSSelectorFromString(@"effectWithStyle:");
    if (glassEffectClass && [glassEffectClass respondsToSelector:factory]) {
        id (*sendEffect)(id, SEL, NSInteger) = (id (*)(id, SEL, NSInteger))objc_msgSend;
        id effect = sendEffect(glassEffectClass, factory, 0);
        if (effect) {
            return [[UIVisualEffectView alloc] initWithEffect:effect];
        }
    }
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    return [[UIVisualEffectView alloc] initWithEffect:blur];
}

void LGLiquidGlassApplyToView(UIView *view) {
    if (!view || objc_getAssociatedObject(view, &kLGGlassViewKey)) return;
    UIView *glass = LGMakeGlassView();
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    glass.userInteractionEnabled = NO;
    [view insertSubview:glass atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [glass.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [glass.topAnchor constraintEqualToAnchor:view.topAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
    ]];
    objc_setAssociatedObject(view, &kLGGlassViewKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - 开关切换

static void LGMakeTabBarTransparent(UITabBar *bar);
static void LGMakeNavigationBarTransparent(UINavigationBar *bar);
static void LGRestoreBarAppearance(UIView *bar);

void LGLiquidGlassRemoveFromView(UIView *view) {
    UIView *glass = objc_getAssociatedObject(view, &kLGGlassViewKey);
    if (!glass) return;
    [glass removeFromSuperview];
    objc_setAssociatedObject(view, &kLGGlassViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/// 按开关增删玻璃；切标签、改配置后都走这里
static void LGUpdateBarGlass(UIView *bar, BOOL enabled) {
    if (!enabled) {
        LGLiquidGlassRemoveFromView(bar);
        LGRestoreBarAppearance(bar);
        return;
    }
    if (objc_getAssociatedObject(bar, &kLGGlassViewKey)) return;
    if ([bar isKindOfClass:[UITabBar class]]) {
        LGMakeTabBarTransparent((UITabBar *)bar);
    } else if ([bar isKindOfClass:[UINavigationBar class]]) {
        LGMakeNavigationBarTransparent((UINavigationBar *)bar);
    }
    LGLiquidGlassApplyToView(bar);
}

static void LGRefreshBars(UIView *view) {
    if ([view isKindOfClass:[UITabBar class]] || [view isKindOfClass:[UINavigationBar class]]) {
        LGUpdateBarGlass(view, LGGlassEnabledForBar(view));
    }
    for (UIView *subview in view.subviews) {
        LGRefreshBars(subview);
    }
}

#pragma mark - 栏透明

/// 第一次改外观前存下原值，开关关闭时恢复
static void LGMakeTabBarTransparent(UITabBar *bar) {
    if (!objc_getAssociatedObject(bar, &kLGOriginalStateKey)) {
        NSMutableDictionary *state = [NSMutableDictionary dictionary];
        if (bar.standardAppearance) state[@"standard"] = bar.standardAppearance;
        if (@available(iOS 15.0, *)) {
            if (bar.scrollEdgeAppearance) state[@"scrollEdge"] = bar.scrollEdgeAppearance;
        }
        if (bar.backgroundImage) state[@"backgroundImage"] = bar.backgroundImage;
        if (bar.shadowImage) state[@"shadowImage"] = bar.shadowImage;
        objc_setAssociatedObject(bar, &kLGOriginalStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UITabBarAppearance *appearance = [UITabBarAppearance new];
    [appearance configureWithTransparentBackground];
    bar.standardAppearance = appearance;
    if (@available(iOS 15.0, *)) {
        bar.scrollEdgeAppearance = appearance;
    }
    bar.backgroundImage = [UIImage new];
    bar.shadowImage = [UIImage new];
}

static void LGMakeNavigationBarTransparent(UINavigationBar *bar) {
    if (!objc_getAssociatedObject(bar, &kLGOriginalStateKey)) {
        NSMutableDictionary *state = [NSMutableDictionary dictionary];
        if (bar.standardAppearance) state[@"standard"] = bar.standardAppearance;
        if (bar.scrollEdgeAppearance) state[@"scrollEdge"] = bar.scrollEdgeAppearance;
        if (bar.compactAppearance) state[@"compact"] = bar.compactAppearance;
        objc_setAssociatedObject(bar, &kLGOriginalStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithTransparentBackground];
    bar.standardAppearance = appearance;
    bar.scrollEdgeAppearance = appearance;
    bar.compactAppearance = appearance;
}

static void LGRestoreBarAppearance(UIView *bar) {
    NSDictionary *state = objc_getAssociatedObject(bar, &kLGOriginalStateKey);
    if (!state) return;
    if ([bar isKindOfClass:[UITabBar class]]) {
        UITabBar *tabBar = (UITabBar *)bar;
        tabBar.standardAppearance = state[@"standard"] ?: [UITabBarAppearance new];
        if (@available(iOS 15.0, *)) {
            tabBar.scrollEdgeAppearance = state[@"scrollEdge"];
        }
        tabBar.backgroundImage = state[@"backgroundImage"];
        tabBar.shadowImage = state[@"shadowImage"];
    } else if ([bar isKindOfClass:[UINavigationBar class]]) {
        UINavigationBar *navigationBar = (UINavigationBar *)bar;
        navigationBar.standardAppearance = state[@"standard"] ?: [UINavigationBarAppearance new];
        navigationBar.scrollEdgeAppearance = state[@"scrollEdge"];
        navigationBar.compactAppearance = state[@"compact"];
    }
    objc_setAssociatedObject(bar, &kLGOriginalStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - 钩子

@interface UITabBar (LGLiquidGlass)
- (void)lg_didMoveToWindow;
@end

@implementation UITabBar (LGLiquidGlass)

- (void)lg_didMoveToWindow {
    // 交换后这里调用的是系统原实现
    [self lg_didMoveToWindow];
    if (!self.window) return;
    LGUpdateBarGlass(self, LGGlassEnabledForBar(self));
}

@end

@interface UINavigationBar (LGLiquidGlass)
- (void)lg_didMoveToWindow;
@end

@implementation UINavigationBar (LGLiquidGlass)

- (void)lg_didMoveToWindow {
    [self lg_didMoveToWindow];
    if (!self.window) return;
    LGUpdateBarGlass(self, LGGlassEnabledForBar(self));
}

@end

@interface UITabBarController (LGLiquidGlass)
- (void)lg_setSelectedIndex:(NSUInteger)index;
- (void)lg_setSelectedViewController:(UIViewController *)selectedViewController;
@end

@implementation UITabBarController (LGLiquidGlass)

- (void)lg_setSelectedIndex:(NSUInteger)index {
    [self lg_setSelectedIndex:index];
    LGRefreshBars(self.view);
}

- (void)lg_setSelectedViewController:(UIViewController *)selectedViewController {
    [self lg_setSelectedViewController:selectedViewController];
    LGRefreshBars(self.view);
}

@end

static void LGSwizzleInstanceMethod(Class cls, SEL original, SEL replacement) {
    Method a = class_getInstanceMethod(cls, original);
    Method b = class_getInstanceMethod(cls, replacement);
    if (!a || !b) return;
    if (class_addMethod(cls, original, method_getImplementation(b), method_getTypeEncoding(b))) {
        class_replaceMethod(cls, replacement, method_getImplementation(a), method_getTypeEncoding(a));
    } else {
        method_exchangeImplementations(a, b);
    }
}

void LGLiquidGlassInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!LGIsTargetApp()) return;
        LGSwizzleInstanceMethod([UITabBar class], @selector(didMoveToWindow), @selector(lg_didMoveToWindow));
        LGSwizzleInstanceMethod([UINavigationBar class], @selector(didMoveToWindow), @selector(lg_didMoveToWindow));
        LGSwizzleInstanceMethod([UITabBarController class], @selector(setSelectedIndex:), @selector(lg_setSelectedIndex:));
        LGSwizzleInstanceMethod([UITabBarController class], @selector(setSelectedViewController:), @selector(lg_setSelectedViewController:));
    });
}

/// 模块被载入后自动安装；UIKit 就绪后再执行
__attribute__((constructor)) static void LGLiquidGlassAutoInstall(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LGLiquidGlassInstall();
    });
}
