#import "AxsStealthCamController.h"
#import "AxsStealthCamConfig.h"
#import "AxsStealthCamPreferences.h"
#import "AxsStealthCamRecorder.h"
#import "AxsStealthCamGestureHandler.h"
#import "AxsStealthCamTrace.h"
#import "AxsStealthCamCommon.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// =============================================================================
//  Darwin 通知外部触发通道（控制中心 CC 模块 / Activator / 命令行 notify）
// =============================================================================

// 音量键 hook 的安装函数在下方定义；通知回调先用到，先给前向声明。
static BOOL axs_stealthcam_volumeHooksInstalled(void);
static void axs_stealthcam_installVolumeHooks(void);

// 进程角色判定：SpringBoard 进程含有 SpringBoard 类；mediaserverd /
// cameracaptured 守护进程没有。录像必须在采集执行器（守护进程）里跑，
// SpringBoard 侧的相机会话会被 iOS 17 静默拒绝（v7/v8 真机日志实证）。
static BOOL axs_stealthcam_isCaptureExecutor(void) {
    return NSClassFromString(@"SpringBoard") == nil;
}

static void axs_stealthcam_notifyObserver(CFNotificationCenterRef center, void *observer,
                                           CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *note = (__bridge NSString *)name;
    BOOL executor = axs_stealthcam_isCaptureExecutor();

    // 心跳应答：每个收到 ping 的进程都立即留痕，用于确认守护进程是否被注入。
    if ([note isEqualToString:AxsStealthCamNotifyPing]) {
        axs_stealthcam_log(@"[pong] 进程 %@ 在线（角色=%@）",
            axs_stealthcam_procTag(), executor ? @"执行器" : @"UI");
        return;
    }

    // 诊断：双进程都执行。SpringBoard 段可证明 UI 进程状态，
    // mediaserverd 段（[MS] 前缀）可证明守护进程采集是否真正可用。
    if ([note isEqualToString:AxsStealthCamNotifyDiagnose]) {
        [[AxsStealthCamRecorder axs_stealthcam_sharedRecorder] axs_stealthcam_runDiagnostics];
        return;
    }

    // 配置变更：仅 SpringBoard 关心（音量键补装逻辑）。
    if ([note isEqualToString:AxsStealthCamPreferencesChanged]) {
        if (executor) return;
        if (!axs_stealthcam_volumeHooksInstalled()) {
            @try {
                axs_stealthcam_installVolumeHooks();
            } @catch (NSException *e) {
                axs_stealthcam_log(@"[hook] 补装音量键 hook 异常: %@", e.reason);
            }
        }
        return;
    }

    // 录像触发（v10）：双进程竞争执行——
    // mediaserverd 若被注入，其会话能真正 startRunning，成为执行者；
    // SpringBoard 侧若被系统封杀（isRunning=0）会自行退出不留产物；
    // 若两个进程都能运行，靠状态文件 videoOwner 让路，避免重复录像。
    BOOL isVideoTrigger = [note isEqualToString:AxsStealthCamNotifyToggleVideo] ||
                          [note isEqualToString:AxsStealthCamNotifyStartVideo] ||
                          [note isEqualToString:AxsStealthCamNotifyStopVideo];
    if (isVideoTrigger) {
        if (![[AxsStealthCamConfig axs_stealthcam_shared] axs_stealthcam_isEnabled]) {
            axs_stealthcam_log(@"[notify] 插件未启用，忽略 %@", note);
            return;
        }
        AxsStealthCamRecorder *recorder = [AxsStealthCamRecorder axs_stealthcam_sharedRecorder];
        if ([note isEqualToString:AxsStealthCamNotifyToggleVideo]) {
            [recorder axs_stealthcam_toggleVideo];
        } else if ([note isEqualToString:AxsStealthCamNotifyStartVideo]) {
            [recorder axs_stealthcam_startVideo];
        } else {
            [recorder axs_stealthcam_stopVideo];
        }
        // 看门狗（仅 SpringBoard）：4 秒后仍无任何进程在录 → 守护进程大概率未注入。
        if (!executor) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:AxsStealthCamStatePath];
                BOOL anyRecording = [state[AxsStealthCamStateVideo] boolValue];
                if (!anyRecording) {
                    axs_stealthcam_log(@"[watchdog] 发起录像 4 秒后无任何进程在录——"
                        @"mediaserverd 大概率未被注入或未重启。请重启手机并重新越狱后再测试"
                        @"（NathanLR 每次开机越狱时才会向新进程注入新装插件）。");
                }
            });
        }
        return;
    }

    // 其余触发（拍照/录音，v9 起已无入口）：仅采集执行器执行。
    if (!executor) {
        axs_stealthcam_log(@"[notify] 采集请求 %@ 到达 SpringBoard（UI 角色），忽略", note);
        return;
    }
    if (![[AxsStealthCamConfig axs_stealthcam_shared] axs_stealthcam_isEnabled]) {
        axs_stealthcam_log(@"[notify] 插件未启用，忽略 %@", note);
        return;
    }
    AxsStealthCamRecorder *recorder = [AxsStealthCamRecorder axs_stealthcam_sharedRecorder];

    if ([note isEqualToString:AxsStealthCamNotifyCapturePhoto]) {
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
        AxsStealthCamNotifyDiagnose,
        // 配置变更：面板开启总开关时，若音量键 hook 尚未安装则在此补装。
        AxsStealthCamPreferencesChanged,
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

static BOOL axs_stealthcam_volumeHookInstalled = NO;

static BOOL axs_stealthcam_volumeHooksInstalled(void) {
    return axs_stealthcam_volumeHookInstalled;
}

static void axs_stealthcam_installVolumeHooks(void) {
    if (axs_stealthcam_volumeHookInstalled) return;   // 幂等：只装一次
    // 总开关未开启时不挂任何钩子；面板开启后会通过 preferences-changed 补装。
    // 注意：这里直接读偏好文件最新值而非 Config 快照，避免通知到达早于快照重载的竞态。
    BOOL enabled = [axs_stealthcam_readPreferences()[@"enabled"] boolValue];
    if (!enabled) {
        axs_stealthcam_log(@"[hook] 插件未启用，暂不安装音量键 hook");
        return;
    }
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

    axs_stealthcam_volumeHookInstalled = YES;
    axs_stealthcam_log(@"[hook] 音量键命中: %@", hit);
    axs_stealthcam_log(@"[hook] 音量键未命中: %@", miss);
}

@implementation AxsStealthCamController

+ (void)axs_stealthcam_install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            // 分段容错安装（由 Main.xm 调度到 SpringBoard 启动 8 秒后的后台队列执行）：
            // 任一段抛异常只丢该段功能并写日志，绝不影响 SpringBoard 启动。
            @try {
                [AxsStealthCamConfig axs_stealthcam_shared];
                axs_stealthcam_installNotifications();
            } @catch (NSException *e) {
                axs_stealthcam_log(@"[install] 通知注册段异常: %@", e.reason);
            }
            @try {
                axs_stealthcam_installStopRunningHook();
            } @catch (NSException *e) {
                axs_stealthcam_log(@"[install] stopRunning 挂接段异常: %@", e.reason);
            }
            @try {
                axs_stealthcam_installVolumeHooks();
            } @catch (NSException *e) {
                axs_stealthcam_log(@"[install] 音量键挂接段异常: %@", e.reason);
            }
            axs_stealthcam_log(@"[install] 隐拍相机已注入 %@（v11-K2同款安装，双进程竞争录像，角色=%@）",
                axs_stealthcam_isCaptureExecutor() ? @"采集守护进程" : @"SpringBoard",
                axs_stealthcam_isCaptureExecutor() ? @"执行器" : @"UI");
            // postinst 标记：确认 dpkg 是否执行过安装脚本（曾尝试重启 mediaserverd）。
            NSDictionary *pm = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/StealthCam.postinst"];
            if (pm) {
                axs_stealthcam_log(@"[install] postinst 标记存在（安装脚本执行过，守护进程曾被重启）");
            } else {
                axs_stealthcam_log(@"[install] ⚠ postinst 标记不存在——dpkg 未执行安装脚本，"
                    @"mediaserverd 从未被重启过，请用「安装→重启手机→重新越狱」流程");
            }
        }
    });
}

@end
