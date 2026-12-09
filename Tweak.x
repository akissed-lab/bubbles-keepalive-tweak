#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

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
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center addNotificationRequest:req
             withCompletionHandler:^(NSError *err) {
        klog(@"уведомление '%@': %@", title, err ? [err description] : @"отправлено ОК");
    }];
    // Проверка: через 2 секунды уведомление всё ещё лежит в центре уведомлений?
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *list) {
            BOOL found = NO;
            for (UNNotification *n in list) if ([n.request.identifier isEqualToString:identifier]) found = YES;
            klog(@"проверка '%@': в центре уведомлений=%@ (всего %lu)",
                 identifier, found ? @"ДА" : @"НЕТ, кто-то убрал", (unsigned long)list.count);
        }];
    });
}

// Не больше одного уведомления в 5 секунд, пачка сообщений = один сигнал.
static NSTimeInterval lastPostTime = 0;
static BOOL pendingPost = NO;
static NSInteger lastBadge = -1;

static void firePost(void) {
    lastPostTime = [NSDate timeIntervalSinceReferenceDate];
    postNotification(@"bubbles.keepalive.msg", @"Telegram",
        lastBadge == 1 ? @"Новое сообщение"
                       : [NSString stringWithFormat:@"Непрочитанных: %ld", (long)lastBadge]);
}

static void schedulePost(void) {
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) return;
    NSTimeInterval since = [NSDate timeIntervalSinceReferenceDate] - lastPostTime;
    if (since >= 5.0) { firePost(); return; }
    if (pendingPost) return;
    pendingPost = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((5.0 - since) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        pendingPost = NO;
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) firePost();
    });
}

static void handleBadge(NSInteger newBadge) {
    NSInteger old = lastBadge;
    lastBadge = newBadge;
    klog(@"бейдж %ld -> %ld, state=%@", (long)old, (long)newBadge, stateName());
    if (old < 0 || newBadge <= old) return;
    dispatch_async(dispatch_get_main_queue(), ^{ schedulePost(); });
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

// Telegram чистит доставленные уведомления. Логируем это и не даём трогать наши.
- (void)removeAllDeliveredNotifications {
    klog(@"Telegram вызвал removeAllDeliveredNotifications (наши сохраняем)");
    [self getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *list) {
        NSMutableArray *ids = [NSMutableArray array];
        for (UNNotification *n in list) {
            if (![n.request.identifier hasPrefix:@"bubbles.keepalive"]) [ids addObject:n.request.identifier];
        }
        if (ids.count) [self removeDeliveredNotificationsWithIdentifiers:ids];
    }];
}

- (void)removeDeliveredNotificationsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    NSMutableArray *filtered = [NSMutableArray array];
    for (NSString *i in identifiers) if (![i hasPrefix:@"bubbles.keepalive"]) [filtered addObject:i];
    if (filtered.count != identifiers.count) klog(@"защитили наше уведомление от удаления");
    %orig(filtered);
}
%end

// ---------------------------------------------------------------
// 2.5. ЭКСПЕРИМЕНТ: не даём Telegram узнать, что он ушёл в фон.
//      По логу процесс жив, но сам Telegram закрывает соединение с сервером
//      примерно через 15-20 секунд после сворачивания. Если он считает, что
//      приложение «активно», соединение должно остаться открытым.
// ---------------------------------------------------------------

static void swallowSelector(Class cls, SEL sel) {
    if (!cls) { klog(@"класса нет для %@", NSStringFromSelector(sel)); return; }
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { klog(@"у %@ нет метода %@", NSStringFromClass(cls), NSStringFromSelector(sel)); return; }
    NSString *name = NSStringFromSelector(sel);
    IMP noop = imp_implementationWithBlock(^(id obj, id arg) {
        klog(@"проглочен вызов %@", name);
    });
    // class_replaceMethod добавляет метод именно в этот класс, не трогая родителя
    class_replaceMethod(cls, sel, noop, method_getTypeEncoding(m));
    klog(@"перехвачен %@ в %@", name, NSStringFromClass(cls));
}

static void installBackgroundSwallow(void) {
    id delegate = [UIApplication sharedApplication].delegate;
    Class dc = delegate ? object_getClass(delegate) : nil;
    klog(@"app delegate: %@", dc ? NSStringFromClass(dc) : @"нет");
    swallowSelector(dc, @selector(applicationDidEnterBackground:));
    swallowSelector(dc, @selector(applicationWillResignActive:));

    Class sc = NSClassFromString(@"SceneDelegate");
    swallowSelector(sc, @selector(sceneDidEnterBackground:));
    swallowSelector(sc, @selector(sceneWillResignActive:));
}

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
                klog(@"разрешения: auth=%ld alert=%ld sound=%ld lock=%ld center=%ld style=%ld summary=%ld",
                     (long)s.authorizationStatus, (long)s.alertSetting,
                     (long)s.soundSetting, (long)s.lockScreenSetting,
                     (long)s.notificationCenterSetting, (long)s.alertStyle,
                     (long)s.scheduledDeliverySetting);
            }];

            ensureSilentAudio(@"запуск");
            installBackgroundSwallow();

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
