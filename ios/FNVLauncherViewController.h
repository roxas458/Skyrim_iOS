#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FNVLauncherGameState) {
    FNVLauncherGameStateReady        = 0,
    FNVLauncherGameStateMissingGame  = 1,
    FNVLauncherGameStateNeedsUnpack  = 2,
    FNVLauncherGameStateHashMismatch = 3,
};

// Inspects `gameRoot` for Data/Skyrim.esm and TESV.exe, checking for SteamStub DRM (`.bind`)
// and optionally comparing TESV.exe SHA-256 against `expectedExeSHA256`.
FNVLauncherGameState FNVLauncherInspectGameRoot(NSURL *gameRoot,
                                                NSString * _Nullable expectedExeSHA256,
                                                NSString * _Nullable * _Nullable outDetail);

// Generates a crisp nearest-neighbor QR code image with quiet zone padding for `content`.
UIImage * _Nullable FNVQRCodeImageForString(NSString *content, CGFloat dimension);

@interface FNVLauncherViewController : UIViewController

@property (nonatomic, readonly) FNVLauncherGameState gameState;
@property (nonatomic, readonly) UIButton *playButton;
@property (nonatomic, readonly) UIButton *graphicsButton;
@property (nonatomic, readonly) UIButton *modsButton;
@property (nonatomic, readonly) UIImageView *qrImageView;

- (instancetype)initWithGameRoot:(NSURL *)gameRoot
               expectedExeSHA256:(NSString * _Nullable)expectedSHA256
                 prepareCallback:(void (^ _Nullable)(NSURL *gameRoot))prepareCallback
                    playCallback:(void (^)(void))playCallback;

// Recheck asynchronously. The ready menu stays unavailable until inspection completes.
- (void)refreshGameState;

@end

NS_ASSUME_NONNULL_END
