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

static int richGeneration = 0;
static NSString *lastRichKey = @"";
static __weak UIView *lastBannerView = nil;
static NSInteger richCounter = 0;

static void attemptRich(int gen, int attempt);

static void retryRich(int gen, int attempt) {
    if (attempt >= 6) {
        klog(@"баннер не найден или не распознан, шлю обычное уведомление");
        schedulePost();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        attemptRich(gen, attempt + 1);
    });
}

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

static void attemptRich(int gen, int attempt) {
    if (gen != richGeneration || !gInBackground) return;

    UIView *banner = nil;
    for (UIWindow *w in allAppWindows()) {
        banner = findViewWithNode(w, @"ChatMessageNotificationItem.ChatMessageNotificationItemNode", 0);
        if (banner) break;
    }
    if (!banner) { retryRich(gen, attempt); return; }

    NSMutableArray<UIView *> *tv = [NSMutableArray array];
    collectTextViews(banner, tv, 0);
    [tv sortUsingComparator:^NSComparisonResult(UIView *x, UIView *y) {
        CGFloat ya = [x convertRect:x.bounds toView:nil].origin.y;
        CGFloat yb = [y convertRect:y.bounds toView:nil].origin.y;
        return ya < yb ? NSOrderedAscending : (ya > yb ? NSOrderedDescending : NSOrderedSame);
    }];

    NSMutableArray *images = [NSMutableArray array];   // NSValue с CGImageRef
    for (UIView *v in tv) {
        CGImageRef img = copyImageFromLayer(v.layer, 0);
        if (img) [images addObject:[NSValue valueWithPointer:img]];
    }
    if (images.count < 2) {
        for (NSValue *val in images) CGImageRelease((CGImageRef)val.pointerValue);
        klog(@"в баннере картинок текста: %lu из %lu узлов (попытка %d)",
             (unsigned long)images.count, (unsigned long)tv.count, attempt);
        retryRich(gen, attempt);
        return;
    }

    __weak UIView *weakBanner = banner;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGImageRef titleImg = (CGImageRef)((NSValue *)images[0]).pointerValue;
        CGImageRef bodyImg  = (CGImageRef)((NSValue *)images[1]).pointerValue;
        NSString *title = recognizeImage(titleImg);
        NSString *body  = recognizeImage(bodyImg);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (title.length == 0 && body.length == 0) {
                saveDebugPNG(titleImg, @"ocrfail_title.png");
                saveDebugPNG(bodyImg, @"ocrfail_body.png");
            }
            for (NSValue *val in images) CGImageRelease((CGImageRef)val.pointerValue);

            if (gen != richGeneration) return;
            NSString *key = [NSString stringWithFormat:@"%@|%@", title, body];
            BOOL isNew = (weakBanner != lastBannerView) || ![key isEqualToString:lastRichKey];
            klog(@"баннер: имя='%@' текст='%@' новый=%d (попытка %d)", title, body, isNew, attempt);
            if (body.length && isNew) {
                lastRichKey = key;
                lastBannerView = weakBanner;
                postRich(title, body);
            } else {
                retryRich(gen, attempt);
            }
        });
    });
}

static void scheduleRich(void) {
    if (!gInBackground) return;
    int gen = ++richGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        attemptRich(gen, 0);
    });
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
