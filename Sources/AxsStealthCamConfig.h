#pragma once

#import <Foundation/Foundation.h>

@interface AxsStealthCamConfig : NSObject

+ (instancetype)axs_stealthcam_shared;

- (BOOL)axs_stealthcam_isEnabled;
- (id)axs_stealthcam_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (NSInteger)axs_stealthcam_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue;
- (BOOL)axs_stealthcam_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue;
- (double)axs_stealthcam_doubleForKey:(NSString *)key defaultValue:(double)defaultValue;
- (NSString *)axs_stealthcam_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue;
- (void)axs_stealthcam_reload;

@end

// 配置键约定（面板与采集引擎共用同一套键名；面板是唯一写入方）。
//
// enabled            BOOL    总开关（默认 NO）
// cameraPosition     0/1     0 后置（默认） / 1 前置
// ultraWide          BOOL    后置优先超广角（默认 NO）
// videoQuality       0/1/2   0 高清（默认） / 1 中等 / 2 低清
// videoFPS           0/1     0 30fps（默认） / 1 60fps
// recordVideo        BOOL    允许录像（默认 YES）
// recordPhoto        BOOL    允许拍照（默认 YES）
// recordAudio        BOOL    视频同时录音（默认 YES）
// audioOnly          BOOL    纯录音模式（独立 AVAudioRecorder，默认 NO）
// mixWithOthers      BOOL    与其他 App 混音（默认 YES）
// saveToPhotos       BOOL    同时写入系统相册（默认 YES）
// saveFolder         string  /var/mobile/Media/ 下的保存目录名（默认 StealthCam）
// filenameTemplate   string  文件名模板，支持 {date}/{time}/{type}/{seq}
// torchEnabled       BOOL    录像/拍照时开启手电筒（默认 NO）
// torchLevel         double  手电筒亮度 0.1~1.0（默认 0.5）
// hapticFeedback     BOOL    启停震动反馈（默认 YES）
// lockScreenRecord   BOOL    锁屏/后台持续录制（默认 YES，拦截 stopRunning）
// locationEnabled    BOOL    写入拍摄位置（默认 NO，best-effort）
// gesture            0..3    0 双击音量下（默认）/ 1 长按音量下 / 2 双击音量上 / 3 上下同按
