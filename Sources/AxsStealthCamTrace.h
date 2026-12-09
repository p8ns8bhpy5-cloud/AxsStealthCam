#pragma once

#import <Foundation/Foundation.h>

// 统一文件日志：/var/mobile/Library/StealthCam.log
// 真机排查注入、权限、session 搭建、落盘、CC 通知时使用。
// 每个 import 本头的 .m 各自持有一份 static inline 副本，不会产生重复符号。

static NSString *const AxsStealthCamLogPath = @"/var/mobile/Library/StealthCam.log";

static inline void axs_stealthcam_log(NSString *format, ...) {
    if (!format.length) return;
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date].description, message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:AxsStealthCamLogPath];
    if (!handle) {
        [data writeToFile:AxsStealthCamLogPath atomically:NO];
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
    } @catch (__unused NSException *e) {
    }
    [handle closeFile];
}
