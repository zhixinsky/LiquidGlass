//
//  GlassInjector.h
//  LiquidGlass for Douyin & WeChat
//
//  注入层入口：由 TrollStore / LiveContainer 把本模块载入抖音 / 微信进程后，
//  用 UIKit 给底部标签栏和导航栏叠液态玻璃，并按容器里的 config.json 做开关。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 手动安装（构造函数里已自动调用，重复调用安全）
FOUNDATION_EXPORT void LGLiquidGlassInstall(void);

/// 查询某个页面开关（供后续页面级接线使用）
FOUNDATION_EXPORT BOOL LGLiquidGlassEnabled(NSString *pageID);

/// 对任意视图叠一层玻璃（页面级接线时用）
FOUNDATION_EXPORT void LGLiquidGlassApplyToView(UIView *view);

/// 移除某个视图上由本模块加的玻璃
FOUNDATION_EXPORT void LGLiquidGlassRemoveFromView(UIView *view);

NS_ASSUME_NONNULL_END
