#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#import <Vision/Vision.h>
#import <CoreGraphics/CoreGraphics.h>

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
// 1. Тихое аудио — точный порт TelegramUI.WGBackgroundKeepAlive
//    из Whitegram (восстановлено по дизассемблеру TelegramUIFramework):
//      - файл Documents/wg_keepalive_silence.wav: 8000 Гц, 16 бит, моно, 1 с
//      - AVAudioSession: Playback / Default / MixWithOthers, setActive:YES
//      - AVAudioPlayer: numberOfLoops=-1, volume=0, prepareToPlay, play
//      - сторожевой таймер каждые 15 с перезапускает воспроизведение
//      - прерывание: Began -> перезапуск, Ended -> остановка
//      - media services reset -> пересоздание плеера
//      - лог "[WGKeepAlive] %@"
// ---------------------------------------------------------------

// Ключ настройки. По умолчанию включено, чтобы поведение прежних сборок не менялось.
static NSString *const kBKEnabledKey = @"bubblesBackgroundKeepAlive";

static BOOL bkKeepAliveEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kBKEnabledKey] == nil) return YES;
    return [defaults boolForKey:kBKEnabledKey];
}

static void bkSetKeepAliveEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kBKEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static AVAudioPlayer *silentPlayer;
static BOOL bkHolding = NO;

static void ensureSilentAudio(NSString *reason);
static void bkStopSilentAudio(NSString *reason);
static void bkEnsureWatchdog(void);

static NSURL *bkSilenceFileURL(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!documents) documents = NSTemporaryDirectory();
    return [NSURL fileURLWithPath:[documents stringByAppendingPathComponent:@"wg_keepalive_silence.wav"]];
}

static NSData *makeSilentWav(void) {
    // Whitegram пишет ровно 1 секунду нулей: 8000 Гц, 16 бит, моно.
    const uint32_t sampleRate = 8000;
    const uint16_t channels = 1;
    const uint16_t bitsPerSample = 16;
    const uint16_t blockAlign = channels * bitsPerSample / 8;   // 2
    const uint32_t byteRate = sampleRate * blockAlign;          // 16000
    const uint32_t dataSize = byteRate;                         // 16000 = 1 c
    const uint32_t riffSize = 36 + dataSize;                    // 16036

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    uint16_t u16;
    uint32_t u32;

    [wav appendBytes:"RIFF" length:4];
    u32 = riffSize;      [wav appendBytes:&u32 length:4];
    [wav appendBytes:"WAVE" length:4];
    [wav appendBytes:"fmt " length:4];
    u32 = 16;            [wav appendBytes:&u32 length:4];
    u16 = 1;             [wav appendBytes:&u16 length:2]; // PCM
    u16 = channels;      [wav appendBytes:&u16 length:2];
    u32 = sampleRate;    [wav appendBytes:&u32 length:4];
    u32 = byteRate;      [wav appendBytes:&u32 length:4];
    u16 = blockAlign;    [wav appendBytes:&u16 length:2];
    u16 = bitsPerSample; [wav appendBytes:&u16 length:2];
    [wav appendBytes:"data" length:4];
    u32 = dataSize;      [wav appendBytes:&u32 length:4];
    [wav appendData:[NSMutableData dataWithLength:dataSize]]; // нули

    return wav;
}

static void bkStartSilentAudio(NSString *reason) {
    if (bkHolding) return;

    NSURL *url = bkSilenceFileURL();
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:url.path]) {
        NSError *writeError = nil;
        if (![makeSilentWav() writeToURL:url options:NSDataWritingAtomic error:&writeError]) {
            klog(@"[%@] тишину записать не удалось: %@", reason, writeError);
            return;
        }
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *catErr = nil, *actErr = nil, *plErr = nil;

    if (![session setCategory:AVAudioSessionCategoryPlayback
                         mode:AVAudioSessionModeDefault
                      options:AVAudioSessionCategoryOptionMixWithOthers
                        error:&catErr]) {
        klog(@"[%@] сессию поднять не удалось: %@", reason, catErr);
        return;
    }
    if (![session setActive:YES error:&actErr]) {
        klog(@"[%@] сессию поднять не удалось: %@", reason, actErr);
        return;
    }

    silentPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&plErr];
    if (!silentPlayer) {
        NSError *deactivateError = nil;
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&deactivateError];
        klog(@"[%@] проигрыватель не создался: %@", reason, plErr);
        return;
    }

    silentPlayer.numberOfLoops = -1;
    silentPlayer.volume = 0.0f;
    [silentPlayer prepareToPlay];

    if (![silentPlayer play]) {
        NSError *deactivateError = nil;
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&deactivateError];
        silentPlayer = nil;
        klog(@"[%@] play() вернул false", reason);
        return;
    }

    bkHolding = YES;
    bkEnsureWatchdog();
    klog(@"[WGKeepAlive][%@] удержание началось (state=%@)", reason, stateName());
}

static void bkStopSilentAudio(NSString *reason) {
    if (!bkHolding) return;
    bkHolding = NO;
    if (silentPlayer) [silentPlayer stop];
    silentPlayer = nil;
    klog(@"[WGKeepAlive][%@] удержание остановлено", reason);

    NSError *error = nil;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:&error];
}

static void bkEnsureWatchdog(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:15.0 repeats:YES block:^(NSTimer *t) {
            if (!gInBackground) return;
            ensureSilentAudio(@"watchdog");
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    });
}

static void ensureSilentAudio(NSString *reason) {
    if (!bkKeepAliveEnabled()) {
        if (bkHolding) bkStopSilentAudio(reason);
        return;
    }
    if (silentPlayer && silentPlayer.isPlaying) return;
    bkStartSilentAudio(reason);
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

static NSInteger lastBadge = -1;

static void scheduleRich(void);

static void handleBadge(NSInteger newBadge) {
    NSInteger old = lastBadge;
    lastBadge = newBadge;
    klog(@"бейдж %ld -> %ld, state=%@", (long)old, (long)newBadge, stateName());
    if (old < 0 || newBadge <= old) return;
    dispatch_async(dispatch_get_main_queue(), ^{ scheduleRich(); });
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

// Режим выбирается именем файла modeN.txt в папке Bubbles («Файлы»):
//   1 = Telegram не узнаёт ни о сворачивании, ни о потере фокуса (как раньше)
//   2 = не узнаёт только о сворачивании (sceneDidEnterBackground)
//   3 = не узнаёт только о потере фокуса (sceneWillResignActive)
// Чтобы сменить режим, переименуй файл (mode1.txt -> mode2.txt) и перезапусти приложение.
static int readMode(void) {
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    for (NSString *f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
        if ([f hasPrefix:@"mode"] && f.length > 4) {
            unichar c = [f characterAtIndex:4];
            if (c >= '1' && c <= '3') return (int)(c - '0');
        }
    }
    NSString *help = @"Режим 1: Telegram считает приложение активным всегда.\n"
                     @"Чтобы попробовать другой режим, переименуй этот файл в mode2.txt или mode3.txt "
                     @"и перезапусти приложение (смахни из переключателя и открой заново).\n";
    [help writeToFile:[dir stringByAppendingPathComponent:@"mode1.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return 1;
}

static void installBackgroundSwallow(void) {
    int mode = readMode();
    klog(@"режим перехвата: %d", mode);
    Class sc = NSClassFromString(@"SceneDelegate");
    if (mode == 1 || mode == 2) swallowSelector(sc, @selector(sceneDidEnterBackground:));
    if (mode == 1 || mode == 3) swallowSelector(sc, @selector(sceneWillResignActive:));
}

// ---------------------------------------------------------------
// 2.6. Имя и текст сообщения: читаем баннер Telegram и распознаём его текст (Vision)
// ---------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
static NSString *nodeClassName(UIView *v) {
    SEL sel = NSSelectorFromString(@"asyncdisplaykit_node");
    if (![v respondsToSelector:sel]) return nil;
    id node = [v performSelector:sel];
    return node ? NSStringFromClass([node class]) : nil;
}
#pragma clang diagnostic pop

static NSArray<UIWindow *> *allAppWindows(void) {
    NSMutableArray<UIWindow *> *res = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]])
            [res addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    return res;
}

static UIView *findViewWithNode(UIView *v, NSString *cls, int depth) {
    if (!v || depth > 14) return nil;
    if ([nodeClassName(v) isEqualToString:cls]) return v;
    for (UIView *sub in v.subviews) {
        UIView *r = findViewWithNode(sub, cls, depth + 1);
        if (r) return r;
    }
    return nil;
}

static void collectTextViews(UIView *v, NSMutableArray<UIView *> *out, int depth) {
    if (!v || depth > 10) return;
    if ([nodeClassName(v) isEqualToString:@"Display.TextNode"]) [out addObject:v];
    for (UIView *sub in v.subviews) collectTextViews(sub, out, depth + 1);
}

// Картинка, в которую TextNode нарисовал текст (layer.contents).
static CGImageRef copyImageFromLayer(CALayer *layer, int depth) {
    if (!layer || depth > 4) return NULL;
    id c = layer.contents;
    if (c && CFGetTypeID((__bridge CFTypeRef)c) == CGImageGetTypeID())
        return CGImageRetain((__bridge CGImageRef)c);
    for (CALayer *sub in layer.sublayers) {
        CGImageRef r = copyImageFromLayer(sub, depth + 1);
        if (r) return r;
    }
    return NULL;
}

// Текст может быть светлым или тёмным на прозрачном фоне: пробуем чёрный и белый фон.
static NSString *recognizeImage(CGImageRef src) {
    size_t w = CGImageGetWidth(src), h = CGImageGetHeight(src);
    if (w == 0 || h == 0) return @"";
    const size_t pad = 24;
    NSString *best = @"";
    double bestScore = 0;

    for (int variant = 0; variant < 2; variant++) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(NULL, w + 2 * pad, h + 2 * pad, 8, 0, cs,
                                                 (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        if (!ctx) continue;
        CGContextSetGrayFillColor(ctx, variant == 0 ? 0.0 : 1.0, 1.0);
        CGContextFillRect(ctx, CGRectMake(0, 0, w + 2 * pad, h + 2 * pad));
        CGContextDrawImage(ctx, CGRectMake(pad, pad, w, h), src);
        CGImageRef flat = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (!flat) continue;

        VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
        req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        req.usesLanguageCorrection = YES;
        req.recognitionLanguages = @[@"ru-RU", @"en-US"];
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:flat options:@{}];
        NSError *err = nil;
        if (![handler performRequests:@[req] error:&err]) {
            klog(@"OCR с языками не вышел (%@), пробую без", err);
            req = [[VNRecognizeTextRequest alloc] init];
            req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
            err = nil;
            [handler performRequests:@[req] error:&err];
        }
        NSArray<VNRecognizedTextObservation *> *obs =
            [req.results sortedArrayUsingComparator:^NSComparisonResult(VNRecognizedTextObservation *x, VNRecognizedTextObservation *y) {
                // сверху вниз (у Vision начало координат внизу)
                return x.boundingBox.origin.y < y.boundingBox.origin.y ? NSOrderedDescending : NSOrderedAscending;
            }];
        NSMutableString *text = [NSMutableString string];
        double score = 0;
        for (VNRecognizedTextObservation *o in obs) {
            VNRecognizedText *t = [[o topCandidates:1] firstObject];
            if (!t) continue;
            if (text.length) [text appendString:@" "];
            [text appendString:t.string];
            score += t.confidence * t.string.length;
        }
        CGImageRelease(flat);
        if (score > bestScore) { bestScore = score; best = text; }
    }
    return best;
}

static int debugPngCount = 0;
static void saveDebugPNG(CGImageRef img, NSString *name) {
    if (debugPngCount >= 6) return;
    debugPngCount++;
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSData *png = UIImagePNGRepresentation([UIImage imageWithCGImage:img]);
    [png writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
}

static CGImageRef gLastBodyImg = NULL;     // удерживаем, чтобы адрес не переиспользовался
static NSInteger gPending = 0;             // сколько сообщений ещё не оформлено уведомлением
static BOOL gWorkerRunning = NO;
static BOOL gOcrBusy = NO;
static NSTimeInterval gLastProgress = 0;
static NSInteger richCounter = 0;

static void postRich(NSString *title, NSString *body) {
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title.length ? title : @"Telegram";
    content.body = body;
    content.threadIdentifier = content.title;
    content.sound = [UNNotificationSound defaultSound];
    NSString *ident = [NSString stringWithFormat:@"bubbles.keepalive.rich.%ld", (long)++richCounter];
    [[UNUserNotificationCenter currentNotificationCenter]
        addNotificationRequest:[UNNotificationRequest requestWithIdentifier:ident content:content trigger:nil]
         withCompletionHandler:^(NSError *err) {
            klog(@"уведомление с текстом: %@", err ? [err description] : @"отправлено ОК");
        }];
}

static void postGeneric(NSInteger n) {
    postNotification(@"bubbles.keepalive.msg", @"Telegram",
        n <= 1 ? @"Новое сообщение" : [NSString stringWithFormat:@"Новых сообщений: %ld", (long)n]);
}

static void workerTick(void);

static void workerSchedule(double delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        workerTick();
    });
}

// Один рабочий цикл на всю пачку сообщений: каждое новое изображение текста в баннере
// Telegram = одно новое сообщение = одно уведомление.
static void workerTick(void) {
    if (!gInBackground || gPending <= 0) {
        gPending = 0;
        gWorkerRunning = NO;
        return;
    }
    if (gOcrBusy) { workerSchedule(0.25); return; }

    UIView *banner = nil;
    for (UIWindow *w in allAppWindows()) {
        banner = findViewWithNode(w, @"ChatMessageNotificationItem.ChatMessageNotificationItemNode", 0);
        if (banner) break;
    }

    CGImageRef titleImg = NULL, bodyImg = NULL;
    if (banner) {
        NSMutableArray<UIView *> *tv = [NSMutableArray array];
        collectTextViews(banner, tv, 0);
        [tv sortUsingComparator:^NSComparisonResult(UIView *x, UIView *y) {
            CGFloat ya = [x convertRect:x.bounds toView:nil].origin.y;
            CGFloat yb = [y convertRect:y.bounds toView:nil].origin.y;
            return ya < yb ? NSOrderedAscending : (ya > yb ? NSOrderedDescending : NSOrderedSame);
        }];
        if (tv.count >= 2) {
            titleImg = copyImageFromLayer(tv[0].layer, 0);
            bodyImg  = copyImageFromLayer(tv[1].layer, 0);
        }
    }

    BOOL isNew = (titleImg && bodyImg && bodyImg != gLastBodyImg);
    if (!isNew) {
        if (titleImg) CGImageRelease(titleImg);
        if (bodyImg) CGImageRelease(bodyImg);
        double idle = [NSDate timeIntervalSinceReferenceDate] - gLastProgress;
        if (idle > 2.5) {
            klog(@"баннера для %ld сообщ. нет, шлю обычное уведомление", (long)gPending);
            postGeneric(gPending);
            gPending = 0;
        }
        workerSchedule(0.3);
        return;
    }

    CGImageRef old = gLastBodyImg;
    gLastBodyImg = CGImageRetain(bodyImg);
    if (old) CGImageRelease(old);
    gOcrBusy = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *title = recognizeImage(titleImg);
        NSString *body  = recognizeImage(bodyImg);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (title.length == 0 && body.length == 0) {
                saveDebugPNG(titleImg, @"ocrfail_title.png");
                saveDebugPNG(bodyImg, @"ocrfail_body.png");
            }
            CGImageRelease(titleImg);
            CGImageRelease(bodyImg);
            gOcrBusy = NO;
            klog(@"баннер: имя='%@' текст='%@' (осталось %ld)", title, body, (long)gPending - 1);
            if (body.length) postRich(title, body); else postGeneric(1);
            gPending--;
            gLastProgress = [NSDate timeIntervalSinceReferenceDate];
            workerSchedule(0.3);
        });
    });
}

static void scheduleRich(void) {
    if (!gInBackground) return;
    if (gPending == 0) gLastProgress = [NSDate timeIntervalSinceReferenceDate];
    gPending++;
    if (!gWorkerRunning) {
        gWorkerRunning = YES;
        workerSchedule(0.4);
    }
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
                gInBackground = NO;
                gPending = 0;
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
                // Как в Whitegram: Ended -> останавливаемся (сторож поднимет заново),
                // Began -> сразу пробуем перезапуститься.
                if (type == AVAudioSessionInterruptionTypeEnded) {
                    bkStopSilentAudio(@"interruption-ended");
                } else if (bkKeepAliveEnabled()) {
                    klog(@"[WGKeepAlive] перехват закончился, пробуем снова");
                    ensureSilentAudio(@"interruption-began");
                }
            }];
            [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:q
                        usingBlock:^(NSNotification *n) {
                klog(@"звуковая подсистема перезапущена, собираем заново");
                silentPlayer = nil;
                bkHolding = NO;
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

// ---------------------------------------------------------------
// 4. Настройки Bubbles: пункт «Уведомления в фоне» и экран с переключателем.
//    Контроллеры настроек Bubbles — приватные Swift-классы, поэтому
//    пункт аккуратно добавляется в уже показанный список настроек.
// ---------------------------------------------------------------

static NSString *bkLocalized(NSString *en, NSString *ru) {
    NSString *lang = [[[NSLocale preferredLanguages] firstObject] lowercaseString] ?: @"en";
    if ([lang hasPrefix:@"ru"] || [lang hasPrefix:@"uk"] || [lang hasPrefix:@"be"]) return ru;
    return en;
}

@interface BKNotificationsSettingsController : UITableViewController
@end

@implementation BKNotificationsSettingsController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = bkLocalized(@"Background notifications", @"Уведомления в фоне");
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    if (@available(iOS 15.0, *)) {
        self.tableView.sectionHeaderTopPadding = 0.0;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 1 : 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? bkLocalized(@"Notifications", @"Уведомления") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return bkLocalized(@"Bubbles shows notifications by itself, so the system suspends it a few seconds after you leave and they go silent.\nWith this on the app plays a silent track and stays in the background, so notifications always arrive.\nBattery use is noticeably higher.",
                           @"Bubbles показывает уведомления сам, поэтому система приостанавливает приложение через несколько секунд после выхода, и уведомления перестают приходить.\nС этой опцией приложение проигрывает беззвучную дорожку и остаётся в фоне, поэтому уведомления приходят всегда.\nРасход батареи заметно выше.");
    }
    return bkLocalized(@"Make sure Background App Refresh is enabled for Bubbles in iOS Settings, otherwise the system may still suspend it.",
                       @"Убедитесь, что для Bubbles включено «Обновление контента» в настройках iOS, иначе система всё равно может приостановить приложение.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"BKSwitchCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *toggle = [[UISwitch alloc] init];
        [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    }
    cell.textLabel.text = bkLocalized(@"Keep alive in background", @"Не засыпать в фоне");
    UISwitch *toggle = (UISwitch *)cell.accessoryView;
    toggle.on = bkKeepAliveEnabled();
    return cell;
}

- (void)toggleChanged:(UISwitch *)sender {
    bkSetKeepAliveEnabled(sender.isOn);
    klog(@"настройка: keepalive=%d", sender.isOn ? 1 : 0);
    if (sender.isOn) {
        ensureSilentAudio(@"settings-on");
    } else {
        bkStopSilentAudio(@"settings-off");
    }
}

@end

static const NSInteger kBKRowTag = 0x424B524F; // 'BKRO'

@interface BKEntryRowView : UIControl
@property (nonatomic, weak) UIViewController *host;
@end

@implementation BKEntryRowView

- (instancetype)initWithWidth:(CGFloat)width {
    self = [super initWithFrame:CGRectMake(0, 0, width, 52)];
    if (self) {
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.layer.cornerRadius = 10.0;
        self.clipsToBounds = YES;

        UILabel *title = [[UILabel alloc] init];
        title.translatesAutoresizingMaskIntoConstraints = NO;
        title.font = [UIFont systemFontOfSize:17.0];
        title.textColor = [UIColor labelColor];
        title.text = bkLocalized(@"Background notifications", @"Уведомления в фоне");
        [self addSubview:title];

        UILabel *value = [[UILabel alloc] init];
        value.translatesAutoresizingMaskIntoConstraints = NO;
        value.font = [UIFont systemFontOfSize:16.0];
        value.textColor = [UIColor secondaryLabelColor];
        value.textAlignment = NSTextAlignmentRight;
        value.text = bkKeepAliveEnabled() ? bkLocalized(@"On", @"Вкл") : bkLocalized(@"Off", @"Выкл");
        [self addSubview:value];

        UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
        chevron.translatesAutoresizingMaskIntoConstraints = NO;
        chevron.tintColor = [UIColor tertiaryLabelColor];
        chevron.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:chevron];

        [NSLayoutConstraint activateConstraints:@[
            [title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0],
            [title.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [value.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-8.0],
            [value.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [title.trailingAnchor constraintLessThanOrEqualToAnchor:value.leadingAnchor constant:-8.0],
            [chevron.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0],
            [chevron.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [chevron.widthAnchor constraintEqualToConstant:10.0],
            [chevron.heightAnchor constraintEqualToConstant:16.0],
        ]];

        [self addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    }
    return self;
}

- (void)tapped {
    self.alpha = 0.6;
    [UIView animateWithDuration:0.15 animations:^{
        self.alpha = 1.0;
    }];
    BKNotificationsSettingsController *controller = [[BKNotificationsSettingsController alloc] init];
    UINavigationController *navigationController = self.host.navigationController;
    if (navigationController) {
        [navigationController pushViewController:controller animated:YES];
    } else {
        UINavigationController *wrapper = [[UINavigationController alloc] initWithRootViewController:controller];
        [self.host presentViewController:wrapper animated:YES completion:nil];
    }
}

@end

static UITableView *bkFindTableView(UIView *root) {
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *subview in root.subviews) {
        UITableView *found = bkFindTableView(subview);
        if (found) return found;
    }
    return nil;
}

static UIScrollView *bkFindScrollView(UIView *root) {
    UIScrollView *best = nil;
    CGFloat bestArea = 0.0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count > 0) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([view isKindOfClass:[UIScrollView class]] && ![view isKindOfClass:[UITableView class]]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = (UIScrollView *)view;
            }
        }
        for (UIView *subview in view.subviews) [stack addObject:subview];
    }
    return best;
}

static void bkInjectRow(UIViewController *controller) {
    if (![controller isViewLoaded]) return;
    UIView *root = controller.view;
    if (!root) return;
    if ([root viewWithTag:kBKRowTag]) return;

    UITableView *tableView = bkFindTableView(root);
    if (tableView) {
        if (tableView.tableFooterView && tableView.tableFooterView.tag == kBKRowTag) return;
        CGFloat width = CGRectGetWidth(tableView.bounds);
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 76)];
        container.backgroundColor = [UIColor clearColor];
        container.tag = kBKRowTag;
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth;

        BKEntryRowView *row = [[BKEntryRowView alloc] initWithWidth:width - 40.0];
        row.host = controller;
        row.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        row.frame = CGRectMake(20.0, 12.0, width - 40.0, 52.0);
        [container addSubview:row];

        tableView.tableFooterView = container;
        klog(@"пункт настроек добавлен (table footer)");
        return;
    }

    UIScrollView *scrollView = bkFindScrollView(root);
    if (scrollView) {
        CGFloat width = CGRectGetWidth(scrollView.bounds) - 32.0;
        BKEntryRowView *row = [[BKEntryRowView alloc] initWithWidth:width];
        row.host = controller;
        row.tag = kBKRowTag;
        row.autoresizingMask = UIViewAutoresizingFlexibleWidth;

        CGFloat y = MAX(scrollView.contentSize.height, CGRectGetHeight(scrollView.bounds)) + 12.0;
        row.frame = CGRectMake(16.0, y, width, 52.0);
        [scrollView addSubview:row];
        scrollView.contentSize = CGSizeMake(scrollView.contentSize.width, y + 52.0 + 32.0);
        klog(@"пункт настроек добавлен (scroll view)");
        return;
    }

    CGFloat width = CGRectGetWidth(root.bounds) - 32.0;
    BKEntryRowView *row = [[BKEntryRowView alloc] initWithWidth:width];
    row.host = controller;
    row.tag = kBKRowTag;
    row.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    CGFloat height = CGRectGetHeight(root.bounds);
    row.frame = CGRectMake(16.0, height - 52.0 - 16.0, width, 52.0);
    [root addSubview:row];
    klog(@"пункт настроек добавлен (поверх окна)");
}

static BOOL bkBubblesSettingsClass(NSString *className) {
    return [className containsString:@"BubblesSettings"] || [className containsString:@"BubbleSettings"];
}

static void bkMaybeInject(UIViewController *controller) {
    if (![controller isKindOfClass:[UIViewController class]]) return;
    if (!bkBubblesSettingsClass(NSStringFromClass([controller class]))) return;
    __weak UIViewController *weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *strongController = weakController;
        if (strongController && strongController.view.window) {
            bkInjectRow(strongController);
        }
    });
}

%hook UINavigationController

- (void)pushViewController:(UIViewController *)viewController animated:(BOOL)animated {
    %orig;
    bkMaybeInject(viewController);
}

- (void)setViewControllers:(NSArray<UIViewController *> *)viewControllers animated:(BOOL)animated {
    %orig;
    if (viewControllers.count > 0) bkMaybeInject(viewControllers.lastObject);
}

%end

%hook UIViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (bkBubblesSettingsClass(NSStringFromClass([self class]))) bkMaybeInject(self);
}

%end
