#import "AxsStealthCamRootListController.h"
#import "AxsStealthCamPreferences.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import "AxsStealthCamSliderCell.h"

// Prefs 是独立 bundle、不链接主 dylib；以下通知名必须与
// Headers/AxsStealthCamCommon.h 中的常量保持完全一致（跨进程 Darwin 通知）。
static NSString *const axs_stealthcam_notifyCapturePhoto = @"com.axs.stealthcam.capturePhoto";
static NSString *const axs_stealthcam_notifyToggleVideo   = @"com.axs.stealthcam.toggleVideo";
static NSString *const axs_stealthcam_notifyToggleAudio    = @"com.axs.stealthcam.toggleAudio";
static NSString *const axs_stealthcam_notifyDiagnose       = @"com.axs.stealthcam.diagnose";

@interface AxsStealthCamRootListController () <AxsStealthCamSliderCellHandler>
@end

// iOS SDK 将 system() 标记为 unavailable，且不同越狱环境的 killall 位置不同，
// 因此全部运行时解析，编译期不直接引用 system / 私有重启接口，避免编译失败。
static void axs_stealthcam_respringNow(void) {
    typedef int (*axs_system_fn)(const char *);
    axs_system_fn systemFn = (axs_system_fn)dlsym(RTLD_DEFAULT, "system");
    if (systemFn) {
        // 短路链：先找 PATH 中的 killall，再试 rootless/roothide 与系统绝对路径，
        // 用 || 保证只在第一个可用时执行一次，避免重复 kill 到重启中的 SpringBoard。
        int rc = systemFn("killall SpringBoard 2>/dev/null || "
                          "/var/jb/usr/bin/killall SpringBoard 2>/dev/null || "
                          "/usr/bin/killall SpringBoard 2>/dev/null");
        if (rc == 0) return;
    }
    // 兜底：SpringBoardServices 私有重启接口（系统提供且可加载时）。
    void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                       RTLD_NOW);
    if (sbs) {
        typedef void (*axs_relaunch_fn)(void);
        axs_relaunch_fn relaunch = (axs_relaunch_fn)dlsym(sbs, "SBSRelaunchSpringBoard");
        if (relaunch) relaunch();
    }
}

@implementation AxsStealthCamRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *items = [[self loadSpecifiersFromPlistName:@"AxsStealthCamRoot"
                                                           target:self] mutableCopy];
        [items addObject:[PSSpecifier preferenceSpecifierNamed:@"关于我们" target:self
                     set:nil get:nil detail:nil cell:PSGroupCell edit:nil]];
        [self axs_stealthcam_addButton:@"Sileo 越狱源" action:@selector(axs_stealthcam_openRepository:) to:items];
        [self axs_stealthcam_addButton:@"TG分享频道" action:@selector(axs_stealthcam_openTelegram:) to:items];
        [self axs_stealthcam_addButton:@"QQ交流群组" action:@selector(axs_stealthcam_openQQ:) to:items];
        _specifiers = items;
    }
    return _specifiers;
}

- (void)axs_stealthcam_addButton:(NSString *)title action:(SEL)action to:(NSMutableArray *)items {
    PSSpecifier *item = [PSSpecifier preferenceSpecifierNamed:title target:self
                          set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    item.buttonAction = action;
    [items addObject:item];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return nil;
    return axs_stealthcam_readPreferences()[key] ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;
    NSError *error = nil;
    if (!axs_stealthcam_writePreference(key, value, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifiers];
    }
}

- (void)axs_stealthcam_openURL:(NSURL *)url fallback:(NSURL *)fallback {
    if (!url) return;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        if (fallback) {
            [self axs_stealthcam_openURL:fallback fallback:nil];
        } else {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法打开链接"
                message:@"请确认已安装对应应用。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        }
    }];
}

- (void)axs_stealthcam_openRepository:(id)sender {
    NSString *source = @"https://axs66.github.io/pro";
    // Encode the entire URL as a path component, including its own delimiters.
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                              @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded = [source stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSURL *primary = [NSURL URLWithString:[@"sileo://source/" stringByAppendingString:encoded]];
    [self axs_stealthcam_openURL:primary fallback:[NSURL URLWithString:source]];
}

- (void)axs_stealthcam_openTelegram:(id)sender {
    [self axs_stealthcam_openURL:[NSURL URLWithString:@"tg://resolve?domain=wxfx8"]
                   fallback:[NSURL URLWithString:@"https://t.me/wxfx8"]];
}

- (void)axs_stealthcam_openQQ:(id)sender {
    [self axs_stealthcam_openURL:[NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal&version=1&uin=678055716&card_type=group&source=qrcode"] fallback:nil];
}

#pragma mark - 测试与触发（Darwin 通知 → SpringBoard 主 dylib）

- (void)axs_stealthcam_postDarwinNotification:(NSString *)name {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)name, NULL, NULL, YES);
}

- (void)axs_stealthcam_capturePhoto:(id)sender {
    [self axs_stealthcam_postDarwinNotification:axs_stealthcam_notifyCapturePhoto];
}

- (void)axs_stealthcam_toggleVideo:(id)sender {
    [self axs_stealthcam_postDarwinNotification:axs_stealthcam_notifyToggleVideo];
}

- (void)axs_stealthcam_toggleAudio:(id)sender {
    [self axs_stealthcam_postDarwinNotification:axs_stealthcam_notifyToggleAudio];
}

- (void)axs_stealthcam_runDiagnostics:(id)sender {
    [self axs_stealthcam_postDarwinNotification:axs_stealthcam_notifyDiagnose];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"诊断已执行"
        message:@"结果已写入 /var/mobile/Library/StealthCam.log\n\n请把该文件发给开发者用于定位问题。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 维护操作

- (void)axs_stealthcam_resetSettings:(id)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重置全部设置"
        message:@"将清除本插件的所有自定义配置并恢复默认值，确定继续吗？"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self performResetSettings];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performResetSettings {
    NSString *path = axs_stealthcam_preferencesPath();
    if (path.length) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:AxsStealthCamPreferencesDomain];
    [defaults removePersistentDomainForName:AxsStealthCamPreferencesDomain];
    [defaults synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsStealthCamPreferencesChanged, NULL, NULL, YES);
    [self reloadSpecifiers];
}

- (void)axs_stealthcam_respring:(id)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"注销桌面"
        message:@"将立即注销 SpringBoard（桌面会重启），确定继续吗？"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"注销" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            axs_stealthcam_respringNow();
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 滑条

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    if ([cell isKindOfClass:[AxsStealthCamSliderCell class]]) {
        AxsStealthCamSliderCell *sliderCell = (AxsStealthCamSliderCell *)cell;
        sliderCell.handler = self;
        [sliderCell axs_stealthcam_reloadState];
    }
}

- (double)axs_stealthcam_sliderValueForSpecifier:(PSSpecifier *)specifier {
    id value = [self readPreferenceValue:specifier];
    return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 0.0;
}

- (void)axs_stealthcam_setSliderValue:(double)value specifier:(PSSpecifier *)specifier {
    double minimum = [[specifier propertyForKey:@"min"] doubleValue];
    double maximum = [[specifier propertyForKey:@"max"] doubleValue];
    if (!isfinite(minimum)) minimum = 0.0;
    if (!isfinite(maximum) || maximum <= minimum) maximum = minimum + 1.0;
    if (!isfinite(value)) value = minimum;
    [self setPreferenceValue:@(fmax(minimum, fmin(maximum, value))) specifier:specifier];
}

@end
