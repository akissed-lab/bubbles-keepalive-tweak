#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>

// ---------------------------------------------------------------
// 0. Лог в Documents/keepalive.log (виден в приложении «Файлы»)
// ---------------------------------------------------------------

static void klog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    @synchronized ([NSProcessInfo processInfo]) {
        static NSDateFormatter *df;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            df = [[NSDateFormatter alloc] init];
            df.dateFormat = @"HH:mm:ss";
        });
        NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [dir stringByAppendingPathComponent:@"keepalive.log"];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (attrs && [attrs fileSize] > 300000) [fm removeItemAtPath:path error:nil];

        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (![fm fileExistsAtPath:path]) {
            [data writeToFile:path atomically:NO];
        } else {
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            [h seekToEndOfFile];
            [h writeData:data];
            [h closeFile];
        }
    }
}

static NSString *stateName(void) {
    switch ([UIApplication sharedApplication].applicationState) {
        case UIApplicationStateActive: return @"active";
        case UIApplicationStateInactive: return @"inactive";
        default: return @"background";
    }
}

// ---------------------------------------------------------------
// 1. Тихое аудио
// ---------------------------------------------------------------

static AVAudioPlayer *silentPlayer;

static NSData *makeSilentWav(void) {
    // 1 секунда тишины, 8 кГц, 8 бит, моно. В 8-бит PCM тишина = 128.
    NSMutableData *wav = [NSMutableData dataWithLength:8044];
    uint8_t *b = (uint8_t *)wav.mutableBytes;
    memcpy(b, "RIFF", 4);
    uint32_t riffSize = 8036;       memcpy(b + 4, &riffSize, 4);
    memcpy(b + 8, "WAVEfmt ", 8);
    uint32_t fmtSize = 16;          memcpy(b + 16, &fmtSize, 4);
    uint16_t audioFormat = 1;       memcpy(b + 20, &audioFormat, 2);
    uint16_t channels = 1;          memcpy(b + 22, &channels, 2);
    uint32_t sampleRate = 8000;     memcpy(b + 24, &sampleRate, 4);
    uint32_t byteRate = 8000;       memcpy(b + 28, &byteRate, 4);
    uint16_t blockAlign = 1;        memcpy(b + 32, &blockAlign, 2);
    uint16_t bits = 8;              memcpy(b + 34, &bits, 2);
    memcpy(b + 36, "data", 4);
    uint32_t dataSize = 8000;       memcpy(b + 40, &dataSize, 4);
    memset(b + 44, 128, 8000);
    return wav;
}

static void ensureSilentAudio(NSString *reason) {
    if (silentPlayer && silentPlayer.isPlaying) return;

    NSError *catErr = nil, *actErr = nil, *plErr = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&catErr];
    [session setActive:YES error:&actErr];

    silentPlayer = [[AVAudioPlayer alloc] initWithData:makeSilentWav() error:&plErr];
    if (!silentPlayer) {
        klog(@"[%@] плеер не создан: %@", reason, plErr);
        return;
    }
    silentPlayer.numberOfLoops = -1;
    silentPlayer.volume = 0.01f;
    BOOL ok = [silentPlayer play];
    klog(@"[%@] старт аудио: play=%d cat=%ld act=%ld state=%@",
         reason, ok, (long)catErr.code, (long)actErr.code, stateName());
}

// ---------------------------------------------------------------
// 2. Локальные уведомления при росте бейджа
// ---------------------------------------------------------------

static void postNotification(NSString *identifier, NSString *title, NSString *body) {
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title;
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:identifier
                                                                      content:content
                                                                      trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter]
        addNotificationRequest:req
         withCompletionHandler:^(NSError *err) {
            klog(@"уведомление '%@': %@", title, err ? [err description] : @"отправлено ОК");
        }];
}

static NSInteger lastBadge = -1;

static void handleBadge(NSInteger newBadge) {
    NSInteger old = lastBadge;
    lastBadge = newBadge;
    klog(@"бейдж %ld -> %ld, state=%@", (long)old, (long)newBadge, stateName());
    if (old < 0 || newBadge <= old) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) return;
        postNotification(@"bubbles.keepalive.msg", @"Telegram",
            newBadge == 1 ? @"Новое сообщение"
                          : [NSString stringWithFormat:@"Непрочитанных: %ld", (long)newBadge]);
    });
}

%hook UIApplication
- (void)setApplicationIconBadgeNumber:(NSInteger)number {
    %orig;
    handleBadge(number);
}
%end

%hook UNUserNotificationCenter
- (void)setBadgeCount:(NSInteger)count withCompletionHandler:(id)handler {
    %orig;
    handleBadge(count);
}
%end

// ---------------------------------------------------------------
// 3. Запуск, события, сторож
// ---------------------------------------------------------------

%ctor {
    klog(@"=== dylib загружен (ctor) ===");
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            NSOperationQueue *q = [NSOperationQueue mainQueue];

            [[UNUserNotificationCenter currentNotificationCenter]
                getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *s) {
                klog(@"разрешения: auth=%ld alert=%ld sound=%ld lock=%ld",
                     (long)s.authorizationStatus, (long)s.alertSetting,
                     (long)s.soundSetting, (long)s.lockScreenSetting);
            }];

            ensureSilentAudio(@"запуск");

            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                klog(@"-> active");
                ensureSilentAudio(@"active");
            }];
            [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                klog(@"-> СВЁРНУТО");
                ensureSilentAudio(@"background");
                postNotification(@"bubbles.keepalive.debug", @"KeepAlive загружен", @"Тест: аудио запущено");
            }];
            [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                NSUInteger type = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
                klog(@"прерывание аудио type=%lu", (unsigned long)type);
                if (type == AVAudioSessionInterruptionTypeEnded) ensureSilentAudio(@"interruption");
            }];
            [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                klog(@"media services reset");
                silentPlayer = nil;
                ensureSilentAudio(@"reset");
            }];

            // Сторож: каждые 5 секунд пишет пульс в лог и поднимает аудио, если оно остановилось.
            // Если пульс в логе пропал, значит iOS заморозил процесс.
            [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) {
                klog(@"пульс state=%@ playing=%d", stateName(), silentPlayer.isPlaying);
                ensureSilentAudio(@"сторож");
            }];
        });
    }
}
