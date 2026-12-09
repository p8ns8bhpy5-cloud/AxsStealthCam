#pragma once

#import <Foundation/Foundation.h>

// 主 dylib（SpringBoard 进程）与控制中心 CC bundle（ControlCenter 进程）之间
// 的跨进程 Darwin 通知名。Darwin 通知不携带 userInfo，状态一律走状态文件。

static NSString *const AxsStealthCamNotifyToggleVideo  = @"com.axs.stealthcam.toggleVideo";
static NSString *const AxsStealthCamNotifyStartVideo   = @"com.axs.stealthcam.startVideo";
static NSString *const AxsStealthCamNotifyStopVideo    = @"com.axs.stealthcam.stopVideo";
static NSString *const AxsStealthCamNotifyCapturePhoto = @"com.axs.stealthcam.capturePhoto";
static NSString *const AxsStealthCamNotifyToggleAudio  = @"com.axs.stealthcam.toggleAudio";
static NSString *const AxsStealthCamNotifyStartAudio   = @"com.axs.stealthcam.startAudio";
static NSString *const AxsStealthCamNotifyStopAudio     = @"com.axs.stealthcam.stopAudio";
static NSString *const AxsStealthCamNotifyDiagnose      = @"com.axs.stealthcam.diagnose";
static NSString *const AxsStealthCamNotifyPing          = @"com.axs.stealthcam.ping";
static NSString *const AxsStealthCamNotifyState         = @"com.axs.stealthcam.state";

// 跨进程共享状态文件（CC 模块启动时读取初始状态，主 dylib 状态变化时覆写）。
static NSString *const AxsStealthCamStatePath = @"/var/mobile/Library/StealthCam.state.plist";

// 状态字典键。
static NSString *const AxsStealthCamStateVideo = @"video";
static NSString *const AxsStealthCamStateAudio = @"audio";
// 录像归属进程 PID：双进程竞争录像时区分本进程与对端（mediaserverd/SpringBoard）。
static NSString *const AxsStealthCamStateVideoOwner = @"videoOwner";
