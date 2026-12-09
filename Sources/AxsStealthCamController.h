#pragma once

#import <Foundation/Foundation.h>

// 插件安装入口：在被注入进程（SpringBoard）启动时调用一次。
// 负责加载配置、注册外部触发 Darwin 通知、挂接 AVCaptureSession 防断流、
// 运行时探测并挂接音量键候选方法。
@interface AxsStealthCamController : NSObject

+ (void)axs_stealthcam_install;

@end
