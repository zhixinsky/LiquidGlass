//
//  GlassMaterial.m
//  LiquidGlass for Douyin & WeChat
//

#import "GlassMaterial.h"

#import <objc/runtime.h>
#import <objc/message.h>

UIView *LGGlassMaterialView(NSString * _Nullable * _Nullable classOut) {
    Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
    SEL factory = NSSelectorFromString(@"effectWithStyle:");
    if (glassEffectClass && [glassEffectClass respondsToSelector:factory]) {
        id (*sendEffect)(id, SEL, NSInteger) = (id (*)(id, SEL, NSInteger))objc_msgSend;
        id effect = sendEffect(glassEffectClass, factory, 0);
        if (effect) {
            if (classOut) *classOut = @"UIGlassEffect";
            return [[UIVisualEffectView alloc] initWithEffect:effect];
        }
    }
    if (classOut) *classOut = @"UIBlurEffect";
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    return [[UIVisualEffectView alloc] initWithEffect:blur];
}
