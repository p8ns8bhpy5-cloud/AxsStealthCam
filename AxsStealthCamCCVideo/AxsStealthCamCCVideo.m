#import "AxsStealthCamCCVideo.h"
#import "AxsStealthCamCommon.h"

@interface AxsStealthCamCCVideo ()
@property (nonatomic, assign) BOOL axs_selected;
@property (nonatomic, assign) dispatch_once_t axs_once;
- (void)axs_ensureInitialized;
- (BOOL)axs_readInitialState;
- (void)axs_handleStateChanged;
@end

static void axs_ccvideo_stateCallback(CFNotificationCenterRef center, void *observer,
                                      CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsStealthCamCCVideo *module = (__bridge AxsStealthCamCCVideo *)observer;
    [module axs_handleStateChanged];
}

@implementation AxsStealthCamCCVideo

- (void)axs_ensureInitialized {
    dispatch_once(&_axs_once, ^{
        _axs_selected = [self axs_readInitialState];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_ccvideo_stateCallback,
            (__bridge CFStringRef)AxsStealthCamNotifyState, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self axs_ensureInitialized];
    }
    return self;
}

- (BOOL)axs_readInitialState {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:AxsStealthCamStatePath];
    return [state[@"video"] boolValue];
}

- (void)axs_handleStateChanged {
    BOOL video = [self axs_readInitialState];
    dispatch_async(dispatch_get_main_queue(), ^{
        self.axs_selected = video;
        if ([self respondsToSelector:@selector(refreshState)]) {
            [self refreshState];
        }
    });
}

// 原创图标：SF Symbols 模板图，系统按选中状态自动着色。
- (UIImage *)iconGlyph {
    UIImage *image = [UIImage systemImageNamed:@"video.fill"];
    if (!image) image = [UIImage systemImageNamed:@"video"];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (BOOL)isSelected {
    [self axs_ensureInitialized];
    return self.axs_selected;
}

- (void)setSelected:(BOOL)selected {
    // 先更新自身状态，保证 super 触发刷新时 isSelected 已是最新值。
    self.axs_selected = selected;
    [super setSelected:selected];
    // 用户点击：通知 SpringBoard 主 dylib 切换录像。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsStealthCamNotifyToggleVideo, NULL, NULL, YES);
    if ([self respondsToSelector:@selector(refreshState)]) {
        [self refreshState];
    }
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
