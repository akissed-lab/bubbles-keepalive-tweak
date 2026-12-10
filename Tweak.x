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

// Реальное состояние (UIApplication.applicationState ниже подменяется для Telegram).
static BOOL gInBackground = NO;

static NSString *stateName(void) {
    return gInBackground ? @"background" : @"active";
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
    if (!gInBackground) return;
    NSTimeInterval since = [NSDate timeIntervalSinceReferenceDate] - lastPostTime;
    if (since >= 5.0) { firePost(); return; }
    if (pendingPost) return;
    pendingPost = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((5.0 - since) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        pendingPost = NO;
        if (gInBackground) firePost();
    });
}

static void probeBannerSoon(void);

static void handleBadge(NSInteger newBadge) {
    NSInteger old = lastBadge;
    lastBadge = newBadge;
    klog(@"бейдж %ld -> %ld, state=%@", (long)old, (long)newBadge, stateName());
    if (old < 0 || newBadge <= old) return;
    dispatch_async(dispatch_get_main_queue(), ^{ schedulePost(); probeBannerSoon(); });
}

%hook UIApplication
- (void)setApplicationIconBadgeNumber:(NSInteger)number {
    %orig;
    handleBadge(number);
}

// Для Telegram приложение всегда «активно», даже когда свёрнуто.
- (UIApplicationState)applicationState {
    UIApplicationState real = %orig;
    if (gInBackground && real != UIApplicationStateActive) return UIApplicationStateActive;
    return real;
}
%end

%hook UNUserNotificationCenter
- (void)setBadgeCount:(NSInteger)count withCompletionHandler:(id)handler {
    %orig;
    handleBadge(count);
}

// Telegram чистит доставленные уведомления. Логируем это и не даём трогать наши.
- (void)addNotificationRequest:(UNNotificationRequest *)request withCompletionHandler:(id)handler {
    if (![request.identifier hasPrefix:@"bubbles.keepalive"]) {
        klog(@"ЧУЖОЕ уведомление: id=%@ title=%@ body=%@ userInfo=%@",
             request.identifier, request.content.title, request.content.body,
             request.content.userInfo.allKeys);
    }
    %orig;
}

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
// 2.6. ПРОБА: ищем, где Telegram держит имя и текст сообщения
// ---------------------------------------------------------------

static void appendToFile(NSString *name, NSString *text) {
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *path = [dir stringByAppendingPathComponent:name];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// Список классов из самого приложения (classes.txt) и методы «интересных» классов (methods.txt).
static void dumpClassesOnce(void) {
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if ([[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"classes.txt"]]) return;

    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    NSMutableString *classes = [NSMutableString string];
    NSMutableString *methods = [NSMutableString string];
    NSArray *keys = @[@"notif", @"banner", @"inapp", @"push", @"alert"];

    for (unsigned int i = 0; i < count; i++) {
        Class c = list[i];
        const char *img = class_getImageName(c);
        if (!img) continue;
        NSString *image = [NSString stringWithUTF8String:img];
        if (![image containsString:@".app/"] || [image containsString:@"BubblesKeepAlive"]) continue;
        NSString *name = [NSString stringWithUTF8String:class_getName(c)];
        [classes appendFormat:@"%@ | %@\n", name, image.lastPathComponent];

        NSString *low = name.lowercaseString;
        BOOL interesting = NO;
        for (NSString *k in keys) if ([low containsString:k]) { interesting = YES; break; }
        if (!interesting || methods.length > 400000) continue;

        for (int pass = 0; pass < 2; pass++) {
            Class target = pass == 0 ? c : object_getClass(c);
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(target, &mc);
            for (unsigned int j = 0; j < mc; j++) {
                [methods appendFormat:@"%@ %@\n", name,
                    [NSString stringWithFormat:@"%@[%@]", pass == 0 ? @"-" : @"+",
                     NSStringFromSelector(method_getName(ml[j]))]];
            }
            free(ml);
        }
    }
    free(list);
    appendToFile(@"methods.txt", methods);
    appendToFile(@"classes.txt", classes);
    klog(@"дамп классов готов: %u всего, записан classes.txt и methods.txt", count);
}

// Обход дерева вьюх: ищем любой текст (UILabel, узлы Texture/ASDisplayNode).
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
static void walkView(UIView *v, int depth, NSMutableString *out, int *budget) {
    if (!v || depth > 9 || *budget <= 0) return;
    (*budget)--;
    NSMutableString *line = [NSMutableString stringWithFormat:@"%*s%@", depth * 2, "", NSStringFromClass([v class])];

    if ([v isKindOfClass:[UILabel class]] && ((UILabel *)v).text.length)
        [line appendFormat:@"  text=\"%@\"", ((UILabel *)v).text];

    SEL nodeSel = NSSelectorFromString(@"asyncdisplaykit_node");
    if ([v respondsToSelector:nodeSel]) {
        id node = [v performSelector:nodeSel];
        if (node) {
            [line appendFormat:@"  node=%@", NSStringFromClass([node class])];
            if ([node respondsToSelector:@selector(accessibilityLabel)]) {
                NSString *l = [node accessibilityLabel];
                if (l.length) [line appendFormat:@"  nodeAxLabel=\"%@\"", l];
            }
            if ([node respondsToSelector:@selector(accessibilityValue)]) {
                NSString *l = [node accessibilityValue];
                if (l.length) [line appendFormat:@"  nodeAxValue=\"%@\"", l];
            }
            for (NSString *prop in @[@"attributedText", @"attributedString", @"text", @"title"]) {
                SEL ps = NSSelectorFromString(prop);
                if ([node respondsToSelector:ps]) {
                    id val = [node performSelector:ps];
                    NSString *str = [val isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)val string]
                                  : ([val isKindOfClass:[NSString class]] ? val : nil);
                    if (str.length) { [line appendFormat:@"  %@=\"%@\"", prop, str]; break; }
                }
            }
        }
    }
    NSString *axl = v.accessibilityLabel;
    if (axl.length) [line appendFormat:@"  axLabel=\"%@\"", axl];
    NSString *axv = v.accessibilityValue;
    if (axv.length) [line appendFormat:@"  axValue=\"%@\"", axv];
    [out appendFormat:@"%@\n", line];
    for (UIView *sub in v.subviews) walkView(sub, depth + 1, out, budget);
}
#pragma clang diagnostic pop

static int probeCount = 0;

static void snapshotTree(int n) {
    @try {
        NSMutableString *out = [NSMutableString stringWithFormat:@"=== дерево вьюх, проба %d, state=%@ ===\n", n, stateName()];
        int budget = 1500;
        NSMutableArray<UIWindow *> *allWindows = [NSMutableArray array];
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]])
                [allWindows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
        for (UIWindow *w in allWindows) {
            [out appendFormat:@"-- окно %@ hidden=%d level=%.0f\n", NSStringFromClass([w class]), w.hidden, w.windowLevel];
            walkView(w, 1, out, &budget);
        }
        appendToFile([NSString stringWithFormat:@"viewtree%d.txt", n], out);
        klog(@"дерево вьюх %d записано (%lu символов)", n, (unsigned long)out.length);
    } @catch (NSException *e) {
        klog(@"проба дерева упала: %@", e);
    }
}

static void probeBannerSoon(void) {
    if (probeCount >= 8) return;
    if (!gInBackground) return;
    int a = ++probeCount;
    int b = ++probeCount;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ snapshotTree(a); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ snapshotTree(b); });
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
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ @try { dumpClassesOnce(); } @catch (NSException *e) { klog(@"дамп классов упал: %@", e); } });

            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                gInBackground = NO;
                klog(@"-> active");
                ensureSilentAudio(@"active");
            }];
            [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) { gInBackground = NO; }];
            [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                gInBackground = YES;
                klog(@"-> СВЁРНУТО");
                ensureSilentAudio(@"background");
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
