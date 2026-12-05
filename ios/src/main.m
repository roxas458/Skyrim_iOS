#import <UIKit/UIKit.h>
#import <MetalKit/MetalKit.h>
#include "runtime_probe.h"
#include "runtime_validation.h"
#import <QuartzCore/CAMetalLayer.h>
#include "vulkan_probe.h"

@interface FoundationController : UIViewController <MTKViewDelegate>
@property(nonatomic, strong) id<MTLCommandQueue> queue;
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
        @"SKYRIM iOS | 0.3.0\nRuntime diagnostic — not the game\nARM64: %@ | Metal: %@\nPage: %zu bytes | 4 GiB VA: %@ | R/W: %@\nProbe error: %d\nHeap: %d | VA: %d | x87: %d | Threads: %d | Clock: %d\nRuntime: %@",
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
    [self.view addSubview:label];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [label.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [label.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [label.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:12],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-12]
    ]];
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
