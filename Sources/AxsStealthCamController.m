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

// 进程角色判定：v12 起 SpringBoard 即采集执行进程（对标 SneakyCam 的已验证路线：
// 状态栏相机指示显示 SpringBoard，采集会话就跑在 SpringBoard 进程内）。
// mediaserverd 注入路线已被 NathanLR 2.1 实测彻底否定（零 [MS] 日志）。
static BOOL axs_stealthcam_isCaptureExecutor(void) {
    return NSClassFromString(@"SpringBoard") == nil;
}

// =============================================================================
//  v13 相机策略补丁（机制 1:1 对标 SneakyCam/SneakySupport 与 Jamf 公开研究，
//  代码为原创实现）
//
//  理论与实证依据：
//  - Jamf 研究（2021 公开文章）：mediaserverd 会在客户端进程切后台时撤销其
//    相机权限；hook 客户端进程内 Celestial 私有类的方法
//    -[FigCaptureClientSessionMonitor _updateClientStateCondition:newValue:]
//    并吞掉上报，即可阻止 mediaserverd 撤销，无需改动服务器端；
//  - SneakyCam 2.2.5 状态栏显示「SpringBoard 使用相机」——其采集就跑在
//    SpringBoard 进程内，配合上述 hook 成功绕过 reason=1 打断。
//
//  关键坑（v12 真机日志实证）：FigCaptureClient* / RP* 私有类是惰性加载的，
//  SpringBoard 启动 8 秒后仍可能不存在。对策：%ctor 后立即强制加载
//  Celestial + ReplayKit 私有框架，类即刻注册进 runtime，再挂 6 处钩子。
// =============================================================================

static BOOL axs_stealthcam_policyPatchFirstSwallowLogged = NO;

// 每个补丁点独立记录是否已挂接：未命中点可反复重试（幂等）。
static BOOL axs_stealthcam_patchHit[6] = {NO, NO, NO, NO, NO, NO};
static int  axs_stealthcam_patchRetryCount = 0;

void axs_stealthcam_installPolicyPatch(void);  // 供 Recorder 在会话建立后调用（见头文件声明）

// 强制加载私有框架，保证私有类立即可查（对齐 SneakyCam 首次会话前钩子即位）。
static void axs_stealthcam_forceLoadFrameworks(void) {
    NSArray<NSString *> *paths = @[
        @"/System/Library/PrivateFrameworks/Celestial.framework",
        @"/System/Library/Frameworks/ReplayKit.framework",
    ];
    for (NSString *path in paths) {
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        if (!bundle) {
            axs_stealthcam_log(@"[patch] ✘ 框架路径不存在: %@", path);
            continue;
        }
        NSError *error = nil;
        if (![bundle loadAndReturnError:&error]) {
            // 已加载会返回失败，属正常；仅记录真实错误。
            if (error && error.code != NSFileNoSuchFileError) {
                axs_stealthcam_log(@"[patch] 框架 %@ 加载: %@（已加载则忽略）",
                    bundle.bundlePath.lastPathComponent, error.localizedDescription);
            }
        } else {
            axs_stealthcam_log(@"[patch] ✔ 已强制加载 %@", bundle.bundlePath.lastPathComponent);
        }
    }
}

// 吞掉客户端状态上报：相机服务器端从此不知晓本进程的前后台变化。
static void axs_stealthcam_policyPatchSwallow(id self, SEL _cmd, id condition, id newValue) {
    if (!axs_stealthcam_policyPatchFirstSwallowLogged) {
        axs_stealthcam_policyPatchFirstSwallowLogged = YES;
        axs_stealthcam_log(@"[patch] 已拦截客户端状态上报 class=%@ condition=%@ newValue=%@",
            NSStringFromClass([self class]), condition, newValue);
    }
    // 不调用原实现——这正是 Jamf/SneakyCam 绕过后台撤销的机制本体。
}

// 强制声明「拥有后台相机权限」。
static BOOL axs_stealthcam_policyPatchHasBgAccess(id self, SEL _cmd) {
    return YES;
}

// 对单个类的单个方法做 IMP 替换（先试实例方法，再试类方法）。成功返回 YES。
static BOOL axs_stealthcam_patchMethod(const char *clsName, const char *selName, IMP newImp) {
    Class cls = objc_getClass(clsName);
    if (!cls) {
        return NO;  // 类仍不存在：静默返回，等待下次重试（避免日志刷屏）
    }
    SEL sel = sel_registerName(selName);
    Method method = class_getInstanceMethod(cls, sel);
    BOOL isClassMethod = NO;
    if (!method) {
        method = class_getClassMethod(cls, sel);
        isClassMethod = YES;
    }
    if (!method) {
        axs_stealthcam_log(@"[patch] ✘ %s 存在但缺少方法 %s（实例+类方法均无）", clsName, selName);
        return NO;
    }
    method_setImplementation(method, newImp);
    axs_stealthcam_log(@"[patch] ✔ %s -> %s (%s) 已挂接",
        clsName, selName, isClassMethod ? "类方法" : "实例方法");
    return YES;
}

void axs_stealthcam_installPolicyPatch(void) {
    static dispatch_once_t loadOnce;
    dispatch_once(&loadOnce, ^{
        if (NSClassFromString(@"SpringBoard") == nil) return;
        axs_stealthcam_forceLoadFrameworks();
    });
    if (NSClassFromString(@"SpringBoard") == nil) return;
    if (axs_stealthcam_patchHit[0] && axs_stealthcam_patchHit[1] && axs_stealthcam_patchHit[2]
        && axs_stealthcam_patchHit[3] && axs_stealthcam_patchHit[4] && axs_stealthcam_patchHit[5]) {
        return;  // 全部命中
    }
    axs_stealthcam_patchRetryCount++;

    // 挂钩点 0：核心——吞掉 Fig 采集会话监控器的后台状态上报（Jamf/SneakyCam 同款）。
    if (!axs_stealthcam_patchHit[0]) {
        axs_stealthcam_patchHit[0] = axs_stealthcam_patchMethod(
            "FigCaptureClientSessionMonitor",
            "_updateClientStateCondition:newValue:",
            (IMP)axs_stealthcam_policyPatchSwallow);
    }
    // 挂钩点 1/2：Fig 客户端监控器的后台相机权限查询 → 永远 YES。
    if (!axs_stealthcam_patchHit[1]) {
        axs_stealthcam_patchHit[1] = axs_stealthcam_patchMethod(
            "FigCaptureClientSessionMonitorClient",
            "hasBackgroundCameraAccess",
            (IMP)axs_stealthcam_policyPatchHasBgAccess);
    }
    if (!axs_stealthcam_patchHit[2]) {
        axs_stealthcam_patchHit[2] = axs_stealthcam_patchMethod(
            "FigCaptureClientApplicationStateMonitorClient",
            "hasBackgroundCameraAccess",
            (IMP)axs_stealthcam_policyPatchHasBgAccess);
    }
    // 挂钩点 3/4：ReplayKit 后台相机权限 → 永远 YES。
    if (!axs_stealthcam_patchHit[3]) {
        axs_stealthcam_patchHit[3] = axs_stealthcam_patchMethod(
            "RPSystemRecordSession", "hasBackgroundCameraAccess",
            (IMP)axs_stealthcam_policyPatchHasBgAccess);
    }
    if (!axs_stealthcam_patchHit[4]) {
        axs_stealthcam_patchHit[4] = axs_stealthcam_patchMethod(
            "RPRecordingManager", "hasBackgroundCameraAccess",
            (IMP)axs_stealthcam_policyPatchHasBgAccess);
    }
    // 挂钩点 5：Fig 会话监控器存在与否的兜底重试位（与 0 同方法，防子类分发）。
    if (!axs_stealthcam_patchHit[5]) {
        axs_stealthcam_patchHit[5] = axs_stealthcam_patchHit[0];
    }

    int ok = axs_stealthcam_patchHit[0] + axs_stealthcam_patchHit[1] + axs_stealthcam_patchHit[2]
           + axs_stealthcam_patchHit[3] + axs_stealthcam_patchHit[4];
    axs_stealthcam_log(@"[patch] 第 %d 次补装：命中 %d/5", axs_stealthcam_patchRetryCount, ok);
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

    // 录像触发（v12）：SpringBoard 即执行进程。
    // 策略补丁保证相机服务器不把本进程当后台客户端（否则 reason=1 打断）。
    BOOL isVideoTrigger = [note isEqualToString:AxsStealthCamNotifyToggleVideo] ||
                          [note isEqualToString:AxsStealthCamNotifyStartVideo] ||
                          [note isEqualToString:AxsStealthCamNotifyStopVideo];
    if (isVideoTrigger) {
        // v12：仅 SpringBoard 执行（守护进程路线已废弃）。
        if (executor) {
            axs_stealthcam_log(@"[notify] 守护进程收到 %@，v12 起录像由 SpringBoard 执行，忽略", note);
            return;
        }
        if (![[AxsStealthCamConfig axs_stealthcam_shared] axs_stealthcam_isEnabled]) {
            axs_stealthcam_log(@"[notify] 插件未启用，忽略 %@", note);
            return;
        }
        // 策略补丁兜底补装（私有类可能在开机 8 秒后才被 Celestial 拉起）。
        @try {
            axs_stealthcam_installPolicyPatch();
        } @catch (NSException *e) {
            axs_stealthcam_log(@"[patch] 补装异常: %@", e.reason);
        }
        AxsStealthCamRecorder *recorder = [AxsStealthCamRecorder axs_stealthcam_sharedRecorder];
        if ([note isEqualToString:AxsStealthCamNotifyToggleVideo]) {
            [recorder axs_stealthcam_toggleVideo];
        } else if ([note isEqualToString:AxsStealthCamNotifyStartVideo]) {
            [recorder axs_stealthcam_startVideo];
        } else {
            [recorder axs_stealthcam_stopVideo];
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
                axs_stealthcam_installPolicyPatch();
            } @catch (NSException *e) {
                axs_stealthcam_log(@"[install] 策略补丁段异常: %@", e.reason);
            }
            @try {
                axs_stealthcam_installVolumeHooks();
            } @catch (NSException *e) {
                axs_stealthcam_log(@"[install] 音量键挂接段异常: %@", e.reason);
            }
            axs_stealthcam_log(@"[install] 隐拍相机已注入 %@（v12.1-SB特权采集+惰性补丁重试）",
                axs_stealthcam_isCaptureExecutor() ? @"守护进程（v12 起不执行录像）" : @"SpringBoard（采集执行进程）");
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
