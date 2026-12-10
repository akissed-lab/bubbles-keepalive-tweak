// BubblesKeepAlive — background notification keep-alive for Bubbles.
//
// The audio engine below is a 1:1 port of Whitegram's
// TelegramUI.WGBackgroundKeepAlive (recovered from the disassembly of
// TelegramUIFramework in Whitegram 8.1.1). Everything the original does is
// reproduced: the generated silent WAV, the exact audio session configuration,
// the 15 s watchdog, interruption / media-services-reset handling and the log
// messages. On top of it there is a switch in the Bubbles settings screen.
//
// This dylib is meant to be embedded into a sideloaded IPA, so it must not
// depend on CydiaSubstrate: all hooks are plain Objective-C runtime swizzles.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>

#pragma mark - Log

// Whitegram logs through TelegramCore.Logger; for a sideload build a plain file
// in Documents is the most useful thing (visible via the Files app).
static void BKLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[WGKeepAlive] %@", message);

    @synchronized ([NSProcessInfo processInfo]) {
        static NSDateFormatter *formatter;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            formatter = [[NSDateFormatter alloc] init];
            formatter.dateFormat = @"HH:mm:ss";
        });

        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (documents.length == 0) {
            return;
        }
        NSString *path = [documents stringByAppendingPathComponent:@"keepalive.log"];
        NSFileManager *fileManager = [NSFileManager defaultManager];

        NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
        if (attributes && [attributes fileSize] > 300000) {
            [fileManager removeItemAtPath:path error:nil];
        }

        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:[NSDate date]], message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (![fileManager fileExistsAtPath:path]) {
            [data writeToFile:path atomically:NO];
        } else {
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
            [handle seekToEndOfFile];
            [handle writeData:data];
            [handle closeFile];
        }
    }
}

#pragma mark - Localization and settings

static BOOL BKIsRussian(void) {
    NSString *language = [[[NSLocale preferredLanguages] firstObject] lowercaseString] ?: @"en";
    return [language hasPrefix:@"ru"] || [language hasPrefix:@"uk"] || [language hasPrefix:@"be"];
}

static NSString *BKL(NSString *english, NSString *russian) {
    return BKIsRussian() ? russian : english;
}

// Same idea as Whitegram's wg_backgroundKeepAlive. Defaults to on: this tweak
// exists precisely to keep notifications alive, the switch is there to turn it
// off.
static NSString *const kBKEnabledKey = @"bubblesBackgroundKeepAlive";

static BOOL BKEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kBKEnabledKey] == nil) {
        return YES;
    }
    return [defaults boolForKey:kBKEnabledKey];
}

static void BKSetEnabled(BOOL enabled) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:kBKEnabledKey];
    [defaults synchronize];
}

// Real application state (never faked).
static BOOL gBKInBackground = NO;

#pragma mark - Keep-alive engine (port of WGBackgroundKeepAlive)

@interface BKBackgroundKeepAlive : NSObject <AVAudioPlayerDelegate>
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, strong) NSTimer *watchdog;
@property (nonatomic, assign) BOOL holding;
@property (nonatomic, assign) BOOL wantsKeepAlive;
+ (instancetype)shared;
- (void)setKeepAliveWanted:(BOOL)wanted;
@end

@implementation BKBackgroundKeepAlive

+ (instancetype)shared {
    static BKBackgroundKeepAlive *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BKBackgroundKeepAlive alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _player = nil;
        _holding = NO;
        _wantsKeepAlive = NO;

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self
                   selector:@selector(handleInterruption:)
                       name:AVAudioSessionInterruptionNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleMediaServicesReset:)
                       name:AVAudioSessionMediaServicesWereResetNotification
                     object:nil];
    }
    return self;
}

#pragma mark Silent WAV

- (NSURL *)silenceFileURL {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (documents.length == 0) {
        documents = NSTemporaryDirectory();
    }
    return [NSURL fileURLWithPath:[documents stringByAppendingPathComponent:@"wg_keepalive_silence.wav"]];
}

- (NSData *)silenceWAVData {
    // Exactly what Whitegram writes: 8000 Hz, 16-bit, mono, one second of zeroes.
    const uint32_t sampleRate = 8000;
    const uint16_t channels = 1;
    const uint16_t bitsPerSample = 16;
    const uint16_t blockAlign = channels * bitsPerSample / 8;   // 2
    const uint32_t byteRate = sampleRate * blockAlign;          // 16000
    const uint32_t dataSize = byteRate;                         // 16000 bytes = 1 s
    const uint32_t riffSize = 36 + dataSize;                    // 16036

    NSMutableData *data = [NSMutableData dataWithCapacity:44 + dataSize];
    uint16_t u16;
    uint32_t u32;

    [data appendBytes:"RIFF" length:4];
    u32 = riffSize;      [data appendBytes:&u32 length:4];
    [data appendBytes:"WAVE" length:4];
    [data appendBytes:"fmt " length:4];
    u32 = 16;            [data appendBytes:&u32 length:4];
    u16 = 1;             [data appendBytes:&u16 length:2]; // PCM
    u16 = channels;      [data appendBytes:&u16 length:2];
    u32 = sampleRate;    [data appendBytes:&u32 length:4];
    u32 = byteRate;      [data appendBytes:&u32 length:4];
    u16 = blockAlign;    [data appendBytes:&u16 length:2];
    u16 = bitsPerSample; [data appendBytes:&u16 length:2];
    [data appendBytes:"data" length:4];
    u32 = dataSize;      [data appendBytes:&u32 length:4];
    [data appendData:[NSMutableData dataWithLength:dataSize]]; // zeroes
    return data;
}

#pragma mark Start / stop

- (void)start {
    if (self.holding) {
        return;
    }
    if (!gBKInBackground) {
        return;
    }

    NSURL *url = [self silenceFileURL];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:url.path]) {
        NSError *writeError = nil;
        if (![[self silenceWAVData] writeToURL:url options:NSDataWritingAtomic error:&writeError]) {
            BKLog(@"тишину записать не удалось: %@", writeError.localizedDescription ?: @"");
            return;
        }
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;

    if (![session setCategory:AVAudioSessionCategoryPlayback
                         mode:AVAudioSessionModeDefault
                      options:AVAudioSessionCategoryOptionMixWithOthers
                        error:&error]) {
        BKLog(@"сессию поднять не удалось: %@", error.localizedDescription ?: @"");
        return;
    }
    error = nil;
    if (![session setActive:YES error:&error]) {
        BKLog(@"сессию поднять не удалось: %@", error.localizedDescription ?: @"");
        return;
    }
    error = nil;

    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&error];
    if (!player) {
        NSError *deactivateError = nil;
        [session setActive:NO
               withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                     error:&deactivateError];
        BKLog(@"проигрыватель не создался: %@", error.localizedDescription ?: @"");
        return;
    }

    player.delegate = self;
    player.numberOfLoops = -1;
    player.volume = 0.0f;
    [player prepareToPlay];

    if (![player play]) {
        NSError *deactivateError = nil;
        [session setActive:NO
               withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                     error:&deactivateError];
        BKLog(@"play() вернул false");
        return;
    }

    self.player = player;
    self.holding = YES;
    BKLog(@"удержание началось");
}

- (void)stop {
    if (!self.holding) {
        return;
    }
    self.holding = NO;
    if (self.player) {
        [self.player stop];
    }
    self.player = nil;
    BKLog(@"удержание остановлено");

    NSError *error = nil;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:&error];
}

#pragma mark Watchdog

- (void)scheduleRestart {
    if (self.watchdog) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    self.watchdog = [NSTimer timerWithTimeInterval:15.0 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        if (strongSelf.wantsKeepAlive && !strongSelf.holding) {
            [strongSelf start];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.watchdog forMode:NSRunLoopCommonModes];
}

- (void)setKeepAliveWanted:(BOOL)wanted {
    self.wantsKeepAlive = wanted;
    if (wanted) {
        [self scheduleRestart];
        [self start];
    } else {
        [self.watchdog invalidate];
        self.watchdog = nil;
        [self stop];
    }
}

#pragma mark Notifications

- (void)handleInterruption:(NSNotification *)notification {
    NSNumber *type = notification.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!type) {
        return;
    }
    // Reproduced exactly: on "Ended" the original stops and lets the watchdog
    // bring the session back, on "Began" it retries immediately.
    if (type.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
        if (self.holding) {
            self.holding = NO;
            [self.player stop];
            self.player = nil;
            BKLog(@"звук перехвачен другим приложением");
        }
    } else if (self.wantsKeepAlive) {
        BKLog(@"перехват закончился, пробуем снова");
        [self start];
    }
}

- (void)handleMediaServicesReset:(NSNotification *)notification {
    if (!self.wantsKeepAlive) {
        return;
    }
    self.holding = NO;
    self.player = nil;
    BKLog(@"звуковая подсистема перезапущена, собираем заново");
    [self start];
}

#pragma mark AVAudioPlayerDelegate

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (!self.wantsKeepAlive) {
        return;
    }
    self.holding = NO;
    self.player = nil;
    [self start];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    BKLog(@"ошибка декодирования: %@", error.localizedDescription ?: @"");
    if (!self.wantsKeepAlive) {
        return;
    }
    self.holding = NO;
    self.player = nil;
    [self start];
}

@end

#pragma mark - Settings screen

@interface BKNotificationsSettingsController : UITableViewController
@end

@implementation BKNotificationsSettingsController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = BKL(@"Background notifications", @"Уведомления в фоне");
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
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
    return section == 0 ? BKL(@"Notifications", @"Уведомления") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return BKL(@"Bubbles shows notifications by itself, so the system suspends it a few seconds after you leave and they go silent.\nWith this on the app plays a silent track and stays in the background, so notifications always arrive.\nBattery use is noticeably higher.",
                   @"Bubbles показывает уведомления сам, поэтому система приостанавливает приложение через несколько секунд после выхода, и уведомления перестают приходить.\nС этой опцией приложение проигрывает беззвучную дорожку и остаётся в фоне, поэтому уведомления приходят всегда.\nРасход батареи заметно выше.");
    }
    return BKL(@"Make sure Background App Refresh is enabled for Bubbles in iOS Settings, otherwise the system may still suspend it.",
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
    cell.textLabel.text = BKL(@"Keep alive in background", @"Не засыпать в фоне");
    UISwitch *toggle = (UISwitch *)cell.accessoryView;
    toggle.on = BKEnabled();
    return cell;
}

- (void)toggleChanged:(UISwitch *)sender {
    BKSetEnabled(sender.isOn);
    BKLog(@"настройка: keepalive=%@", sender.isOn ? @"вкл" : @"выкл");
    if (!sender.isOn) {
        [[BKBackgroundKeepAlive shared] setKeepAliveWanted:NO];
    }
}

@end

#pragma mark - Entry point in the Bubbles settings screen

static void BKOpenSettings(UIViewController *host) {
    if (!host) {
        return;
    }
    BKNotificationsSettingsController *controller = [[BKNotificationsSettingsController alloc] init];
    UINavigationController *navigationController = host.navigationController;
    if (navigationController) {
        [navigationController pushViewController:controller animated:YES];
        return;
    }
    UINavigationController *wrapper = [[UINavigationController alloc] initWithRootViewController:controller];
    __weak UINavigationController *weakWrapper = wrapper;
    controller.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithPrimaryAction:[UIAction actionWithHandler:^(UIAction *action) {
            [weakWrapper dismissViewControllerAnimated:YES completion:nil];
        }]];
    [host presentViewController:wrapper animated:YES completion:nil];
}

static void BKInstallSettingsEntry(UIViewController *controller) {
    if (!controller) {
        return;
    }
    UINavigationItem *navigationItem = controller.navigationItem;
    if (!navigationItem) {
        return;
    }

    NSString *title = BKL(@"Background notifications", @"Уведомления в фоне");
    for (UIBarButtonItem *existing in navigationItem.rightBarButtonItems) {
        if ([existing.title isEqualToString:title]) {
            return;
        }
    }
    if ([navigationItem.rightBarButtonItem.title isEqualToString:title]) {
        return;
    }

    __weak UIViewController *weakController = controller;
    UIBarButtonItem *item =
        [[UIBarButtonItem alloc] initWithPrimaryAction:[UIAction actionWithHandler:^(UIAction *action) {
            BKOpenSettings(weakController);
        }]];
    item.title = title;

    NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray array];
    if (navigationItem.rightBarButtonItems.count > 0) {
        [items addObjectsFromArray:navigationItem.rightBarButtonItems];
    } else if (navigationItem.rightBarButtonItem) {
        [items addObject:navigationItem.rightBarButtonItem];
    }
    [items insertObject:item atIndex:0];
    navigationItem.rightBarButtonItems = items;

    BKLog(@"пункт «Уведомления в фоне» добавлен в %@", NSStringFromClass([controller class]));
}

static BOOL BKBubblesSettingsController(UIViewController *controller) {
    NSString *name = NSStringFromClass([controller class]);
    return [name containsString:@"BubblesSettings"] || [name containsString:@"BubbleSettings"];
}

#pragma mark - Runtime hooks (no CydiaSubstrate)

static void BKSwizzleInstanceMethod(Class cls, SEL original, SEL replacement) {
    if (!cls) {
        return;
    }
    Method originalMethod = class_getInstanceMethod(cls, original);
    Method replacementMethod = class_getInstanceMethod(cls, replacement);
    if (!originalMethod || !replacementMethod) {
        BKLog(@"swizzle: нет метода %@ в %@", NSStringFromSelector(original), NSStringFromClass(cls));
        return;
    }
    if (class_addMethod(cls, original, method_getImplementation(replacementMethod), method_getTypeEncoding(replacementMethod))) {
        class_replaceMethod(cls, replacement, method_getImplementation(originalMethod), method_getTypeEncoding(originalMethod));
    } else {
        method_exchangeImplementations(originalMethod, replacementMethod);
    }
}

@interface UIViewController (BKKeepAliveHooks)
- (void)bk_viewDidAppear:(BOOL)animated;
@end

@implementation UIViewController (BKKeepAliveHooks)

- (void)bk_viewDidAppear:(BOOL)animated {
    [self bk_viewDidAppear:animated];
    if (BKBubblesSettingsController(self)) {
        BKInstallSettingsEntry(self);
    }
}

@end

// The Bubbles settings controller is a private Swift class and its
// viewDidAppear: override does not necessarily call super. Hook the concrete
// classes as well, so the entry is installed even in that case.
static NSMutableDictionary<NSString *, NSValue *> *gBKOriginalAppearIMPs = nil;

static void BKSettingsViewDidAppear(id self, SEL _cmd, BOOL animated) {
    Class cls = object_getClass(self);
    NSValue *originalValue = nil;
    while (cls && !(originalValue = gBKOriginalAppearIMPs[NSStringFromClass(cls)])) {
        cls = class_getSuperclass(cls);
    }
    if (originalValue) {
        IMP original = (IMP)[originalValue pointerValue];
        ((void (*)(id, SEL, BOOL))original)(self, _cmd, animated);
    }
    if (BKBubblesSettingsController((UIViewController *)self)) {
        BKInstallSettingsEntry((UIViewController *)self);
    }
}

static void BKHookSettingsViewDidAppear(Class cls) {
    if (!cls || ![cls isSubclassOfClass:[UIViewController class]]) {
        return;
    }
    NSString *key = NSStringFromClass(cls);
    if (gBKOriginalAppearIMPs[key]) {
        return;
    }
    SEL selector = @selector(viewDidAppear:);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        return;
    }
    if (!gBKOriginalAppearIMPs) {
        gBKOriginalAppearIMPs = [NSMutableDictionary dictionary];
    }
    gBKOriginalAppearIMPs[key] = [NSValue valueWithPointer:method_getImplementation(method)];
    class_replaceMethod(cls, selector, (IMP)BKSettingsViewDidAppear, method_getTypeEncoding(method));
    BKLog(@"swizzled viewDidAppear: для %@", key);
}

static void BKHookAllSettingsClasses(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) {
        return;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    if (!classes) {
        return;
    }
    count = objc_getClassList(classes, count);
    int matched = 0;
    for (int index = 0; index < count; index++) {
        Class cls = classes[index];
        const char *name = class_getName(cls);
        if (!name) {
            continue;
        }
        if (!strstr(name, "BubbleSettings") && !strstr(name, "BubblesSettings")) {
            continue;
        }
        if (![cls isSubclassOfClass:[UIViewController class]]) {
            continue;
        }
        BKHookSettingsViewDidAppear(cls);
        matched++;
    }
    free(classes);
    BKLog(@"классов настроек Bubbles найдено: %d", matched);
}

#pragma mark - Application lifecycle

@interface BKLifecycleObserver : NSObject
@end

@implementation BKLifecycleObserver

+ (instancetype)shared {
    static BKLifecycleObserver *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BKLifecycleObserver alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self
                   selector:@selector(didEnterBackground:)
                       name:UIApplicationDidEnterBackgroundNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(willEnterForeground:)
                       name:UIApplicationWillEnterForegroundNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(didBecomeActive:)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(willTerminate:)
                       name:UIApplicationWillTerminateNotification
                     object:nil];
    }
    return self;
}

- (void)didEnterBackground:(NSNotification *)notification {
    gBKInBackground = YES;
    if (!BKEnabled()) {
        BKLog(@"ушли в фон, удержание выключено в настройках");
        return;
    }
    BKLog(@"ушли в фон, включаем удержание");
    [[BKBackgroundKeepAlive shared] setKeepAliveWanted:YES];
}

- (void)willEnterForeground:(NSNotification *)notification {
    gBKInBackground = NO;
    [[BKBackgroundKeepAlive shared] setKeepAliveWanted:NO];
    BKLog(@"вернулись в активное состояние, удержание снято");
}

- (void)didBecomeActive:(NSNotification *)notification {
    gBKInBackground = NO;
    [[BKBackgroundKeepAlive shared] setKeepAliveWanted:NO];
}

- (void)willTerminate:(NSNotification *)notification {
    [[BKBackgroundKeepAlive shared] setKeepAliveWanted:NO];
}

@end

#pragma mark - Bootstrap

__attribute__((constructor))
static void BKBootstrap(void) {
    @autoreleasepool {
        // The dylib loads very early; give UIKit a moment to come up.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            BKLog(@"=== BubblesKeepAlive загружен (порт WGBackgroundKeepAlive) ===");
            BKLog(@"настройка keepalive=%@", BKEnabled() ? @"вкл" : @"выкл");

            BKSwizzleInstanceMethod([UIViewController class],
                                    @selector(viewDidAppear:),
                                    @selector(bk_viewDidAppear:));
            BKHookAllSettingsClasses();

            [BKLifecycleObserver shared];
            [BKBackgroundKeepAlive shared];
        });
    }
}
