#import "audio_session.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#define SDL_MAIN_HANDLED
#include <SDL.h>
#include "ios_audio.h"
#include "audio_pcm.h"
#include <stdlib.h>

@interface SkyrimAudioSession ()
@property(nonatomic) BOOL observing;
@property(nonatomic) SDL_AudioDeviceID probeDevice;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, copy) void (^completion)(NSString *);
@end

@implementation SkyrimAudioSession
+ (instancetype)shared {
    static SkyrimAudioSession *s;
    static dispatch_once_t once;
    dispatch_once(&once,^{s=[SkyrimAudioSession new];});
    return s;
}
- (void)startObserving {
    NSAssert(NSThread.isMainThread,@"Audio lifecycle must run on main thread");
    if (self.observing) return;
    self.observing=YES;
    NSNotificationCenter *n=NSNotificationCenter.defaultCenter;
    [n addObserver:self selector:@selector(interrupted:) name:AVAudioSessionInterruptionNotification object:nil];
    [n addObserver:self selector:@selector(routeChanged:) name:AVAudioSessionRouteChangeNotification object:nil];
    [n addObserver:self selector:@selector(reset:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    [n addObserver:self selector:@selector(inactive:) name:UIApplicationWillResignActiveNotification object:nil];
    [n addObserver:self selector:@selector(active:) name:UIApplicationDidBecomeActiveNotification object:nil];
}
- (void)finish:(NSString *)status {
    [self.timer invalidate]; self.timer=nil;
    if(self.probeDevice) {
        SDL_ClearQueuedAudio(self.probeDevice);
        SDL_CloseAudioDevice(self.probeDevice); self.probeDevice=0;
    }
    void (^done)(NSString *)=self.completion;
    self.completion=nil;
    if(done) done(status);
}
- (void)onMain:(dispatch_block_t)block {
    if(NSThread.isMainThread) block(); else dispatch_async(dispatch_get_main_queue(),block);
}
- (void)interrupted:(NSNotification *)note {
    NSUInteger type=[note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    [self onMain:^{
        BOOL began=type==AVAudioSessionInterruptionTypeBegan;
        ios_audio_set_blocked(IOS_AUDIO_INTERRUPTION,began);
        if(began && self.probeDevice) [self finish:@"Audio interrupted; run test again"];
        /* No automatic replay. SDL owns the actual CoreAudio session. */
    }];
}
- (void)routeChanged:(NSNotification *)note {
    (void)note;
    [self onMain:^{ios_audio_route_changed();}];
}
- (void)reset:(NSNotification *)note {
    (void)note;
    [self onMain:^{
        ios_audio_set_blocked(IOS_AUDIO_RESET,1);
        if(self.probeDevice) [self finish:@"Audio services reset; run test again"];
        ios_audio_set_blocked(IOS_AUDIO_RESET,0);
    }];
}
- (void)inactive:(NSNotification *)note {
    (void)note;
    [self onMain:^{
        ios_audio_set_blocked(IOS_AUDIO_BACKGROUND,1);
        if(self.probeDevice) [self finish:@"Audio paused while app inactive"];
    }];
}
- (void)active:(NSNotification *)note {
    (void)note;
    [self onMain:^{ios_audio_set_blocked(IOS_AUDIO_BACKGROUND,0);}];
}
- (void)playDiagnostic:(void (^)(NSString *status))completion {
    NSAssert(NSThread.isMainThread,@"Audio diagnostics require main thread");
    if(self.probeDevice || self.completion) {completion(@"Audio test already running");return;}
    if(ios_audio_is_suspended()) {completion(@"Audio session unavailable");return;}
    self.completion=completion;
    SDL_SetMainReady();
    SDL_SetHint(SDL_HINT_IOS_AUDIO_CATEGORY,"AVAudioSessionCategoryAmbient");
    if(!SDL_WasInit(SDL_INIT_AUDIO) && SDL_InitSubSystem(SDL_INIT_AUDIO)!=0) {
        [self finish:[NSString stringWithFormat:@"SDL audio init: %s",SDL_GetError()]];return;
    }
    SDL_AudioSpec want={0},have={0};
    want.freq=48000;want.format=AUDIO_F32SYS;want.channels=2;want.samples=512;
    self.probeDevice=SDL_OpenAudioDevice(NULL,0,&want,&have,0);
    if(!self.probeDevice) {[self finish:[NSString stringWithFormat:@"Audio open: %s",SDL_GetError()]];return;}
    const size_t frames=48000/4;
    float *pcm=calloc(frames*2,sizeof(float));
    if(!pcm) {[self finish:@"Audio buffer allocation failed"];return;}
    ios_audio_tone(pcm,frames,48000);
    int rc=SDL_QueueAudio(self.probeDevice,pcm,(Uint32)(frames*2*sizeof(float)));
    free(pcm);
    if(rc) {[self finish:[NSString stringWithFormat:@"Audio queue: %s",SDL_GetError()]];return;}
    SDL_PauseAudioDevice(self.probeDevice,0);
    NSTimeInterval deadline=NSProcessInfo.processInfo.systemUptime+2.0;
    NSString *driver=[NSString stringWithUTF8String:SDL_GetCurrentAudioDriver() ?: "unknown"];
    __weak typeof(self) weakSelf=self;
    self.timer=[NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer){
        (void)timer;
        SkyrimAudioSession *s=weakSelf;
        if(!s || !s.probeDevice) return;
        if(SDL_GetQueuedAudioSize(s.probeDevice)==0) {
            [s finish:[NSString stringWithFormat:@"Audio queue drained (%@, %d Hz). Confirm you heard the tone.",driver,have.freq]];
        } else if(NSProcessInfo.processInfo.systemUptime>=deadline) {
            [s finish:@"Audio queue did not drain before timeout"];
        }
    }];
}
@end
