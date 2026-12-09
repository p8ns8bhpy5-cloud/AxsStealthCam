#import "AxsStealthCamController.h"
#import "AxsStealthCamConfig.h"
#import "AxsStealthCamRecorder.h"
#import "AxsStealthCamGestureHandler.h"
#import "AxsStealthCamTrace.h"
#import "AxsStealthCamCommon.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// =============================================================================
//  Darwin 通知外部触发通道（控制中心 CC 模块 / Activator / 命令行 notify）
// =============================================================================

static void axs_stealthcam_notifyObserver(CFNotificationCenterRef center, void *observer,
                                           CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *note = (__bridge NSString *)name;
    AxsStealthCamConfig *config = [AxsStealthCamConfig axs_stealthcam_shared];
    if (![config axs_stealthcam_isEnabled]) {
        axs_stealthcam_log(@"[notify] 插件未启用，忽略 %@", note);
        return;
    }
    AxsStealthCamRecorder *recorder = [AxsStealthCamRecorder axs_stealthcam_sharedRecorder];

    if ([note isEqualToString:AxsStealthCamNotifyToggleVideo]) {
        [recorder axs_stealthcam_toggleVideo];
    } else if ([note isEqualToString:AxsStealthCamNotifyStartVideo]) {
        [recorder axs_stealthcam_startVideo];
    } else if ([note isEqualToString:AxsStealthCamNotifyStopVideo]) {
        [recorder axs_stealthcam_stopVideo];
    } else if ([note isEqualToString:AxsStealthCamNotifyCapturePhoto]) {
        [recorder axs_stealthcam_capturePhoto];
    } else if ([note isEqualToString:AxsStealthCamNotifyToggleAudio]) {
        [recorder axs_stealthcam_toggleAudio];
    } else if ([note isEqualToString:AxsStealthCamNotifyStartAudio]) {
        [recorder axs_stealthcam_startAudio];
    } else if ([note isEqualToString:AxsStealthCamNotifyStopAudio]) {
        [recorder axs_stealthcam_stopAudio];
    }
}

static void axs_stealthcam_installNotifications(void) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    NSArray<NSString *> *names = @[
        AxsStealthCamNotifyToggleVideo, AxsStealthCamNotifyStartVideo, AxsStealthCamNotifyStopVideo,
        AxsStealthCamNotifyCapturePhoto,
        AxsStealthCamNotifyToggleAudio, AxsStealthCamNotifyStartAudio, AxsStealthCamNotifyStopAudio,
    ];
    for (NSString *name in names) {
        CFNotificationCenterAddObserver(center, NULL, axs_stealthcam_notifyObserver,
                                        (__bridge CFStringRef)name, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    axs_stealthcam_log(@"[notify] 已注册 %lu 个触发通知", (unsigned long)names.count);
}

// =============================================================================
//  AVCaptureSession stopRunning 防断流（纯运行时 swizzle，不依赖 substrate）
//
//  仅当被调用的 session 是本引擎持有的会话、且正在录像/临时拍照、且配置允许
//  锁屏保活时才拦截；其它 session（系统相机等）一律放行，避免影响正常相机。
//  本引擎主动 teardown 时会置 tearingDown，此时放行，保证能正常停止。
// =============================================================================

static IMP axs_stealthcam_origStopRunningIMP = NULL;

static void axs_stealthcam_stopRunningBridge(id self, SEL _cmd) {
    AxsStealthCamRecorder *recorder = [AxsStealthCamRecorder axs_stealthcam_sharedRecorder];
    @try {
        if ([recorder axs_stealthcam_shouldBlockStopRunningForSession:(AVCaptureSession *)self]) {
            axs_stealthcam_log(@"[hook] 拦截本引擎 session 的 stopRunning（锁屏/后台保活）");
            return;
        }
    } @catch (__unused NSException *e) {
    }
    if (axs_stealthcam_origStopRunningIMP) {
        ((void (*)(id, SEL))axs_stealthcam_origStopRunningIMP)(self, _cmd);
    }
}

static void axs_stealthcam_installStopRunningHook(void) {
    Class cls = [AVCaptureSession class];
    Method method = class_getInstanceMethod(cls, @selector(stopRunning));
    if (!method) {
        axs_stealthcam_log(@"[hook] 未找到 AVCaptureSession stopRunning");
        return;
    }
    axs_stealthcam_origStopRunningIMP = method_setImplementation(method,
        (IMP)axs_stealthcam_stopRunningBridge);
    axs_stealthcam_log(@"[hook] AVCaptureSession stopRunning 已挂接");
}

// =============================================================================
//  音量键候选方法运行时挂接
//
//  iOS 各版本 SpringBoard 处理硬件音量键的私有 selector 不固定。这里不显式
//  %hook 任何私有类，而是运行时对候选 selector 做存在性探测：存在才替换实现，
//  不存在则跳过并写日志，避免编译期前向声明不存在的类/方法导致编译错误。
// =============================================================================

// direction: 0 = 音量上, 1 = 音量下；event: 0 = 按下, 1 = 抬起
static NSDictionary<NSString *, NSDictionary *> *axs_stealthcam_volumeCandidates(void) {
    return @{
        @"volumeUpButtonPressed:":      @{@"direction": @0, @"event": @0},
        @"volumeUpButtonDown:":         @{@"direction": @0, @"event": @0},
        @"handleVolumeUp:":             @{@"direction": @0, @"event": @0},
        @"volumeUp":                    @{@"direction": @0, @"event": @0},
        @"volumeUpButtonUp:":           @{@"direction": @0, @"event": @1},
        @"volumeUpButtonReleased:":     @{@"direction": @0, @"event": @1},
        @"volumeDownButtonPressed:":    @{@"direction": @1, @"event": @0},
        @"volumeDownButtonDown:":       @{@"direction": @1, @"event": @0},
        @"handleVolumeDown:":           @{@"direction": @1, @"event": @0},
        @"volumeDown":                  @{@"direction": @1, @"event": @0},
        @"volumeDownButtonUp:":         @{@"direction": @1, @"event": @1},
        @"volumeDownButtonReleased:":   @{@"direction": @1, @"event": @1},
    };
}

static NSMutableDictionary<NSString *, NSValue *> *axs_stealthcam_origImpMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static void axs_stealthcam_volumeBridge(id self, SEL _cmd, id arg) {
    NSString *name = NSStringFromSelector(_cmd);

    NSValue *impValue = axs_stealthcam_origImpMap()[name];
    if (impValue) {
        IMP orig = impValue.pointerValue;
        @try {
            typedef void (*axs_stealthcam_msgFn)(id, SEL, id);
            ((axs_stealthcam_msgFn)orig)(self, _cmd, arg);
        } @catch (__unused NSException *e) {
        }
    }

    NSDictionary *meta = axs_stealthcam_volumeCandidates()[name];
    if (!meta) return;
    NSInteger direction = [meta[@"direction"] integerValue];
    NSInteger event = [meta[@"event"] integerValue];

    AxsStealthCamGestureHandler *handler = [AxsStealthCamGestureHandler axs_stealthcam_sharedHandler];
    if (direction == 0) {
        if (event == 0) [handler axs_stealthcam_pressVolumeUp];
        else [handler axs_stealthcam_releaseVolumeUp];
    } else {
        if (event == 0) [handler axs_stealthcam_pressVolumeDown];
        else [handler axs_stealthcam_releaseVolumeDown];
    }
}

static void axs_stealthcam_installVolumeHooks(void) {
    Class springBoard = NSClassFromString(@"SpringBoard");
    if (!springBoard) {
        axs_stealthcam_log(@"[hook] 未找到 SpringBoard 类，跳过音量键挂接");
        return;
    }

    NSDictionary *candidates = axs_stealthcam_volumeCandidates();
    NSMutableArray *hit = [NSMutableArray array];
    NSMutableArray *miss = [NSMutableArray array];

    [candidates enumerateKeysAndObjectsUsingBlock:^(NSString *selName, NSDictionary *meta, BOOL *stop) {
        SEL sel = NSSelectorFromString(selName);
        Method method = class_getInstanceMethod(springBoard, sel);
        if (!method) {
            [miss addObject:selName];
            return;
        }
        IMP orig = method_getImplementation(method);
        axs_stealthcam_origImpMap()[selName] = [NSValue valueWithPointer:orig];
        method_setImplementation(method, (IMP)axs_stealthcam_volumeBridge);
        [hit addObject:selName];
    }];

    axs_stealthcam_log(@"[hook] 音量键命中: %@", hit);
    axs_stealthcam_log(@"[hook] 音量键未命中: %@", miss);
}

@implementation AxsStealthCamController

+ (void)axs_stealthcam_install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            [AxsStealthCamConfig axs_stealthcam_shared];
            [AxsStealthCamRecorder axs_stealthcam_sharedRecorder];
            axs_stealthcam_installNotifications();
            axs_stealthcam_installStopRunningHook();
            axs_stealthcam_installVolumeHooks();
            axs_stealthcam_log(@"[install] 隐拍相机已注入 SpringBoard（v5.2.0）");
        }
    });
}

@end
