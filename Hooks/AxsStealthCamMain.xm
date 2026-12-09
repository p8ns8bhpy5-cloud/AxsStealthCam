// =============================================================================
//  AxsStealthCamMain.xm — 隐拍相机（SpringBoard 注入，rootless / roothide）
//
//  本文件只使用 Logos 的 %ctor（构造函数），不使用 %hook。所有方法替换都在
//  Controller 内通过 Objective-C runtime 完成，因此 dylib 不引用
//  MSHookMessageEx、不链接 CydiaSubstrate，可在 NathanLR + ElleKit（进程内
//  仅有 libellekit、只从 /var/jb/usr/lib/TweakInject 加载）正常注入。
// =============================================================================

#import <UIKit/UIKit.h>
#import "AxsStealthCamController.h"

%ctor {
    @autoreleasepool {
        [AxsStealthCamController axs_stealthcam_install];
    }
}
