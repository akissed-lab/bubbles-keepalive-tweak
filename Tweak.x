#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>

// ---------------------------------------------------------------
// 1. Тихое аудио. Стартует сразу при запуске и больше не гасится,
//    сторож раз в несколько секунд проверяет, что оно играет.
// ---------------------------------------------------------------

static AVAudioPlayer *silentPlayer;
static NSString *lastStatus = @"ещё не запускалось";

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

static void ensureSilentAudio(void) {
    if (silentPlayer && silentPlayer.isPlaying) {
        lastStatus = @"играет";
        return;
    }

    NSError *catErr = nil, *actErr = nil, *plErr = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&catErr];
    [session setActive:YES error:&actErr];

    silentPlayer = [[AVAudioPlayer alloc] initWithData:makeSilentWav() error:&plErr];
    if (!silentPlayer) {
        lastStatus = [NSString stringWithFormat:@"плеер не создан: %@", plErr];
        return;
    }
    silentPlayer.numberOfLoops = -1;
    silentPlayer.volume = 0.01f;
    BOOL ok = [silentPlayer play];
    lastStatus = [NSString stringWithFormat:@"play=%d cat=%ld act=%ld",
                  ok, (long)catErr.code, (long)actErr.code];
}

// ---------------------------------------------------------------
// 2. Локальные уведомления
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
        addNotificationRequest:req withCompletionHandler:nil];
}

static NSInteger lastBadge = -1;

static void handleBadge(NSInteger newBadge) {
    NSInteger old = lastBadge;
    lastBadge = newBadge;
    if (old < 0 || newBadge <= old) return;   // только рост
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
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            NSOperationQueue *q = [NSOperationQueue mainQueue];

            ensureSilentAudio();

            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) { ensureSilentAudio(); }];

            // ОТЛАДКА: при уходе в фон присылает статус. Если баннера нет совсем,
            // значит dylib вообще не загружен. Потом эту строку можно убрать.
            [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                ensureSilentAudio();
                postNotification(@"bubbles.keepalive.debug", @"KeepAlive загружен", lastStatus);
            }];

            [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                NSUInteger type = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
                if (type == AVAudioSessionInterruptionTypeEnded) ensureSilentAudio();
            }];
            [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) { silentPlayer = nil; ensureSilentAudio(); }];

            // Сторож: если Telegram или система остановили аудио, поднимаем снова.
            [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) {
                ensureSilentAudio();
            }];
        });
    }
}
