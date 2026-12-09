// SilentKeepAlive.m
// Держит приложение живым в фоне через тихое аудио.
//
// Сборка на маке (Xcode CLI tools):
//   xcrun -sdk iphoneos clang -arch arm64 -miphoneos-version-min=14.0 \
//     -dynamiclib -fobjc-arc -framework Foundation -framework UIKit \
//     -framework AVFoundation SilentKeepAlive.m -o SilentKeepAlive.dylib
//
// Дальше инжектишь dylib через Sideloadly / ESign и подписываешь как обычно.
// ВАЖНО: в Info.plist приложения должен быть
//   UIBackgroundModes -> audio
// Иначе iOS всё равно усыпит процесс.

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

static AVAudioEngine *gEngine;
static AVAudioPlayerNode *gPlayer;

static void StartSilence(void) {
    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&err];
    [session setActive:YES error:&err];

    if (gEngine.isRunning && gPlayer.isPlaying) return;

    [gPlayer stop];
    [gEngine stop];

    gEngine = [[AVAudioEngine alloc] init];
    gPlayer = [[AVAudioPlayerNode alloc] init];

    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
    AVAudioFrameCount frames = 44100; // 1 секунда тишины, крутится по кругу
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:frames];
    buf.frameLength = frames;
    memset(buf.floatChannelData[0], 0, frames * sizeof(float));

    [gEngine attachNode:gPlayer];
    [gEngine connect:gPlayer to:gEngine.mainMixerNode format:fmt];

    if (![gEngine startAndReturnError:&err]) {
        NSLog(@"[SilentKeepAlive] engine start failed: %@", err);
        return;
    }
    [gPlayer scheduleBuffer:buf atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [gPlayer play];
}

static void Restart(NSNotification *n) {
    dispatch_async(dispatch_get_main_queue(), ^{ StartSilence(); });
}

__attribute__((constructor))
static void SilentKeepAliveInit(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    NSOperationQueue *q = [NSOperationQueue mainQueue];

    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:q usingBlock:^(NSNotification *n) { Restart(n); }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:q usingBlock:^(NSNotification *n) { Restart(n); }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:q usingBlock:^(NSNotification *n) { Restart(n); }];
    // звонок, будильник, Siri и т.п. прерывают сессию - поднимаем заново
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:q usingBlock:^(NSNotification *n) {
        NSUInteger type = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeEnded) Restart(n);
    }];
    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:q usingBlock:^(NSNotification *n) { Restart(n); }];
    [nc addObserverForName:AVAudioEngineConfigurationChangeNotification object:nil queue:q usingBlock:^(NSNotification *n) { Restart(n); }];
}
