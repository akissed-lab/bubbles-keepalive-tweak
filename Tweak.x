#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

static AVAudioPlayer *silentPlayer;

static void startSilentAudio(void) {
    if (silentPlayer && silentPlayer.isPlaying) {
        return;
    }
    NSError *error = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    [session setActive:YES error:&error];

    // Generate 1s of silence WAV in memory (8kHz, 8-bit mono)
    NSMutableData *wavData = [NSMutableData dataWithLength:8044];
    uint8_t *bytes = (uint8_t *)[wavData mutableBytes];
    memset(bytes, 0, 8044);
    memcpy(bytes, "RIFF", 4);
    uint32_t riffSize = 8036;
    memcpy(bytes + 4, &riffSize, 4);
    memcpy(bytes + 8, "WAVEfmt ", 8);
    uint32_t fmtSize = 16;
    memcpy(bytes + 16, &fmtSize, 4);
    uint16_t audioFormat = 1; // PCM
    memcpy(bytes + 20, &audioFormat, 2);
    uint16_t numChannels = 1;
    memcpy(bytes + 22, &numChannels, 2);
    uint32_t sampleRate = 8000;
    memcpy(bytes + 24, &sampleRate, 4);
    uint32_t byteRate = 8000;
    memcpy(bytes + 28, &byteRate, 4);
    uint16_t blockAlign = 1;
    memcpy(bytes + 32, &blockAlign, 2);
    uint16_t bitsPerSample = 8;
    memcpy(bytes + 34, &bitsPerSample, 2);
    memcpy(bytes + 36, "data", 4);
    uint32_t dataSize = 8000;
    memcpy(bytes + 40, &dataSize, 4);
    // fill data with 128 for 8-bit unsigned silence? better 128; but easier: set all zeros then note: 8-bit PCM is unsigned, silence is 128
    // fix: set data bytes to 128
    for (int i = 44; i < 8044; i++) {
        bytes[i] = 128;
    }

    silentPlayer = [[AVAudioPlayer alloc] initWithData:wavData error:&error];
    if (error) {
        NSLog(@"[BubblesKeepAlive] player error: %@", error);
        return;
    }
    silentPlayer.numberOfLoops = -1;
    silentPlayer.volume = 0.01f;
    [silentPlayer play];
}

static void stopSilentAudio(void) {
    if (silentPlayer) {
        [silentPlayer stop];
        silentPlayer = nil;
    }
    NSError *error = nil;
    [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
}

%ctor {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                startSilentAudio();
            }];
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                stopSilentAudio();
            }];
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillTerminateNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                stopSilentAudio();
            }];
        });
    }
}
