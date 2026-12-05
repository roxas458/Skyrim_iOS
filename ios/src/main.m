#import <UIKit/UIKit.h>
#import <MetalKit/MetalKit.h>
#include "runtime_probe.h"
#include "runtime_validation.h"
#import <QuartzCore/CAMetalLayer.h>
#include "vulkan_probe.h"
#import "game_data.h"
#import "audio_session.h"
#import "touch_lab.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface FoundationController : UIViewController <MTKViewDelegate, UIDocumentPickerDelegate>
@property(nonatomic, strong) id<MTLCommandQueue> queue;
@property(nonatomic, strong) UILabel *dataStatus;
@property(nonatomic, strong) UIButton *importButton;
@property(nonatomic, strong) UIButton *audioButton;
@property(nonatomic, strong) UILabel *audioStatus;
@end

@implementation FoundationController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.queue = [device newCommandQueue];
    if (device && self.queue) {
        MTKView *surface = [[MTKView alloc] initWithFrame:CGRectZero device:device];
        surface.translatesAutoresizingMaskIntoConstraints = NO;
        surface.clearColor = MTLClearColorMake(0.035, 0.055, 0.08, 1.0);
        surface.delegate = self;
        surface.paused = YES;
        surface.enableSetNeedsDisplay = YES;
        [self.view addSubview:surface];
        [NSLayoutConstraint activateConstraints:@[
            [surface.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [surface.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
            [surface.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [surface.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
        ]];
        [surface setNeedsDisplay];
    }
    SkyrimIOSProbe probe = skyrim_ios_probe();
    SkyrimRuntimeValidation rt = skyrim_runtime_validate();
    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightMedium];
    label.text = [NSString stringWithFormat:
        @"SKYRIM iOS | 0.6.0\nRuntime diagnostic — not the game\nARM64: %@ | Metal: %@\nPage: %zu bytes | 4 GiB VA: %@ | R/W: %@\nProbe error: %d\nHeap: %d | VA: %d | x87: %d | Threads: %d | Clock: %d\nRuntime: %@",
        probe.arm64 ? @"YES" : @"NO", self.queue ? @"available" : @"unavailable",
        probe.page_size, probe.address_space_ok ? @"PASS" : @"FAIL",
        probe.read_write_ok ? @"PASS" : @"FAIL", probe.error_code,
        rt.heap, rt.virtual_alloc, rt.x87, rt.threads, rt.monotonic,
        rt.passed ? @"PASS" : @"FAIL"];
    // A separate layer for Vulkan. Never use the MTKView's live Metal layer.
    CAMetalLayer *vkLayer = [CAMetalLayer layer];
    vkLayer.device = device;
    vkLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    vkLayer.frame = CGRectMake(0, 0, 64, 64);
    vkLayer.drawableSize = CGSizeMake(64, 64);
    SkyrimVulkanProbe vk = skyrim_vulkan_probe((__bridge const void *)vkLayer);
    if (vk.compiled) {
        NSString *gpu = [NSString stringWithUTF8String:vk.gpu] ?: @"unknown";
        label.text = [label.text stringByAppendingFormat:
            @"\nVulkan: %@ | GPU: %@\nSurface: %d | Present queue: %d | Device: %d | Transfer: %d\nBC: %d | Geometry: %d | Depth clamp: %d | Error: %d",
            vk.instance ? @"available" : @"failed", gpu, vk.surface, vk.present_queue,
            vk.device, vk.transfer, vk.bc_texture, vk.geometry_shader, vk.depth_clamp, vk.error];
        NSLog(@"Vulkan portability enum=%d subset=%d imageFormatList=%d clip=%d cull=%d api=%u",
              vk.portability_enumeration, vk.portability_subset, vk.image_format_list,
              vk.shader_clip_distance, vk.shader_cull_distance, vk.api_version);
    } else {
        label.text = [label.text stringByAppendingString:@"\nMoltenVK: not linked (Metal-only build)"];
    }
    label.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    NSLog(@"%@", label.text);
    self.dataStatus = [[UILabel alloc] init];
    self.dataStatus.textColor = UIColor.whiteColor;
    self.dataStatus.textAlignment = NSTextAlignmentCenter;
    self.dataStatus.numberOfLines = 0;
    self.dataStatus.font = [UIFont systemFontOfSize:13];
    NSError *directoryError = nil;
    BOOL prepared = [SkyrimGameData prepareDirectories:&directoryError];
    self.dataStatus.text = prepared ? SkyrimGameData.status : directoryError.localizedDescription;
    self.importButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.importButton setTitle:@"Import Skyrim folder" forState:UIControlStateNormal];
    [self.importButton addTarget:self action:@selector(chooseFolder) forControlEvents:UIControlEventTouchUpInside];
    self.importButton.enabled = prepared;
    [[SkyrimAudioSession shared] startObserving];
    self.audioStatus = [[UILabel alloc] init];
    self.audioStatus.textColor = UIColor.whiteColor;
    self.audioStatus.textAlignment = NSTextAlignmentCenter;
    self.audioStatus.numberOfLines = 0;
    self.audioStatus.font = [UIFont systemFontOfSize:13];
    self.audioStatus.text = @"Audio: not tested";
    self.audioButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.audioButton setTitle:@"Test audio" forState:UIControlStateNormal];
    [self.audioButton addTarget:self action:@selector(testAudio) forControlEvents:UIControlEventTouchUpInside];
    UIButton *touchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [touchButton setTitle:@"Test touch & controllers" forState:UIControlStateNormal];
    [touchButton addTarget:self action:@selector(testTouch) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label,self.dataStatus,self.importButton,self.audioStatus,self.audioButton,touchButton]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll]; [scroll addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:8],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-8],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
}
- (void)testTouch {
    SkyrimTouchLab *lab = [SkyrimTouchLab new];
    lab.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:lab animated:YES completion:nil];
}
- (void)testAudio {
    self.audioButton.enabled = NO;
    self.audioStatus.text = @"Playing short diagnostic tone…";
    __weak typeof(self) weakSelf = self;
    [[SkyrimAudioSession shared] playDiagnostic:^(NSString *status) {
        weakSelf.audioStatus.text = status;
        weakSelf.audioButton.enabled = YES;
    }];
}
- (void)chooseFolder {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *source = urls.firstObject;
    if (!source) return;
    self.importButton.enabled = NO;
    self.dataStatus.text = @"Importing and checking local game data…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool {
            BOOL scoped = [source startAccessingSecurityScopedResource];
            __block NSError *copyError = nil;
            __block BOOL ok = NO;
            NSError *coordError = nil;
            NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
            [coordinator coordinateReadingItemAtURL:source options:0 error:&coordError byAccessor:^(NSURL *url) {
                NSError *localError = nil;
                ok = [SkyrimGameData importFolder:url error:&localError];
                copyError = localError;
            }];
            if (scoped) [source stopAccessingSecurityScopedResource];
            NSString *status = ok ? SkyrimGameData.status :
                [NSString stringWithFormat:@"Import failed: %@",(copyError ?: coordError).localizedDescription ?: @"unknown error"];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.dataStatus.text = status;
                self.importButton.enabled = YES;
            });
        }
    });
}
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    (void)view; (void)size;
}
- (void)drawInMTKView:(MTKView *)view {
    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!pass || !drawable) return;
    id<MTLCommandBuffer> buffer = [self.queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return;
    [encoder endEncoding];
    [buffer presentDrawable:drawable];
    [buffer commit];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application; (void)options;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[FoundationController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
