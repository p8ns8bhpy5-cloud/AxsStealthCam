#import "AxsStealthCamRecorder.h"
#import "AxsStealthCamConfig.h"
#import "AxsStealthCamController.h"
#import "AxsStealthCamTrace.h"
#import "AxsStealthCamCommon.h"
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <unistd.h>

// 采集执行器（mediaserverd/cameracaptured）可能以 root 运行，产物文件与目录
// 需归还给 mobile(501:501)，否则 Filza/相册/其他 App 无法正常访问。失败无害。
static void axs_stealthcam_chownToMobile(NSString *path) {
    if (path.length == 0) return;
    @try {
        chown(path.fileSystemRepresentation, 501, 501);
    } @catch (NSException *e) {
        axs_stealthcam_log(@"[path] 归属修正失败 %@: %@", path, e.reason);
    }
}

@interface AxsStealthCamRecorder ()
@property (nonatomic, strong) dispatch_queue_t sessionQueue;
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureDeviceInput *videoInput;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (nonatomic, strong) AVCapturePhotoOutput *photoOutput;
@property (nonatomic, strong) AVCaptureMovieFileOutput *movieOutput;
@property (nonatomic, strong) AVAudioRecorder *audioRecorder;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGenerator;

@property (atomic, assign, readwrite) BOOL axs_stealthcam_isVideoRecording;
@property (atomic, assign, readwrite) BOOL axs_stealthcam_isAudioRecording;
@property (nonatomic, assign) BOOL photoTemporary;   // 当前 session 是为单次拍照临时搭建
@property (nonatomic, assign) BOOL tearingDown;      // 正在主动拆除，放行 stopRunning
@property (nonatomic, strong) NSURL *lastPhotoURL;
@property (nonatomic, strong) NSURL *currentVideoURL;
@property (nonatomic, strong) NSMutableArray<NSURL *> *videoSegments; // 录像分段（中断续录用）
@property (nonatomic, strong) AVCaptureSessionPreset forcedPreset; // 降级尝试时临时覆盖画质
@end

@implementation AxsStealthCamRecorder

+ (instancetype)axs_stealthcam_sharedRecorder {
    static AxsStealthCamRecorder *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessionQueue = dispatch_queue_create("com.axs.stealthcam.session", DISPATCH_QUEUE_SERIAL);
        // 捕获并记录 AVFoundation 会话运行时错误（startRunning 静默失败时的唯一错误来源）
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_stealthcam_sessionRuntimeError:)
                                                     name:AVCaptureSessionRuntimeErrorNotification
                                                   object:nil];
        // v10.1 新增：会话被打断是独立于运行时错误的另一条通道，带打断原因码——
        // startRunning 静默失败但错误通知不发时，打断通知可能给出真正的系统策略原因。
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_stealthcam_sessionInterrupted:)
                                                     name:AVCaptureSessionWasInterruptedNotification
                                                   object:nil];
        // v13：打断结束后自动续录（对标 SneakyCam 的中断恢复机制）。
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_stealthcam_sessionInterruptionEnded:)
                                                     name:AVCaptureSessionInterruptionEndedNotification
                                                   object:nil];
        // 震动器不在单例创建时构造（安装可能在 SpringBoard 启动早期触发），
        // 改为首次使用时在主线程惰性创建，避免注入阶段触碰 UIKit。
    }
    return self;
}

- (void)axs_stealthcam_sessionRuntimeError:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_stealthcam_ownsSession:session]) return;   // 只关心本引擎会话
    NSError *error = note.userInfo[AVCaptureSessionErrorKey];
    if (error) {
        axs_stealthcam_log(@"[session] 运行时错误: code=%ld domain=%@ desc=%@ userInfo=%@",
            (long)error.code, error.domain, error.localizedDescription, note.userInfo);
    } else {
        axs_stealthcam_log(@"[session] 运行时错误通知（无 NSError）: userInfo=%@", note.userInfo);
    }
}

- (void)axs_stealthcam_sessionInterrupted:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_stealthcam_ownsSession:session]) return;
    // 常见 reason：0=无 1=视频不可用 2=音频不可用 3=视频不可恢复中断（被系统策略打断）
    // 4=音频不可恢复中断 5=其他后台应用优先占用。落日志可定位"被谁/为何打断"。
    NSNumber *reason = note.userInfo[AVCaptureSessionInterruptionReasonKey];
    axs_stealthcam_log(@"[session] 会话被打断: reason=%@ userInfo=%@", reason, note.userInfo);
    if (self.axs_stealthcam_isVideoRecording) {
        axs_stealthcam_log(@"[video] 录像中被系统打断——分段已保留，等待中断结束自动续录");
    }
}

// v13：中断结束 → 续录新分段（电影输出已被系统自动收尾，会话若仍 running 直接续）。
- (void)axs_stealthcam_sessionInterruptionEnded:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_stealthcam_ownsSession:session]) return;
    axs_stealthcam_log(@"[session] 会话中断结束");
    dispatch_async(self.sessionQueue, ^{
        if (!self.axs_stealthcam_isVideoRecording || !self.session || !self.movieOutput) return;
        if (self.movieOutput.isRecording) return;   // 已在录制，无需续
        if (!self.session.isRunning) {
            [self.session startRunning];
        }
        if (self.session.isRunning) {
            NSURL *url = [self outputURLForType:@"video" ext:@"mov"];
            [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
            [self.videoSegments addObject:url];
            axs_stealthcam_log(@"[video] 中断结束，续录分段 %lu: %@",
                (unsigned long)self.videoSegments.count, url.path);
            [self broadcastState];
        } else {
            axs_stealthcam_log(@"[video] 中断结束但会话无法重新 running，等待下次触发");
        }
    });
}

#pragma mark - 配置读取

- (AxsStealthCamConfig *)config {
    return [AxsStealthCamConfig axs_stealthcam_shared];
}

- (BOOL)cfgBool:(NSString *)key def:(BOOL)def {
    return [self.config axs_stealthcam_boolForKey:key defaultValue:def];
}

- (NSInteger)cfgInt:(NSString *)key def:(NSInteger)def {
    return [self.config axs_stealthcam_integerForKey:key defaultValue:def];
}

- (double)cfgDouble:(NSString *)key def:(double)def {
    return [self.config axs_stealthcam_doubleForKey:key defaultValue:def];
}

- (NSString *)cfgString:(NSString *)key def:(NSString *)def {
    return [self.config axs_stealthcam_stringForKey:key defaultValue:def];
}

#pragma mark - 权限

- (BOOL)ensureVideoPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    axs_stealthcam_log(@"[perm] 相机权限状态=%ld（0未决定 1受限 2拒绝 3已授权）", (long)status);
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        axs_stealthcam_log(@"[perm] 相机权限被拒绝/限制，请到 设置→隐私与安全性→相机 检查");
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL ok) {
        granted = ok;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    if (!granted) {
        // SpringBoard 无法可靠弹出系统权限框，回调可能永远不来。
        // 不再因此放弃：继续尝试搭建会话，让 deviceInput 的真实错误说话。
        axs_stealthcam_log(@"[perm] 相机权限请求 5 秒无响应，仍尝试搭建会话");
    }
    return YES;
}

- (BOOL)ensureAudioPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    axs_stealthcam_log(@"[perm] 麦克风权限状态=%ld", (long)status);
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        axs_stealthcam_log(@"[perm] 麦克风权限被拒绝/限制，请到 设置→隐私与安全性→麦克风 检查");
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
        granted = ok;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    if (!granted) {
        axs_stealthcam_log(@"[perm] 麦克风权限请求 5 秒无响应，仍尝试激活音频会话");
    }
    return YES;
}

#pragma mark - 设备 / 会话搭建

- (AVCaptureDevice *)videoDeviceForPosition:(AVCaptureDevicePosition)position ultraWide:(BOOL)ultraWide {
    NSMutableArray<AVCaptureDeviceType> *types = [NSMutableArray array];
    if (position == AVCaptureDevicePositionBack) {
        if (ultraWide) [types addObject:AVCaptureDeviceTypeBuiltInUltraWideCamera];
        [types addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
        [types addObject:AVCaptureDeviceTypeBuiltInTelephotoCamera];
    } else {
        [types addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
    }
    AVCaptureDeviceDiscoverySession *discovery =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
                                                                mediaType:AVMediaTypeVideo
                                                                 position:position];
    // discovery 返回顺序不保证，按配置的优先级逐个匹配。
    for (AVCaptureDeviceType type in types) {
        for (AVCaptureDevice *device in discovery.devices) {
            if ([device.deviceType isEqualToString:type]) return device;
        }
    }
    return discovery.devices.firstObject;
}

- (AVCaptureSessionPreset)presetFromQuality {
    if (self.forcedPreset) return self.forcedPreset;   // 降级尝试的临时覆盖
    switch ([self cfgInt:@"videoQuality" def:0]) {
        case 1:  return AVCaptureSessionPreset1280x720;
        case 2:  return AVCaptureSessionPreset640x480;
        default: return AVCaptureSessionPresetHigh;
    }
}

// startRunning 重试（相机可能被短暂占用；重试间隔 0.5 秒，共 3 次）。
- (BOOL)axs_tryStartRunning:(NSString *)tag {
    for (int attempt = 1; attempt <= 3; attempt++) {
        // v12：每次尝试前补装策略补丁。私有监控类随 Celestial 惰性加载，
        // 第一次建会话会强制其注册进 runtime，此后的尝试即可命中。
        axs_stealthcam_installPolicyPatch();
        [self.session startRunning];
        if (self.session.isRunning) {
            if (attempt > 1) axs_stealthcam_log(@"[%@] 第 %d 次尝试进入 running 成功", tag, attempt);
            return YES;
        }
        axs_stealthcam_log(@"[%@] startRunning 第 %d 次未进入 running（错误码见 [session] 行）", tag, attempt);
        [NSThread sleepForTimeInterval:0.5];
    }
    return NO;
}

- (void)applyFrameRateToDevice:(AVCaptureDevice *)device {
    NSInteger fps = [self cfgInt:@"videoFPS" def:0] == 1 ? 60 : 30;
    CMTime duration = CMTimeMake(1, (int32_t)fps);
    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        axs_stealthcam_log(@"[fps] lockForConfiguration 失败: %@", error.localizedDescription);
        return;
    }
    BOOL supported = NO;
    for (AVFrameRateRange *range in device.activeFormat.videoSupportedFrameRateRanges) {
        if (CMTimeCompare(duration, range.minFrameDuration) >= 0 &&
            CMTimeCompare(duration, range.maxFrameDuration) <= 0) {
            supported = YES;
            break;
        }
    }
    if (supported) {
        device.activeVideoMinFrameDuration = duration;
        device.activeVideoMaxFrameDuration = duration;
    }
    [device unlockForConfiguration];
}

- (void)applyTorchToDevice:(AVCaptureDevice *)device {
    if (![self cfgBool:@"torchEnabled" def:NO]) return;
    if (device.position != AVCaptureDevicePositionBack || !device.hasTorch) return;
    NSError *error = nil;
    if (![device lockForConfiguration:&error]) return;
    if ([device isTorchModeSupported:AVCaptureTorchModeOn]) {
        float level = (float)[self cfgDouble:@"torchLevel" def:0.5];
        level = MAX(0.1f, MIN(1.0f, level));
        [device setTorchModeOnWithLevel:level error:&error];
        if (error) axs_stealthcam_log(@"[torch] 开启失败: %@", error.localizedDescription);
    }
    [device unlockForConfiguration];
}

- (void)disableTorchForDevice:(AVCaptureDevice *)device {
    if (!device || !device.hasTorch) return;
    @try {
        [device lockForConfiguration:nil];
        [device setTorchMode:AVCaptureTorchModeOff];
        [device unlockForConfiguration];
    } @catch (__unused NSException *e) {}
}

- (BOOL)activateAudioSessionForRecording:(BOOL)record {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *category = record ? AVAudioSessionCategoryPlayAndRecord : AVAudioSessionCategoryRecord;
    NSUInteger options = AVAudioSessionCategoryOptionAllowBluetooth;
    if ([self cfgBool:@"mixWithOthers" def:YES]) {
        options |= AVAudioSessionCategoryOptionMixWithOthers;
    }
    if (record) options |= AVAudioSessionCategoryOptionDefaultToSpeaker;
    NSError *error = nil;
    [session setCategory:category withOptions:options error:&error];
    if (error) {
        axs_stealthcam_log(@"[audio] setCategory 失败: %@", error.localizedDescription);
        return NO;
    }
    [session setActive:YES error:&error];
    if (error) {
        axs_stealthcam_log(@"[audio] setActive 失败: %@", error.localizedDescription);
        return NO;
    }
    return YES;
}

- (void)deactivateAudioSessionIfIdle {
    if (self.axs_stealthcam_isVideoRecording || self.axs_stealthcam_isAudioRecording) return;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

// 搭建视频会话。withMovie=YES 时额外加入录像输出（拍照输出始终加入，便于录像中抓拍）。
- (BOOL)setupSessionWithMovieOutput:(BOOL)withMovie recordAudio:(BOOL)recordAudio {
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    session.sessionPreset = [self presetFromQuality];

    AVCaptureDevicePosition position = [self cfgInt:@"cameraPosition" def:0] == 1
        ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    BOOL ultraWide = [self cfgBool:@"ultraWide" def:NO];
    AVCaptureDevice *videoDevice = [self videoDeviceForPosition:position ultraWide:ultraWide];
    if (!videoDevice) {
        axs_stealthcam_log(@"[setup] 未找到可用摄像头 position=%ld", (long)position);
        return NO;
    }

    NSError *error = nil;
    AVCaptureDeviceInput *videoInput = [AVCaptureDeviceInput deviceInputWithDevice:videoDevice error:&error];
    if (error || !videoInput) {
        axs_stealthcam_log(@"[setup] 视频输入创建失败: %@", error.localizedDescription);
        return NO;
    }
    if (![session canAddInput:videoInput]) {
        axs_stealthcam_log(@"[setup] 无法加入视频输入");
        return NO;
    }
    [session addInput:videoInput];
    self.videoInput = videoInput;

    self.audioInput = nil;
    if (recordAudio) {
        AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        AVCaptureDeviceInput *audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&error];
        if (audioInput && [session canAddInput:audioInput]) {
            [session addInput:audioInput];
            self.audioInput = audioInput;
        } else {
            axs_stealthcam_log(@"[setup] 音频输入不可用，降级为无声: %@", error.localizedDescription);
        }
    }

    AVCapturePhotoOutput *photoOutput = [[AVCapturePhotoOutput alloc] init];
    if ([session canAddOutput:photoOutput]) {
        [session addOutput:photoOutput];
        self.photoOutput = photoOutput;
    } else {
        axs_stealthcam_log(@"[setup] 无法加入拍照输出");
        return NO;
    }

    self.movieOutput = nil;
    if (withMovie) {
        AVCaptureMovieFileOutput *movieOutput = [[AVCaptureMovieFileOutput alloc] init];
        if ([session canAddOutput:movieOutput]) {
            [session addOutput:movieOutput];
            self.movieOutput = movieOutput;
        } else {
            axs_stealthcam_log(@"[setup] 无法加入录像输出");
            return NO;
        }
    }

    [self applyFrameRateToDevice:videoDevice];
    [self applyTorchToDevice:videoDevice];
    if (recordAudio) [self activateAudioSessionForRecording:YES];

    self.session = session;
    return YES;
}

- (void)teardownSession {
    self.tearingDown = YES;
    @try {
        if (self.movieOutput.isRecording) [self.movieOutput stopRecording];
        if (self.session.isRunning) [self.session stopRunning];
        [self disableTorchForDevice:self.videoInput.device];
    } @catch (__unused NSException *e) {}
    self.session = nil;
    self.videoInput = nil;
    self.audioInput = nil;
    self.photoOutput = nil;
    self.movieOutput = nil;
    self.photoTemporary = NO;
    self.tearingDown = NO;
    [self deactivateAudioSessionIfIdle];
}

#pragma mark - 落盘路径

- (NSString *)fileBaseNameForType:(NSString *)type {
    NSDate *now = [NSDate date];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyyMMdd";
    NSString *date = [formatter stringFromDate:now];
    formatter.dateFormat = @"HHmmssSSS";
    NSString *time = [formatter stringFromDate:now];

    NSString *tpl = [self cfgString:@"filenameTemplate" def:@"SC-{date}-{type}"];
    if (tpl.length == 0) tpl = @"SC-{date}-{type}";
    NSString *base = tpl;
    base = [base stringByReplacingOccurrencesOfString:@"{date}" withString:date];
    base = [base stringByReplacingOccurrencesOfString:@"{time}" withString:time];
    base = [base stringByReplacingOccurrencesOfString:@"{type}" withString:type];
    base = [base stringByReplacingOccurrencesOfString:@"{seq}" withString:time];

    NSCharacterSet *illegal = [NSCharacterSet characterSetWithCharactersInString:@"/:\\?%*|\"<>"];
    base = [[base componentsSeparatedByCharactersInSet:illegal] componentsJoinedByString:@"_"];
    if (base.length == 0) base = [NSString stringWithFormat:@"SC-%@-%@", date, type];
    return base;
}

- (NSURL *)outputURLForType:(NSString *)type ext:(NSString *)ext {
    NSString *folder = [self cfgString:@"saveFolder" def:@"StealthCam"];
    folder = folder.lastPathComponent;  // 只取末级目录，防止路径穿越
    if (folder.length == 0) folder = @"StealthCam";
    NSString *directory = [@"/var/mobile/Media" stringByAppendingPathComponent:folder];

    NSError *error = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:&error];
    if (error) axs_stealthcam_log(@"[path] 创建目录失败 %@: %@", directory, error.localizedDescription);
    axs_stealthcam_chownToMobile(directory);  // 目录归属交给 mobile，便于 Filza 直接管理

    NSString *fileName = [NSString stringWithFormat:@"%@.%@", [self fileBaseNameForType:type], ext];
    return [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:fileName]];
}

#pragma mark - 相册（best-effort，失败不影响文件落盘）

- (void)saveImageToLibrary:(NSURL *)url {
    if (![self cfgBool:@"saveToPhotos" def:YES]) return;
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus s) {
                if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) {
                    [self performSaveImage:url];
                } else {
                    axs_stealthcam_log(@"[相册] 未授权，照片仅保存到文件");
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self performSaveImage:url];
        } else {
            axs_stealthcam_log(@"[相册] 状态 %ld，照片仅保存到文件", (long)status);
        }
    } @catch (NSException *e) {
        axs_stealthcam_log(@"[相册] 保存照片异常: %@", e.reason);
    }
}

- (void)performSaveImage:(NSURL *)url {
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetCreationRequest creationRequestForAssetFromImageAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        if (success) axs_stealthcam_log(@"[相册] 照片已保存: %@", url.lastPathComponent);
        else axs_stealthcam_log(@"[相册] 照片保存失败: %@", error.localizedDescription);
    }];
}

- (void)saveVideoToLibrary:(NSURL *)url {
    if (![self cfgBool:@"saveToPhotos" def:YES]) return;
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus s) {
                if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) {
                    [self performSaveVideo:url];
                } else {
                    axs_stealthcam_log(@"[相册] 未授权，视频仅保存到文件");
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self performSaveVideo:url];
        } else {
            axs_stealthcam_log(@"[相册] 状态 %ld，视频仅保存到文件", (long)status);
        }
    } @catch (NSException *e) {
        axs_stealthcam_log(@"[相册] 保存视频异常: %@", e.reason);
    }
}

- (void)performSaveVideo:(NSURL *)url {
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        if (success) axs_stealthcam_log(@"[相册] 视频已保存: %@", url.lastPathComponent);
        else axs_stealthcam_log(@"[相册] 视频保存失败: %@", error.localizedDescription);
    }];
}

#pragma mark - 反馈 / 状态广播

- (void)fireHaptic {
    if (![self cfgBool:@"hapticFeedback" def:YES]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.feedbackGenerator) {
            self.feedbackGenerator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        }
        [self.feedbackGenerator prepare];
        [self.feedbackGenerator impactOccurred];
    });
}

- (void)broadcastState {
    // v10 双进程竞争：状态文件带录像归属 PID。
    // 本进程停止录像时只清自己拥有的录像位，绝不抹掉对端（守护进程）正在录制的状态。
    NSMutableDictionary *state =
        [[NSDictionary dictionaryWithContentsOfFile:AxsStealthCamStatePath] mutableCopy];
    if (!state) state = [NSMutableDictionary dictionary];
    int myPid = (int)getpid();
    if (self.axs_stealthcam_isVideoRecording) {
        state[AxsStealthCamStateVideo] = @YES;
        state[AxsStealthCamStateVideoOwner] = @(myPid);
    } else {
        if ([state[AxsStealthCamStateVideoOwner] intValue] == myPid) {
            state[AxsStealthCamStateVideo] = @NO;
        }
    }
    state[AxsStealthCamStateAudio] = @(self.axs_stealthcam_isAudioRecording);
    [state writeToFile:AxsStealthCamStatePath atomically:YES];
    // Darwin 通知不携带 userInfo，CC 模块收到后读取状态文件。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsStealthCamNotifyState, NULL, NULL, YES);
}

#pragma mark - 录像

- (void)axs_stealthcam_startVideo {
    dispatch_async(self.sessionQueue, ^{
        [self innerStartVideo];
    });
}

- (void)axs_stealthcam_stopVideo {
    dispatch_async(self.sessionQueue, ^{
        [self innerStopVideo];
    });
}

- (void)axs_stealthcam_toggleVideo {
    if (self.axs_stealthcam_isVideoRecording) [self axs_stealthcam_stopVideo];
    else [self axs_stealthcam_startVideo];
}

- (void)innerStartVideo {
    if (self.axs_stealthcam_isVideoRecording) {
        axs_stealthcam_log(@"[video] 已在录制，忽略重复启动");
        return;
    }
    // 双进程竞争让路：对端（mediaserverd 或 SpringBoard）已在录像时本进程不重复录。
    NSDictionary *existingState = [NSDictionary dictionaryWithContentsOfFile:AxsStealthCamStatePath];
    if ([existingState[AxsStealthCamStateVideo] boolValue] &&
        [existingState[AxsStealthCamStateVideoOwner] intValue] != (int)getpid()) {
        axs_stealthcam_log(@"[video] 对端进程(pid=%d)正在录像，本进程让路",
            [existingState[AxsStealthCamStateVideoOwner] intValue]);
        return;
    }
    if (![self cfgBool:@"recordVideo" def:YES]) {
        axs_stealthcam_log(@"[video] 录像功能已在设置中关闭");
        [self broadcastState];
        return;
    }
    if (![self ensureVideoPermission]) {
        [self broadcastState];
        return;
    }

    // 配置回显：确认面板改动确实生效（排查"设置没效果"）。
    axs_stealthcam_log(@"[video] 配置: pos=%ld quality=%ld fps=%ld recordAudio=%d ultraWide=%d torch=%d",
        (long)[self cfgInt:@"cameraPosition" def:0],
        (long)[self cfgInt:@"videoQuality" def:0],
        (long)[self cfgInt:@"videoFPS" def:0],
        (int)[self cfgBool:@"recordAudio" def:YES],
        (int)[self cfgBool:@"ultraWide" def:NO],
        (int)[self cfgBool:@"torchEnabled" def:NO]);

    BOOL recordAudio = [self cfgBool:@"recordAudio" def:YES];
    if (recordAudio && ![self ensureAudioPermission]) recordAudio = NO;

    if (![self setupSessionWithMovieOutput:YES recordAudio:recordAudio]) {
        [self broadcastState];
        return;
    }

    // 启动降级矩阵：常规 → 去麦克风 → 中画质，逐级排查系统拒绝原因。
    BOOL started = [self axs_tryStartRunning:@"video"];
    if (!started) {
        axs_stealthcam_log(@"[video] 常规启动失败，降级尝试 1：去掉音频输入");
        [self teardownSession];
        if ([self setupSessionWithMovieOutput:YES recordAudio:NO]) {
            started = [self axs_tryStartRunning:@"video-无音频"];
        }
    }
    if (!started) {
        axs_stealthcam_log(@"[video] 降级尝试 2：中画质 + 无音频");
        [self teardownSession];
        self.forcedPreset = AVCaptureSessionPresetMedium;
        if ([self setupSessionWithMovieOutput:YES recordAudio:NO]) {
            started = [self axs_tryStartRunning:@"video-中画质"];
        }
        self.forcedPreset = nil;
    }
    if (!started) {
        axs_stealthcam_log(@"[video] 所有启动方式均被拒绝，会话无法运行（见上方 [session] 运行时错误码）");
        [self teardownSession];
        [self broadcastState];
        return;
    }

    NSURL *url = [self outputURLForType:@"video" ext:@"mov"];
    self.currentVideoURL = url;
    self.videoSegments = [NSMutableArray arrayWithObject:url];
    [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
    self.axs_stealthcam_isVideoRecording = YES;
    axs_stealthcam_log(@"[video] 开始录制: %@", url.path);
    [self fireHaptic];
    [self broadcastState];
}

- (void)innerStopVideo {
    if (!self.axs_stealthcam_isVideoRecording) {
        axs_stealthcam_log(@"[video] 当前未在录制，忽略停止");
        return;
    }
    self.axs_stealthcam_isVideoRecording = NO;
    [self disableTorchForDevice:self.videoInput.device];
    if (self.movieOutput.isRecording) {
        [self.movieOutput stopRecording];
    } else if (self.videoSegments.count > 0) {
        // 录像曾被系统打断、输出已自动收尾（不会再有 delegate 回调）：直接分段收尾。
        axs_stealthcam_log(@"[video] 停止请求到达时无活动录制，直接收尾 %lu 个分段",
            (unsigned long)self.videoSegments.count);
        dispatch_async(self.sessionQueue, ^{
            [self finalizeVideoSegments];
        });
        [self fireHaptic];
        [self broadcastState];
        return;
    }
    axs_stealthcam_log(@"[video] 停止录制，等待文件收尾");
    [self fireHaptic];
    [self broadcastState];
    // 兜底：若 delegate 因异常未回调，5 秒后强制拆除会话。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), self.sessionQueue, ^{
        if (self.session) [self teardownSession];
    });
}

#pragma mark - 拍照

- (void)axs_stealthcam_capturePhoto {
    dispatch_async(self.sessionQueue, ^{
        [self innerCapturePhoto];
    });
}

- (void)innerCapturePhoto {
    if (![self cfgBool:@"recordPhoto" def:YES]) {
        axs_stealthcam_log(@"[photo] 拍照功能已在设置中关闭");
        return;
    }
    if (![self ensureVideoPermission]) return;

    axs_stealthcam_log(@"[photo] 配置: pos=%ld ultraWide=%d",
        (long)[self cfgInt:@"cameraPosition" def:0],
        (int)[self cfgBool:@"ultraWide" def:NO]);

    if (self.axs_stealthcam_isVideoRecording && self.photoOutput) {
        // 录像中复用当前 session 的拍照输出。
        [self capturePhotoNow];
        return;
    }

    // 非录像状态：临时搭建一个仅拍照的 session。
    if (self.session) [self teardownSession];
    if (![self setupSessionWithMovieOutput:NO recordAudio:NO]) return;
    BOOL started = [self axs_tryStartRunning:@"photo"];
    if (!started) {
        axs_stealthcam_log(@"[photo] 降级尝试：中画质重建会话");
        [self teardownSession];
        self.forcedPreset = AVCaptureSessionPresetMedium;
        if ([self setupSessionWithMovieOutput:NO recordAudio:NO]) {
            started = [self axs_tryStartRunning:@"photo-中画质"];
        }
        self.forcedPreset = nil;
    }
    if (!started) {
        axs_stealthcam_log(@"[photo] 所有启动方式均被拒绝（见上方 [session] 运行时错误码）");
        [self teardownSession];
        return;
    }
    self.photoTemporary = YES;
    [self capturePhotoNow];
}

- (void)capturePhotoNow {
    if (!self.photoOutput) {
        axs_stealthcam_log(@"[photo] photoOutput 不存在");
        return;
    }
    self.lastPhotoURL = [self outputURLForType:@"photo" ext:@"jpg"];
    AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
    settings.flashMode = AVCaptureFlashModeOff;
    // 质量优先级是单次拍照设置 AVCapturePhotoSettings 的属性；
    // AVCapturePhotoOutput 上对应的是 maxPhotoQualityPrioritization（能力上限），勿混淆。
    if ([settings respondsToSelector:@selector(setPhotoQualityPrioritization:)]) {
        settings.photoQualityPrioritization = AVCapturePhotoQualityPrioritizationBalanced;
    }
    [self.photoOutput capturePhotoWithSettings:settings delegate:self];
    axs_stealthcam_log(@"[photo] 触发拍照: %@", self.lastPhotoURL.path);
    // 兜底：若 delegate 因异常始终不回调，10 秒后强制拆除临时会话，避免相机被长期占用。
    if (self.photoTemporary) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), self.sessionQueue, ^{
            if (self.photoTemporary && self.session) {
                axs_stealthcam_log(@"[photo] 拍照回调超时，强制拆除临时会话");
                [self teardownSession];
            }
        });
    }
}

#pragma mark - 纯录音

- (void)axs_stealthcam_startAudio {
    dispatch_async(self.sessionQueue, ^{
        [self innerStartAudio];
    });
}

- (void)axs_stealthcam_stopAudio {
    dispatch_async(self.sessionQueue, ^{
        [self innerStopAudio];
    });
}

- (void)axs_stealthcam_toggleAudio {
    if (self.axs_stealthcam_isAudioRecording) [self axs_stealthcam_stopAudio];
    else [self axs_stealthcam_startAudio];
}

- (void)innerStartAudio {
    if (self.axs_stealthcam_isAudioRecording) {
        axs_stealthcam_log(@"[audio] 已在录音，忽略重复启动");
        return;
    }
    if (![self ensureAudioPermission]) {
        [self broadcastState];
        return;
    }
    if (![self activateAudioSessionForRecording:YES]) {
        [self broadcastState];
        return;
    }

    NSURL *url = [self outputURLForType:@"audio" ext:@"m4a"];
    NSError *error = nil;
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @44100.0,
        AVNumberOfChannelsKey: @2,
        AVEncoderAudioQualityKey: @(AVAudioQualityHigh),
        AVEncoderBitRateKey: @128000,
    };
    AVAudioRecorder *recorder = [[AVAudioRecorder alloc] initWithURL:url settings:settings error:&error];
    if (error || !recorder) {
        axs_stealthcam_log(@"[audio] 创建录音器失败: %@", error.localizedDescription);
        [self broadcastState];
        return;
    }
    recorder.delegate = self;
    [recorder prepareToRecord];
    if (![recorder record]) {
        axs_stealthcam_log(@"[audio] record 启动失败");
        [self broadcastState];
        return;
    }
    self.audioRecorder = recorder;
    self.axs_stealthcam_isAudioRecording = YES;
    axs_stealthcam_log(@"[audio] 开始录音: %@", url.path);
    [self fireHaptic];
    [self broadcastState];
}

- (void)innerStopAudio {
    if (!self.axs_stealthcam_isAudioRecording) {
        axs_stealthcam_log(@"[audio] 当前未在录音，忽略停止");
        return;
    }
    self.axs_stealthcam_isAudioRecording = NO;
    [self.audioRecorder stop];
    axs_stealthcam_log(@"[audio] 停止录音");
    [self fireHaptic];
    [self broadcastState];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), self.sessionQueue, ^{
        self.audioRecorder = nil;
        [self deactivateAudioSessionIfIdle];
    });
}

#pragma mark - stopRunning 拦截判断

- (BOOL)axs_stealthcam_ownsSession:(AVCaptureSession *)session {
    return session != nil && session == self.session;
}

- (BOOL)axs_stealthcam_shouldBlockStopRunningForSession:(AVCaptureSession *)session {
    if (session != self.session) return NO;          // 非本引擎会话，放行（不影响系统相机等）
    if (self.tearingDown) return NO;                  // 本引擎主动拆除，放行
    if (![self cfgBool:@"lockScreenRecord" def:YES]) return NO;
    return self.axs_stealthcam_isVideoRecording || self.photoTemporary;
}

#pragma mark - AVCapturePhotoCaptureDelegate

- (void)captureOutput:(AVCapturePhotoOutput *)output
didFinishProcessingPhoto:(AVCapturePhoto *)photo
                error:(NSError *)error {
    if (error) {
        axs_stealthcam_log(@"[photo] 拍照失败: %@", error.localizedDescription);
        // 临时拍照会话失败时也要拆除，否则相机持续占用、指示灯常亮。
        if (self.photoTemporary) {
            dispatch_async(self.sessionQueue, ^{
                [self teardownSession];
            });
        }
        return;
    }
    NSData *data = [photo fileDataRepresentation];
    NSURL *url = self.lastPhotoURL;
    if (!url) url = [self outputURLForType:@"photo" ext:@"jpg"];
    if (data) {
        [data writeToURL:url atomically:YES];
        axs_stealthcam_log(@"[photo] 已保存: %@ (%lu bytes)", url.path, (unsigned long)data.length);
        [self saveImageToLibrary:url];
    } else {
        axs_stealthcam_log(@"[photo] 照片数据为空");
    }
    [self fireHaptic];
    if (self.photoTemporary) {
        dispatch_async(self.sessionQueue, ^{
            [self teardownSession];
        });
    }
}

#pragma mark - AVCaptureFileOutputRecordingDelegate

- (void)captureOutput:(AVCaptureFileOutput *)output
didFinishRecordingToOutputFileAtURL:(NSURL *)outputFileURL
      fromConnections:(NSArray<AVCaptureConnection *> *)connections
                error:(NSError *)error {
    if (error) {
        axs_stealthcam_log(@"[video] 录制结束带错误: %@", error.localizedDescription);
    }
    axs_stealthcam_chownToMobile(outputFileURL.path);
    axs_stealthcam_log(@"[video] 文件已完成: %@", outputFileURL.path);

    if (self.axs_stealthcam_isVideoRecording) {
        // 录像期望仍在 → 这是系统打断导致的自动收尾：保留分段，等中断结束续录。
        if (!self.videoSegments) self.videoSegments = [NSMutableArray array];
        [self.videoSegments addObject:outputFileURL];
        axs_stealthcam_log(@"[video] 分段已保留（共 %lu 段），等待中断结束后续录",
            (unsigned long)self.videoSegments.count);
        return;  // 不拆会话：续录还要用
    }
    [self.videoSegments addObject:outputFileURL];
    dispatch_async(self.sessionQueue, ^{
        [self finalizeVideoSegments];
    });
}

// v13：收尾——单段直接入库；多段用 AVMutableComposition 直通合并后再入库
// （对标 SneakyCam 的 mergeVideoSegments：Passthrough 不重编码、无损拼接）。
- (void)finalizeVideoSegments {
    NSArray<NSURL *> *segments = self.videoSegments ?: @[];
    self.videoSegments = nil;
    NSURL *first = segments.firstObject;

    if (segments.count <= 1) {
        if (first) {
            axs_stealthcam_log(@"[video] 单段收尾: %@", first.path);
            [self saveVideoToLibrary:first];
        }
        [self teardownSession];
        return;
    }

    axs_stealthcam_log(@"[video] 开始合并 %lu 个分段（直通、不重编码）",
        (unsigned long)segments.count);
    AVMutableComposition *composition = [AVMutableComposition composition];
    for (NSString *mediaType in @[AVMediaTypeVideo, AVMediaTypeAudio]) {
        AVMutableCompositionTrack *track =
            [composition addMutableTrackWithMediaType:mediaType
                                     preferredTrackID:kCMPersistentTrackID_Invalid];
        if (!track) continue;
        CMTime cursor = kCMTimeZero;
        for (NSURL *seg in segments) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:seg options:nil];
            NSArray<AVAssetTrack *> *assetTracks = [asset tracksWithMediaType:mediaType];
            if (assetTracks.count == 0) continue;
            NSError *insertError = nil;
            BOOL ok = [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, asset.duration)
                                     ofTrack:assetTracks.firstObject
                                      atTime:cursor
                                       error:&insertError];
            if (!ok) {
                axs_stealthcam_log(@"[video] 分段 %@ 的%@轨插入失败: %@",
                    seg.lastPathComponent, mediaType, insertError.localizedDescription);
            }
            cursor = CMTimeAdd(cursor, asset.duration);
        }
    }

    NSURL *mergedURL = [self outputURLForType:@"video" ext:@"mov"];
    AVAssetExportSession *exporter =
        [AVAssetExportSession exportSessionWithAsset:composition
                                          presetName:AVAssetExportPresetPassthrough];
    if (!exporter) {
        axs_stealthcam_log(@"[video] ✘ 创建导出会话失败，降级保存首段");
        [self saveVideoToLibrary:first];
        [self teardownSession];
        return;
    }
    exporter.outputURL = mergedURL;
    exporter.outputFileType = AVFileTypeQuickTimeMovie;
    __weak typeof(self) weakSelf = self;
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        __strong typeof(weakSelf) self = weakSelf;
        dispatch_async(self.sessionQueue, ^{
            if (exporter.status == AVAssetExportSessionStatusCompleted) {
                axs_stealthcam_chownToMobile(mergedURL.path);
                axs_stealthcam_log(@"[video] ✔ 分段合并完成: %@ (%lu bytes)",
                    mergedURL.path, (unsigned long)[[NSFileManager defaultManager]
                        attributesOfItemAtPath:mergedURL.path error:nil].fileSize);
                [self saveVideoToLibrary:mergedURL];
            } else {
                axs_stealthcam_log(@"[video] ✘ 分段合并失败 status=%ld error=%@，降级保存首段",
                    (long)exporter.status, exporter.error.localizedDescription);
                [self saveVideoToLibrary:first];
            }
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSURL *seg in segments) {
                [fm removeItemAtURL:seg error:nil];
            }
            [self teardownSession];
        });
    }];
}

#pragma mark - AVAudioRecorderDelegate

- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)flag {
    axs_stealthcam_log(@"[audio] 录音完成 success=%d", flag);
}

#pragma mark - 诊断（结果全部写入 /var/mobile/Library/StealthCam.log）

- (void)axs_stealthcam_runDiagnostics {
    dispatch_async(self.sessionQueue, ^{
        [self innerRunDiagnostics];
    });
}

- (void)innerRunDiagnostics {
    axs_stealthcam_log(@"========== 诊断开始 ==========");
    axs_stealthcam_log(@"[diag] enabled=%d", (int)[self cfgBool:@"enabled" def:NO]);
    axs_stealthcam_log(@"[diag] cameraPosition=%ld ultraWide=%d videoQuality=%ld videoFPS=%ld",
        (long)[self cfgInt:@"cameraPosition" def:0],
        (int)[self cfgBool:@"ultraWide" def:NO],
        (long)[self cfgInt:@"videoQuality" def:0],
        (long)[self cfgInt:@"videoFPS" def:0]);
    axs_stealthcam_log(@"[diag] recordVideo=%d recordPhoto=%d recordAudio=%d audioOnly=%d lockScreenRecord=%d saveToPhotos=%d",
        (int)[self cfgBool:@"recordVideo" def:YES],
        (int)[self cfgBool:@"recordPhoto" def:YES],
        (int)[self cfgBool:@"recordAudio" def:YES],
        (int)[self cfgBool:@"audioOnly" def:NO],
        (int)[self cfgBool:@"lockScreenRecord" def:YES],
        (int)[self cfgBool:@"saveToPhotos" def:YES]);
    axs_stealthcam_log(@"[diag] 当前状态: isVideoRecording=%d isAudioRecording=%d session=%@",
        (int)self.axs_stealthcam_isVideoRecording,
        (int)self.axs_stealthcam_isAudioRecording,
        self.session ? @"存在" : @"无");

    axs_stealthcam_log(@"[diag] 相机权限状态=%ld（0未决定 1受限 2拒绝 3已授权）",
        (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]);
    axs_stealthcam_log(@"[diag] 麦克风权限状态=%ld",
        (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]);

    AVCaptureDevice *back = [self videoDeviceForPosition:AVCaptureDevicePositionBack ultraWide:NO];
    AVCaptureDevice *front = [self videoDeviceForPosition:AVCaptureDevicePositionFront ultraWide:NO];
    AVCaptureDevice *mic = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
    axs_stealthcam_log(@"[diag] 设备发现: 后置=%@ 前置=%@ 麦克风=%@",
        back.uniqueID ?: @"无", front.uniqueID ?: @"无", mic.uniqueID ?: @"无");

    // 录像形态会话搭建 + 启动测试（完整走一遍视频链路，含降级矩阵，输出逐项结果）。
    if ([self setupSessionWithMovieOutput:YES recordAudio:YES]) {
        BOOL running = [self axs_tryStartRunning:@"diag"];
        axs_stealthcam_log(@"[diag] startRunning 结果 isRunning=%d", (int)running);
        if (running) {
            axs_stealthcam_log(@"[diag] ✔ 相机会话可正常启动 → 录像/拍照链路本身可用");
        } else {
            axs_stealthcam_log(@"[diag] ✘ 会话无法进入 running（相机策略/权限/占用问题，错误码见上方 [session] 行）");
        }
        self.tearingDown = YES;
        [self.session stopRunning];
        self.session = nil;
        self.videoInput = nil;
        self.audioInput = nil;
        self.photoOutput = nil;
        self.movieOutput = nil;
        self.tearingDown = NO;
        [self deactivateAudioSessionIfIdle];
    } else {
        axs_stealthcam_log(@"[diag] ✘ 会话搭建失败（见上方 [setup] 行的具体原因）");
    }
    axs_stealthcam_log(@"========== 诊断结束（请把本文件完整发给开发者）==========");
}

@end
