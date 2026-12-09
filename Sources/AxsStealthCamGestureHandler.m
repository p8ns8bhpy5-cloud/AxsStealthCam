#import "AxsStealthCamGestureHandler.h"
#import "AxsStealthCamConfig.h"
#import "AxsStealthCamRecorder.h"
#import "AxsStealthCamTrace.h"

// 手势类型（与面板 RadioGroup 一致）
typedef NS_ENUM(NSInteger, AxsStealthCamGesture) {
    AxsStealthCamGestureDoubleTapDown = 0,  // 双击音量下
    AxsStealthCamGestureLongPressDown  = 1,  // 长按音量下
    AxsStealthCamGestureDoubleTapUp   = 2,  // 双击音量上
    AxsStealthCamGestureBothButtons   = 3,  // 上 + 下 同按
};

static const NSTimeInterval kDoubleTapWindow = 0.40;
static const NSTimeInterval kLongPressDelay  = 0.60;
static const NSTimeInterval kComboWindow      = 0.25;

@interface AxsStealthCamGestureHandler ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) NSTimeInterval lastDownPress;
@property (nonatomic, assign) NSTimeInterval lastUpPress;
@property (nonatomic, assign) NSTimeInterval comboDownTime;
@property (nonatomic, assign) NSTimeInterval comboUpTime;
@property (nonatomic, strong) dispatch_source_t longPressTimer;
@property (nonatomic, assign) BOOL longPressFired;
@end

@implementation AxsStealthCamGestureHandler

+ (instancetype)axs_stealthcam_sharedHandler {
    static AxsStealthCamGestureHandler *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.axs.stealthcam.gesture", DISPATCH_QUEUE_SERIAL);
        _lastDownPress = 0;
        _lastUpPress = 0;
        _comboDownTime = 0;
        _comboUpTime = 0;
        _longPressFired = NO;
    }
    return self;
}

- (AxsStealthCamGesture)currentGesture {
    NSInteger g = [[AxsStealthCamConfig axs_stealthcam_shared]
        axs_stealthcam_integerForKey:@"gesture" defaultValue:0];
    if (g < 0 || g > 3) g = 0;
    return (AxsStealthCamGesture)g;
}

- (BOOL)enabled {
    return [[AxsStealthCamConfig axs_stealthcam_shared] axs_stealthcam_isEnabled];
}

- (void)fireToggle {
    if (![self enabled]) {
        axs_stealthcam_log(@"[gesture] 插件未启用，忽略触发");
        return;
    }
    BOOL audioOnly = [[AxsStealthCamConfig axs_stealthcam_shared]
        axs_stealthcam_boolForKey:@"audioOnly" defaultValue:NO];
    if (audioOnly) {
        axs_stealthcam_log(@"[gesture] 触发录音开关（仅录音模式）");
        [[AxsStealthCamRecorder axs_stealthcam_sharedRecorder] axs_stealthcam_toggleAudio];
    } else {
        axs_stealthcam_log(@"[gesture] 触发录像开关");
        [[AxsStealthCamRecorder axs_stealthcam_sharedRecorder] axs_stealthcam_toggleVideo];
    }
}

#pragma mark - 按下

- (void)axs_stealthcam_pressVolumeUp {
    dispatch_async(self.queue, ^{
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        AxsStealthCamGesture gesture = [self currentGesture];

        switch (gesture) {
            case AxsStealthCamGestureDoubleTapUp: {
                if (now - self.lastUpPress <= kDoubleTapWindow) {
                    self.lastUpPress = 0;
                    [self fireToggle];
                } else {
                    self.lastUpPress = now;
                }
                break;
            }
            case AxsStealthCamGestureBothButtons: {
                self.comboUpTime = now;
                if (now - self.comboDownTime <= kComboWindow) {
                    self.comboUpTime = 0;
                    self.comboDownTime = 0;
                    [self fireToggle];
                }
                break;
            }
            default:
                break;
        }
    });
}

- (void)axs_stealthcam_pressVolumeDown {
    dispatch_async(self.queue, ^{
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        AxsStealthCamGesture gesture = [self currentGesture];

        switch (gesture) {
            case AxsStealthCamGestureDoubleTapDown: {
                if (now - self.lastDownPress <= kDoubleTapWindow) {
                    self.lastDownPress = 0;
                    [self fireToggle];
                } else {
                    self.lastDownPress = now;
                }
                break;
            }
            case AxsStealthCamGestureLongPressDown: {
                if (self.longPressFired) break;
                [self armLongPress];
                break;
            }
            case AxsStealthCamGestureBothButtons: {
                self.comboDownTime = now;
                if (now - self.comboUpTime <= kComboWindow) {
                    self.comboUpTime = 0;
                    self.comboDownTime = 0;
                    [self fireToggle];
                }
                break;
            }
            default:
                break;
        }
    });
}

#pragma mark - 抬起

- (void)axs_stealthcam_releaseVolumeUp {
    dispatch_async(self.queue, ^{
        self.comboUpTime = 0;
    });
}

- (void)axs_stealthcam_releaseVolumeDown {
    dispatch_async(self.queue, ^{
        [self disarmLongPress];
        self.longPressFired = NO;
        self.comboDownTime = 0;
    });
}

#pragma mark - 长按定时器

- (void)armLongPress {
    [self disarmLongPress];
    __weak typeof(self) weakSelf = self;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, kLongPressDelay * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 0.1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!strongSelf.longPressFired) {
            strongSelf.longPressFired = YES;
            [strongSelf fireToggle];
        }
    });
    self.longPressTimer = timer;
    dispatch_resume(timer);
}

- (void)disarmLongPress {
    if (self.longPressTimer) {
        dispatch_source_cancel(self.longPressTimer);
        self.longPressTimer = nil;
    }
}

@end
