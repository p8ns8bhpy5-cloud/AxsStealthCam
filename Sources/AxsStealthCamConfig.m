#import "AxsStealthCamConfig.h"
#import "AxsStealthCamPreferences.h"

@interface AxsStealthCamConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void axs_stealthcam_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsStealthCamConfig *config = (__bridge AxsStealthCamConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config axs_stealthcam_reload];
    });
}

@implementation AxsStealthCamConfig

+ (instancetype)axs_stealthcam_shared {
    static AxsStealthCamConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.axs.stealthcam.preferences", DISPATCH_QUEUE_SERIAL);
        [self axs_stealthcam_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_stealthcam_preferencesDidChange,
            (__bridge CFStringRef)AxsStealthCamPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self axs_stealthcam_reload]; });
    }
    return self;
}

- (void)axs_stealthcam_reload {
    self.snapshot = axs_stealthcam_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:AxsStealthCamPreferencesChanged object:self];
    });
}

- (id)axs_stealthcam_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (NSInteger)axs_stealthcam_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue {
    id value = [self axs_stealthcam_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value integerValue];
    return defaultValue;
}

- (BOOL)axs_stealthcam_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue {
    id value = [self axs_stealthcam_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    return defaultValue;
}

- (double)axs_stealthcam_doubleForKey:(NSString *)key defaultValue:(double)defaultValue {
    id value = [self axs_stealthcam_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value doubleValue];
    return defaultValue;
}

- (NSString *)axs_stealthcam_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue {
    id value = [self axs_stealthcam_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
        return (NSString *)value;
    }
    return defaultValue;
}

- (BOOL)axs_stealthcam_isEnabled {
    id value = [self axs_stealthcam_valueForKey:@"enabled" defaultValue:@(NO)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : NO;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
