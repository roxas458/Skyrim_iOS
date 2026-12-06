#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#include <SDL.h>
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "game_data.h"
#include "audio_session.h"
#include "ios_audio.h"
#include "game_manifest.h"
#include "ios_perf.h"
#include "ios_gameplay.h"
#import "perf_monitor.h"

extern int skyrim_runtime_main(int argc,char **argv);
/* Direct symbol for SDL's statically linked Vulkan backend. */
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL skyrim_ios_vk_get_instance_proc_addr(VkInstance i,const char *name) {
    return vkGetInstanceProcAddr(i,name);
}
static NSString *sha256(NSURL *url) {
    NSFileHandle *h=[NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if(!h)return nil;
    CC_SHA256_CTX c;CC_SHA256_Init(&c);
    BOOL ok=YES;
    for(;;){
        NSData *d=[h readDataUpToLength:65536 error:nil];
        if(!d){ok=NO;break;}if(!d.length)break;
        CC_SHA256_Update(&c,d.bytes,(CC_LONG)d.length);
    }
    [h closeAndReturnError:nil];
    if(!ok)return nil;
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];CC_SHA256_Final(hash,&c);
    NSMutableString *s=[NSMutableString stringWithCapacity:64];
    for(unsigned i=0;i<sizeof hash;i++)[s appendFormat:@"%02x",hash[i]];
    return s;
}
static NSString *verify(NSURL *root) {
    NSFileManager *fm=NSFileManager.defaultManager;
    for(NSString *candidate in @[@"TESV.exe.unpacked.exe",@"TESV_unpacked.exe"]){
        if([fm fileExistsAtPath:[root URLByAppendingPathComponent:candidate].path])
            return @"Unexpected alternate executable; canonical module set required";
    }
    NSArray *names=@[@"TESV.exe",@"d3dx9_42.dll",@"binkw32.dll",@"X3DAudio1_7.dll"];
    for(NSUInteger i=0;i<names.count;i++){
        NSURL *u=[root URLByAppendingPathComponent:names[i]];
        NSString *expected=[NSString stringWithUTF8String:ios_game_hashes[i]];
        if(![sha256(u) isEqualToString:expected])
            return [NSString stringWithFormat:@"Missing or mismatched local module: %@",names[i]];
    }
    return nil;
}
static void startup_stage(NSString *stage,NSString *message) {
    NSLog(@"startup: %@: %@",stage,message);
    NSURL *url=[SkyrimGameData.saveURL URLByAppendingPathComponent:@"startup-result.txt"];
    NSString *line=[NSString stringWithFormat:@"%@: %@\n",stage,message ?: @""];
    NSError *error=nil;
    if(![line writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error])
        NSLog(@"Cannot write startup status: %@",error);
}
static int startup_error(NSString *stage,NSString *message) {
    startup_stage(stage,message);
    ios_gameplay_event("startup_rejected",1,0);
#ifndef IOS_STARTUP_FIXTURE
    SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR,"Skyrim iOS",message.UTF8String,NULL);
#endif
    return 1;
}
int SDL_main(int argc,char **argv) {
    (void)argc;(void)argv;
    @autoreleasepool {
        NSError *error=nil;
        if(![SkyrimGameData prepareDirectories:&error])return startup_error(@"rejected:directories",error.localizedDescription);
        startup_stage(@"checking",@"Validating local installation");
#ifndef IOS_STARTUP_FIXTURE
        if(!ios_gameplay_begin(SkyrimGameData.saveURL.fileSystemRepresentation))
            return startup_error(@"rejected:telemetry",@"Cannot create local gameplay evidence log");
#endif
        NSURL *root=SkyrimGameData.gameURL;
        NSURL *save=SkyrimGameData.saveURL;
        NSURL *docs=[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *incoming=[docs URLByAppendingPathComponent:@"SkyrimImport" isDirectory:YES];
        if(![NSFileManager.defaultManager fileExistsAtPath:root.path] &&
           [NSFileManager.defaultManager fileExistsAtPath:incoming.path]){
            if(![SkyrimGameData importFolder:incoming error:&error])return startup_error(@"rejected:import",error.localizedDescription);
        }
        // Bundle resources are read-only; stage a private writable installation.
        // Do not replace an existing installation or saves automatically.
        NSURL *bundled=[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Game" isDirectory:YES];
        if(![NSFileManager.defaultManager fileExistsAtPath:root.path] &&
           [NSFileManager.defaultManager fileExistsAtPath:bundled.path]){
            NSString *bundleReason=verify(bundled);
            if(bundleReason)return startup_error(@"rejected:bundle-fingerprint",bundleReason);
            startup_stage(@"importing-bundle",@"Preparing writable local game data");
            if(![SkyrimGameData importFolder:bundled error:&error])
                return startup_error(@"rejected:bundle-import",error.localizedDescription);
        }
        if(![SkyrimGameData validateImportedGame:&error])
            return startup_error(@"rejected:data",error.localizedDescription);
        NSString *reason=verify(root);
        if(reason)return startup_error(@"rejected:fingerprint",[reason stringByAppendingString:@"\nImport the matching authorized game files first."]);
#ifdef IOS_STARTUP_FIXTURE
        // This build is only a negative preflight test and may never enter the game.
        return startup_error(@"rejected:fixture",@"The startup fixture cannot execute a game");
#endif
        if(strlen(root.fileSystemRepresentation)>=1024 || strlen(save.fileSystemRepresentation)>=1024)
            return startup_error(@"rejected:path",@"App directory path exceeds runtime limit");
        NSURL *log=[save URLByAppendingPathComponent:@"startup.log"];
        if(!freopen(log.fileSystemRepresentation,"w",stderr))return startup_error(@"rejected:log",@"Cannot create startup log");
        setvbuf(stderr,NULL,_IOLBF,0);
        fprintf(stderr,"iOS 0.9.8: verified local module fingerprints\n");
        startup_stage(@"verified",@"Game data and module fingerprints passed");
        ios_gameplay_event("preflight_verified",1,0);
        ios_perf_load(save.fileSystemRepresentation);
        ios_perf_monitor_start();
        [[SkyrimAudioSession shared] startObserving];
        SDL_SetHint(SDL_HINT_AUDIO_CATEGORY,"AVAudioSessionCategoryAmbient");
        setenv("DXVK_LOG_PATH",save.fileSystemRepresentation,1);
        setenv("DXVK_STATE_CACHE_PATH",save.fileSystemRepresentation,1);
        char *args[]={(char *)"SkyrimIOSGame",(char *)root.fileSystemRepresentation,(char *)save.fileSystemRepresentation,NULL};
        startup_stage(@"entering-runtime",@"Calling native Runtime; menu not verified");
        int rc=skyrim_runtime_main(3,args);
        ios_gameplay_end(rc);
        startup_stage(@"runtime-returned",[NSString stringWithFormat:@"exit=%d",rc]);
        fprintf(stderr,"runtime returned %d\n",rc);
        return rc;
    }
}
