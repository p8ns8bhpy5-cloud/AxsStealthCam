#pragma once

#import <UIKit/UIKit.h>
#import "ControlCenterUIKit/CCUIToggleModule.h"

// 控制中心「隐拍拍照」瞬时模块。点击后通过 Darwin 通知驱动 SpringBoard 主 dylib 拍摄一张照片。
@interface AxsStealthCamCCPhoto : CCUIToggleModule

@end
