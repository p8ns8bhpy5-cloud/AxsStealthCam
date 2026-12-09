#pragma once

#import <UIKit/UIKit.h>
#import "ControlCenterUIKit/CCUIToggleModule.h"

// 控制中心「隐拍录像」开关模块。点击后通过 Darwin 通知驱动 SpringBoard 主 dylib。
@interface AxsStealthCamCCVideo : CCUIToggleModule

@end
