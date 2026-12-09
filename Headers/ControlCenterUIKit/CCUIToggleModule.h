#pragma once

#import <UIKit/UIKit.h>

// 最小化的 ControlCenterUIKit 私有接口声明（仅本插件 CC 模块用到的部分）。
// 运行时由系统 /System/Library/PrivateFrameworks/ControlCenterUIKit.framework 提供；
// 编译期不链接该私有框架（CC bundle 的 Makefile 使用 -undefined dynamic_lookup），
// 因此不需要从设备 dump 私有 tbd。方法签名依据 iOS 17 上同类开关模块的实际导出。
@interface CCUIToggleModule : NSObject

@property (nonatomic, copy, readonly) UIImage *iconGlyph;
@property (nonatomic, copy, readonly) UIImage *selectedIconGlyph;
@property (nonatomic, copy, readonly) UIColor *selectedColor;

- (BOOL)isSelected;
- (void)setSelected:(BOOL)selected;
- (void)refreshState;

@end
