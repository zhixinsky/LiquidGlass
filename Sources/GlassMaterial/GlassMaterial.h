//
//  GlassMaterial.h
//  LiquidGlass for Douyin & WeChat
//
//  统一的玻璃材质视图工厂：iOS 26+ 运行时用系统 UIGlassEffect，
//  没有该类时退回系统超薄材质模糊。编译期不依赖新 SDK。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 返回一个铺满父视图的玻璃材质视图
FOUNDATION_EXPORT UIView *LGGlassMaterialView(NSString * _Nullable * _Nullable classOut);

NS_ASSUME_NONNULL_END
