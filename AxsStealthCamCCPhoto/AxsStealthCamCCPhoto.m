#import "AxsStealthCamCCPhoto.h"
#import "AxsStealthCamCommon.h"

@implementation AxsStealthCamCCPhoto

// 拍照是瞬时动作，没有持续的录制状态：图标始终为相机，选中态恒为 NO，
// 点击时发出一次拍照通知后立即回弹，避免按钮停留在高亮。
- (UIImage *)iconGlyph {
    UIImage *image = [UIImage systemImageNamed:@"camera.fill"];
    if (!image) image = [UIImage systemImageNamed:@"camera"];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (UIImage *)selectedIconGlyph {
    return [self iconGlyph];
}

- (BOOL)isSelected {
    return NO;
}

- (void)setSelected:(BOOL)selected {
    if (selected) {
        // 通知 SpringBoard 主 dylib 执行一次拍照（跨进程 Darwin 通知，不携带 userInfo）。
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)AxsStealthCamNotifyCapturePhoto, NULL, NULL, YES);
    }
    // 强制回到未选中态，让瞬时按钮回弹。
    [super setSelected:NO];
    if ([self respondsToSelector:@selector(refreshState)]) {
        [self refreshState];
    }
}

@end
