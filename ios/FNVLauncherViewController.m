#import "FNVLauncherViewController.h"
#import "FNVLauncherInfoViewController.h"
#import "FNVSaveManagerViewController.h"
#import "FNVSettings.h"
#import "FNVSettingsViewController.h"
#import "FNVGameGraphics.h"
#import "FNVSteamClient.h"
#import "FNVSteamDownloader.h"
#import "FNVSteamStubUnpacker.h"
#import "FNVSteamAuthStore.h"
#import "FNVSteamCloud.h"
#import "FNVShaderPrewarm.h"
#import "FNVModManager.h"
#import "FNVModOrganizerViewController.h"
#import <CommonCrypto/CommonDigest.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#include "astc_cache.h"
#include <errno.h>

static NSString *FNVComputeFileSHA256(NSURL *url) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    if (!stream) return nil;
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    [stream open];
    uint8_t buffer[16384];
    NSInteger n = 0;
    while ((n = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        CC_SHA256_Update(&hash, buffer, (CC_LONG)n);
    }
    [stream close];
    if (n < 0) return nil;
    uint8_t bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(bytes, &hash);
    NSMutableString *result = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (size_t i = 0; i < sizeof(bytes); ++i) {
        [result appendFormat:@"%02x", bytes[i]];
    }
    return result;
}

FNVLauncherGameState FNVLauncherInspectGameRoot(NSURL *gameRoot,
                                                NSString *expectedExeSHA256,
                                                NSString * __autoreleasing *outDetail) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *esmURL = [gameRoot URLByAppendingPathComponent:@"Data/Skyrim.esm"];
    NSURL *exeURL = [gameRoot URLByAppendingPathComponent:@"TESV.exe"];
    NSDictionary *esm = [fm attributesOfItemAtPath:esmURL.path error:NULL];
    NSDictionary *exe = [fm attributesOfItemAtPath:exeURL.path error:NULL];
    BOOL hasESM = [esm.fileType isEqualToString:NSFileTypeRegular] && esm.fileSize > 0 &&
                  [fm isReadableFileAtPath:esmURL.path];
    BOOL hasExe = [exe.fileType isEqualToString:NSFileTypeRegular] && exe.fileSize > 0 &&
                  [fm isReadableFileAtPath:exeURL.path];
    if (!hasESM || !hasExe) {
        if (outDetail) {
            *outDetail = @"Skyrim game files were not found in Documents/Skyrim.";
        }
        return FNVLauncherGameStateMissingGame;
    }

    if (fnv_steamstub_has_bind_section(exeURL.fileSystemRepresentation)) {
        if (outDetail) {
            *outDetail = @"TESV.exe has SteamStub protection that needs to be unpacked.";
        }
        return FNVLauncherGameStateNeedsUnpack;
    }

    if (expectedExeSHA256.length > 0) {
        NSString *actual = FNVComputeFileSHA256(exeURL);
        if (![actual isEqualToString:[expectedExeSHA256 lowercaseString]]) {
            if (outDetail) {
                *outDetail = @"TESV.exe does not match the executable version this build expects.";
            }
            return FNVLauncherGameStateHashMismatch;
        }
    }

    if (outDetail) {
        *outDetail = @"Ready to launch.";
    }
    return FNVLauncherGameStateReady;
}

UIImage *FNVQRCodeImageForString(NSString *content, CGFloat dimension) {
    if (!content.length || dimension <= 0) return nil;
    NSData *data = [content dataUsingEncoding:NSUTF8StringEncoding];
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    if (!filter) return nil;
    [filter setValue:data forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *ciImage = filter.outputImage;
    if (!ciImage) return nil;

    CIContext *ctx = [CIContext contextWithOptions:nil];
    CGImageRef cgImg = ctx ? [ctx createCGImage:ciImage fromRect:ciImage.extent] : NULL;
    if (!cgImg) {
        CIContext *sw = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @YES}];
        cgImg = [sw createCGImage:ciImage fromRect:ciImage.extent];
    }
    if (!cgImg) return nil;

    size_t scale = 2;
    size_t px = (size_t)ceil(dimension) * scale;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(NULL, px, px, 8, px * 4, cs,
                                           kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!c) {
        CGImageRelease(cgImg);
        return nil;
    }
    CGContextSetRGBFillColor(c, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(c, CGRectMake(0, 0, (CGFloat)px, (CGFloat)px));
    CGContextSetInterpolationQuality(c, kCGInterpolationNone);
    CGFloat pad = MAX(8.0 * scale, floor((CGFloat)px * 0.06));
    CGRect dst = CGRectMake(pad, pad, (CGFloat)px - 2 * pad, (CGFloat)px - 2 * pad);
    CGContextDrawImage(c, dst, cgImg);
    CGImageRef finalCG = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    CGImageRelease(cgImg);
    if (!finalCG) return nil;
    UIImage *result = [UIImage imageWithCGImage:finalCG scale:(CGFloat)scale orientation:UIImageOrientationUp];
    CGImageRelease(finalCG);
    return result;
}

#pragma mark - Scrim Gradient View

@interface FNVLauncherGradientView : UIView
@property (nonatomic, readonly) CAGradientLayer *gradientLayer;
@end

@implementation FNVLauncherGradientView
+ (Class)layerClass { return CAGradientLayer.class; }
- (CAGradientLayer *)gradientLayer { return (CAGradientLayer *)self.layer; }
@end

#pragma mark - Launcher View Controller

typedef NS_ENUM(NSInteger, FNVSteamPanelPhase) {
    FNVSteamPanelQR = 0,
    FNVSteamPanelCredentials,
    FNVSteamPanelGuard,
    FNVSteamPanelVerifying,
    FNVSteamPanelNotOwned,
    FNVSteamPanelDownloading,
    FNVSteamPanelError,
};

@interface FNVLauncherViewController () <UITextFieldDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSURL *gameRoot;
@property (nonatomic, copy, nullable) NSString *expectedExeSHA256;
@property (nonatomic, copy, nullable) void (^prepareCallback)(NSURL *gameRoot);
@property (nonatomic, copy) void (^playCallback)(void);
@property (nonatomic, readwrite) FNVLauncherGameState gameState;

@property (nonatomic, strong) UIImageView *bgImageView;
@property (nonatomic, strong) FNVLauncherGradientView *bgFallbackGradient;
@property (nonatomic, strong) FNVLauncherGradientView *scrimView;

// Left menu column
@property (nonatomic, strong) UIStackView *menuStack;
@property (nonatomic, strong) UIScrollView *readyMenuScroll;
@property (nonatomic, strong) UILabel *editionLabel;
@property (nonatomic, strong) UIButton *supportButton;
@property (nonatomic, strong) UIButton *filesButton;
@property (nonatomic, strong) UIButton *savesButton;
@property (nonatomic, strong) UIButton *performanceButton;
@property (nonatomic, strong) UIButton *aboutButton;
@property (nonatomic, strong) UIScrollView *installationScroll;
@property (nonatomic) BOOL checkingFiles;
@property (nonatomic) NSUInteger inspectionID;
@property (nonatomic) NSUInteger authID;
@property (nonatomic, strong, readwrite) UIButton *playButton;
@property (nonatomic, strong, readwrite) UIButton *graphicsButton;
@property (nonatomic, strong, readwrite) UIButton *modsButton;
@property (nonatomic, strong) UILabel *footerSummaryLabel;

// Special non-ready left views
@property (nonatomic, strong) UILabel *guideLabel;
@property (nonatomic, strong) UIButton *recheckButton;
@property (nonatomic, strong) UIButton *forceSteamButton;
@property (nonatomic, strong) UIView *unpackCard;
@property (nonatomic, strong) UILabel *unpackLabel;
@property (nonatomic, strong) UIActivityIndicatorView *unpackSpinner;
@property (nonatomic, strong) UIButton *retryUnpackButton;

// ASTC one-time texture optimization card
@property (nonatomic, strong) UIView *astcCard;
@property (nonatomic, strong) UILabel *astcTitleLabel;
@property (nonatomic, strong) UILabel *astcStatusLabel;
@property (nonatomic, strong) UIProgressView *astcProgressView;
@property (nonatomic, strong) UILabel *astcDetailLabel;
@property (nonatomic, strong) UIButton *astcSkipButton;
@property (nonatomic) BOOL astcBuilding;
@property (nonatomic) BOOL astcSkipped;
@property (nonatomic) BOOL shaderBuilding;
@property (nonatomic) BOOL shaderSkipped;

// Right Steam setup / download card
@property (nonatomic, strong) UIVisualEffectView *steamCard;
@property (nonatomic, strong) UIScrollView *steamCardScrollView;
@property (nonatomic, strong) NSLayoutConstraint *steamCardCenterYConstraint;
@property (nonatomic, strong) NSLayoutConstraint *steamCardBottomConstraint;
@property (nonatomic, weak) UITextField *activeTextField;
@property (nonatomic) CGFloat currentKeyboardHeight;
@property (nonatomic, strong) UILabel *steamCardTitle;
@property (nonatomic, strong) UISegmentedControl *authModeSegment;
@property (nonatomic, strong, readwrite) UIImageView *qrImageView;
@property (nonatomic, strong) UIView *qrFrameView;
@property (nonatomic, strong) UITextField *usernameField;
@property (nonatomic, strong) UITextField *passwordField;
@property (nonatomic, strong) UIButton *passwordSignInButton;
@property (nonatomic, strong) UILabel *securityNoteLabel;
@property (nonatomic, strong) UITextField *guardCodeField;
@property (nonatomic, strong) UIButton *verifyGuardButton;
@property (nonatomic, strong) UIButton *backToLoginButton;
@property (nonatomic, strong) UILabel *steamStatusLabel;
@property (nonatomic, strong) UIActivityIndicatorView *steamSpinner;
@property (nonatomic, strong) UIProgressView *downloadProgressView;
@property (nonatomic, strong) UILabel *downloadDetailLabel;
@property (nonatomic, strong) UIButton *refreshQRButton;
@property (nonatomic, strong) UIButton *tryAnotherAccountButton;
@property (nonatomic, strong) UIButton *retryDownloadButton;
@property (nonatomic, strong) UIButton *cancelDownloadButton;
@property (nonatomic, strong) UIButton *cancelCloudAuthButton;

// Steam runtime state
@property (nonatomic, strong, nullable) FNVSteamClient *steamClient;
@property (nonatomic, strong, nullable) FNVSteamDownloader *downloader;
@property (nonatomic, strong, nullable) FNVSteamQRSession *qrSession;
@property (nonatomic, strong, nullable) FNVSteamCredentialSession *credSession;
@property (nonatomic) FNVSteamGuardType activeCodeGuardType;
@property (nonatomic) BOOL credCanPushApprove;
@property (nonatomic) BOOL credCanEnterCode;
@property (nonatomic, strong, nullable) FNVSteamAuthResult *lastAuth;
@property (nonatomic, strong, nullable) FNVSteamOwnershipResult *lastOwnership;
@property (nonatomic, strong, nullable) NSTimer *qrPollTimer;
@property (nonatomic) BOOL qrPollInFlight;
@property (nonatomic) BOOL steamSetupActive;
@property (nonatomic) BOOL steamCloudAuthOnly;
@property (nonatomic) BOOL unpackingInFlight;
@property (nonatomic) FNVSteamPanelPhase steamPanelPhase;
@property (nonatomic, copy, nullable) NSString *stateDetailMessage;
@end

@implementation FNVLauncherViewController {
    volatile int _astcCancelFlag;
    volatile int _shaderCancelFlag;
}

typedef struct {
    __weak FNVLauncherViewController *vc;
} FNVAstcProgressBox;

static BOOL FNVDeviceNeedsASTCTextureCache(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return NO;
    BOOL noBC = !dev.supportsBCTextureCompression || getenv("FNV_FORCE_ASTC") != NULL;
    return noBC && [dev supportsFamily:MTLGPUFamilyApple2];
}

static void FNVLauncherAstcProgress(uint32_t done, uint32_t total, const char *name, void *ctx) {
    FNVAstcProgressBox *box = (FNVAstcProgressBox *)ctx;
    __weak FNVLauncherViewController *weakVC = box->vc;
    NSString *item = name ? [NSString stringWithUTF8String:name] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        FNVLauncherViewController *vc = weakVC;
        if (!vc || !vc.astcBuilding || vc.astcSkipped) return;
        float frac = total > 0 ? (float)done / (float)total : 0.0f;
        vc.astcProgressView.progress = MIN(1.0f, MAX(0.0f, frac));
        vc.astcStatusLabel.text = [NSString stringWithFormat:@"Optimizing textures for this device (%u / %u)...", done, total];
        vc.astcDetailLabel.text = item;
    });
}

- (instancetype)initWithGameRoot:(NSURL *)gameRoot
               expectedExeSHA256:(NSString *)expectedSHA256
                 prepareCallback:(void (^)(NSURL *))prepareCallback
                    playCallback:(void (^)(void))playCallback {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _gameRoot = [gameRoot copy];
        _expectedExeSHA256 = [expectedSHA256 copy];
        _prepareCallback = [prepareCallback copy];
        _playCallback = [playCallback copy];
        _gameState = FNVLauncherGameStateMissingGame; // inspected once in viewDidLoad
    }
    return self;
}

- (void)dealloc {
    __atomic_store_n(&_astcCancelFlag, 1, __ATOMIC_RELAXED);
    __atomic_store_n(&_shaderCancelFlag, 1, __ATOMIC_RELAXED);
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self stopQRPolling];
    [_downloader cancel];
    [_steamClient disconnect];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (UIImage *)loadBackgroundImage {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"LauncherBackground" withExtension:@"jpg"];
    if (url) {
        UIImage *img = [UIImage imageWithContentsOfFile:url.path];
        if (img) return img;
    }
    // Helpful fallback when running host layout tests outside the packaged app bundle
    NSArray<NSString *> *relPaths = @[
        @"ios/Assets/LauncherBackground.jpg",
        @"Assets/LauncherBackground.jpg",
    ];
    for (NSString *rel in relPaths) {
        if ([NSFileManager.defaultManager fileExistsAtPath:rel]) {
            UIImage *img = [UIImage imageWithContentsOfFile:rel];
            if (img) return img;
        }
    }
    return nil;
}

- (BOOL)isCompactPhone {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
}

- (UIButton *)makeGoldPrimaryButtonWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    BOOL compactPhone = [self isCompactPhone];
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = title;
    if (symbol.length) cfg.image = [UIImage systemImageNamed:symbol];
    cfg.imagePadding = 10;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    cfg.baseBackgroundColor = [UIColor colorWithRed:0.83 green:0.62 blue:0.30 alpha:1.0];
    cfg.baseForegroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:1.0];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(compactPhone ? 10 : 14, 18, compactPhone ? 10 : 14, 18);
    cfg.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:(compactPhone ? 16 : 18) weight:UIFontWeightBold];
        return d;
    };
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    NSLayoutConstraint *height = [btn.heightAnchor constraintGreaterThanOrEqualToConstant:(compactPhone ? 44 : 52)];
    height.priority = UILayoutPriorityRequired - 1; // hidden stack rows collapse to zero
    height.active = YES;
    return btn;
}

- (UIButton *)makeGlassButtonWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    BOOL compactPhone = [self isCompactPhone];
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = title;
    if (symbol.length) cfg.image = [UIImage systemImageNamed:symbol];
    cfg.imagePadding = 10;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    cfg.baseBackgroundColor = [[UIColor colorWithRed:0.12 green:0.15 blue:0.20 alpha:1.0] colorWithAlphaComponent:0.78];
    cfg.baseForegroundColor = [UIColor colorWithWhite:0.96 alpha:1.0];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(compactPhone ? 10 : 12, 16, compactPhone ? 10 : 12, 16);
    cfg.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:(compactPhone ? 15 : 16) weight:UIFontWeightSemibold];
        return d;
    };
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    btn.layer.cornerRadius = 12;
    btn.layer.borderWidth = 1.0;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    NSLayoutConstraint *height = [btn.heightAnchor constraintGreaterThanOrEqualToConstant:(compactPhone ? 44 : 46)];
    height.priority = UILayoutPriorityRequired - 1;
    height.active = YES;
    return btn;
}

// The ready screen is intentionally different from installation forms: a
// classic right-aligned text menu over the landscape, not a row of cards.
- (UIButton *)makeLauncherMenuButton:(NSString *)title primary:(BOOL)primary action:(SEL)action {
    BOOL compact=[self isCompactPhone];
    UIButtonConfiguration *cfg=[UIButtonConfiguration plainButtonConfiguration];
    cfg.title=title;
    cfg.baseForegroundColor=[UIColor colorWithWhite:primary?1:0.90 alpha:1];
    cfg.contentInsets=NSDirectionalEdgeInsetsMake(8,12,8,12);
    cfg.titleTextAttributesTransformer=^NSDictionary *(NSDictionary *attrs){
        NSMutableDictionary *d=[attrs mutableCopy];
        UIFontDescriptor *descriptor=[[UIFont systemFontOfSize:primary?(compact?27:34):(compact?19:24)
            weight:primary?UIFontWeightSemibold:UIFontWeightMedium].fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitCondensed];
        d[NSFontAttributeName]=descriptor?[UIFont fontWithDescriptor:descriptor size:0]:
            [UIFont systemFontOfSize:primary?26:20 weight:UIFontWeightMedium];
        d[NSKernAttributeName]=@(primary?1.8:0.6);
        return d;
    };
    UIButton *button=[UIButton buttonWithConfiguration:cfg primaryAction:nil];
    button.contentHorizontalAlignment=UIControlContentHorizontalAlignmentRight;
    button.accessibilityLabel=title;
    button.configurationUpdateHandler=^(UIButton *b){
        UIButtonConfiguration *c=b.configuration;
        c.baseForegroundColor=[UIColor colorWithWhite:b.highlighted?1:(primary?1:0.90) alpha:b.enabled?1:0.45];
        UIBackgroundConfiguration *background=[UIBackgroundConfiguration clearConfiguration];
        background.cornerRadius=4;
        background.backgroundColor=[UIColor colorWithWhite:1 alpha:b.highlighted?0.17:primary?0.055:0];
        background.strokeWidth=primary?1:0;
        background.strokeColor=[UIColor colorWithWhite:0.9 alpha:0.42];
        c.background=background;b.configuration=c;
    };
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:primary?(compact?50:60):44].active=YES;
    return button;
}

- (UIToolbar *)makeKeyboardAccessoryToolbar {
    UIToolbar *toolbar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    toolbar.barStyle = UIBarStyleBlack;
    toolbar.translucent = YES;
    toolbar.tintColor = [UIColor colorWithRed:0.85 green:0.67 blue:0.38 alpha:1.0];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                          target:nil
                                                                          action:nil];
    UIBarButtonItem *hideItem = [[UIBarButtonItem alloc] initWithTitle:@"Hide Keyboard"
                                                                 style:UIBarButtonItemStyleDone
                                                                target:self
                                                                action:@selector(dismissKeyboardTapped)];
    toolbar.items = @[flex, hideItem];
    return toolbar;
}

- (UITextField *)makeGlassTextFieldWithPlaceholder:(NSString *)placeholder secure:(BOOL)secure {
    BOOL compactPhone = [self isCompactPhone];
    UITextField *tf = [UITextField new];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.delegate = self;
    tf.secureTextEntry = secure;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.spellCheckingType = UITextSpellCheckingTypeNo;
    tf.smartQuotesType = UITextSmartQuotesTypeNo;
    tf.smartDashesType = UITextSmartDashesTypeNo;
    tf.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    tf.clearButtonMode = secure ? UITextFieldViewModeNever : UITextFieldViewModeWhileEditing;
    tf.textColor = UIColor.whiteColor;
    tf.tintColor = [UIColor colorWithRed:0.85 green:0.67 blue:0.38 alpha:1.0];
    tf.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    tf.layer.cornerRadius = 10;
    tf.layer.borderWidth = 1.0;
    tf.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:placeholder
                                                                attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.65 alpha:1.0]}];
    UIView *padL = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    UIView *padR = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    tf.leftView = padL;
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.rightView = padR;
    tf.rightViewMode = UITextFieldViewModeAlways;
    tf.inputAccessoryView = [self makeKeyboardAccessoryToolbar];
    [tf setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [tf.heightAnchor constraintEqualToConstant:(compactPhone ? 38 : 42)].active = YES;
    return tf;
}

- (void)clearSensitiveInputs {
    self.passwordField.text = @"";
    self.guardCodeField.text = @"";
    [self.view endEditing:YES];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.07 blue:0.11 alpha:1.0];

    [self setupBackgroundViews];
    [self setupForegroundLayout];
    [self refreshGameState];

    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboardTapped)];
    dismissTap.cancelsTouchesInView = NO;
    dismissTap.delegate = self;
    [self.view addGestureRecognizer:dismissTap];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleWillEnterForeground)
               name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(handleWillResignActive)
               name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(handleKeyboardWillChangeFrame:)
               name:UIKeyboardWillChangeFrameNotification object:nil];
    [nc addObserver:self selector:@selector(handleKeyboardWillHide:)
               name:UIKeyboardWillHideNotification object:nil];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    if (self.steamCardBottomConstraint && self.currentKeyboardHeight <= 0.0) {
        CGFloat pad = [self isCompactPhone] ? 10.0 : 16.0;
        self.steamCardBottomConstraint.constant = -(self.view.safeAreaInsets.bottom + pad);
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    (void)gestureRecognizer;
    for (UIView *v = touch.view; v != nil; v = v.superview) {
        if ([v isKindOfClass:[UIControl class]]) return NO;
    }
    return YES;
}

- (void)dismissKeyboardTapped {
    [self.view endEditing:YES];
}

- (void)handleWillResignActive {
    // Wipe in-progress password/2FA fields when app switches away (preserving QR / push confirmation polling).
    self.passwordField.text = @"";
    self.guardCodeField.text = @"";
}

- (void)scrollActiveFieldIntoViewAnimated:(BOOL)animated {
    UITextField *field = self.activeTextField;
    if (!field || field.hidden || !self.steamCardScrollView) return;
    [self.steamCardScrollView layoutIfNeeded];
    CGRect target = [field convertRect:field.bounds toView:self.steamCardScrollView];
    if (field == self.usernameField && !self.passwordField.hidden) {
        CGRect nextRect = [self.passwordField convertRect:self.passwordField.bounds toView:self.steamCardScrollView];
        target = CGRectUnion(target, nextRect);
    } else if (field == self.passwordField && !self.passwordSignInButton.hidden) {
        CGRect btnRect = [self.passwordSignInButton convertRect:self.passwordSignInButton.bounds toView:self.steamCardScrollView];
        target = CGRectUnion(target, btnRect);
    } else if (field == self.guardCodeField && !self.verifyGuardButton.hidden) {
        CGRect btnRect = [self.verifyGuardButton convertRect:self.verifyGuardButton.bounds toView:self.steamCardScrollView];
        target = CGRectUnion(target, btnRect);
    }
    target = CGRectInset(target, 0, -10.0);
    [self.steamCardScrollView scrollRectToVisible:target animated:animated];
}

- (void)handleKeyboardWillChangeFrame:(NSNotification *)note {
    if (!self.steamCardBottomConstraint || !self.steamCardCenterYConstraint || self.steamCard.hidden) return;
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect local;
    if (self.view.window) {
        CGRect inWindow = [self.view.window convertRect:endFrame fromWindow:nil];
        local = [self.view convertRect:inWindow fromView:self.view.window];
    } else {
        local = endFrame;
    }
    CGFloat kbHeight = CGRectIntersectsRect(self.view.bounds, local)
        ? MAX(0.0, CGRectGetHeight(self.view.bounds) - CGRectGetMinY(local))
        : 0.0;
    self.currentKeyboardHeight = kbHeight;
    if (kbHeight > 0.0) {
        self.steamCardBottomConstraint.constant = -(kbHeight + 8.0);
        self.steamCardCenterYConstraint.constant = -(kbHeight * 0.5);
    } else {
        CGFloat pad = [self isCompactPhone] ? 10.0 : 16.0;
        self.steamCardBottomConstraint.constant = -(self.view.safeAreaInsets.bottom + pad);
        self.steamCardCenterYConstraint.constant = 0.0;
    }
    [self.view setNeedsLayout];
    NSTimeInterval dur = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (dur > 0.0) {
        [UIView animateWithDuration:dur animations:^{
            [self.view layoutIfNeeded];
            [self scrollActiveFieldIntoViewAnimated:NO];
        }];
    } else {
        [self.view layoutIfNeeded];
        [self scrollActiveFieldIntoViewAnimated:NO];
    }
}

- (void)handleKeyboardWillHide:(NSNotification *)note {
    if (!self.steamCardBottomConstraint || !self.steamCardCenterYConstraint) return;
    self.currentKeyboardHeight = 0.0;
    CGFloat pad = [self isCompactPhone] ? 10.0 : 16.0;
    self.steamCardBottomConstraint.constant = -(self.view.safeAreaInsets.bottom + pad);
    self.steamCardCenterYConstraint.constant = 0.0;
    [self.view setNeedsLayout];
    NSTimeInterval dur = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (dur > 0.0) {
        [UIView animateWithDuration:dur animations:^{
            [self.view layoutIfNeeded];
        }];
    } else {
        [self.view layoutIfNeeded];
    }
}

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    self.activeTextField = textField;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self scrollActiveFieldIntoViewAnimated:YES];
    });
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (self.activeTextField == textField) {
        self.activeTextField = nil;
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.usernameField) {
        [self.passwordField becomeFirstResponder];
    } else if (textField == self.passwordField) {
        [self passwordSignInTapped];
    } else if (textField == self.guardCodeField) {
        [self verifyGuardTapped];
    }
    return YES;
}

- (void)handleWillEnterForeground {
    if (self.downloader || self.unpackingInFlight || self.checkingFiles ||
        self.gameState == FNVLauncherGameStateReady || self.steamCloudAuthOnly) return;
    // Keep an active login intact if the installation has not changed.
    [self inspectFolderIfChanged:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController || self.isBeingDismissed) {
        __atomic_store_n(&_astcCancelFlag, 1, __ATOMIC_RELAXED);
        __atomic_store_n(&_shaderCancelFlag, 1, __ATOMIC_RELAXED);
        UIApplication.sharedApplication.idleTimerDisabled = NO;
        [self clearSensitiveInputs];
        [self stopQRPolling];
        [self.downloader cancel];
        [self.steamClient disconnect];
    }
}

- (void)setupBackgroundViews {
    self.bgFallbackGradient = [[FNVLauncherGradientView alloc] initWithFrame:self.view.bounds];
    self.bgFallbackGradient.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.bgFallbackGradient.gradientLayer.colors = @[
        (id)[UIColor colorWithRed:0.07 green:0.11 blue:0.18 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.10 green:0.18 blue:0.24 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.05 green:0.07 blue:0.11 alpha:1.0].CGColor,
    ];
    self.bgFallbackGradient.gradientLayer.startPoint = CGPointMake(0, 0);
    self.bgFallbackGradient.gradientLayer.endPoint = CGPointMake(1, 1);
    [self.view addSubview:self.bgFallbackGradient];

    self.bgImageView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.bgImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.bgImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.bgImageView.clipsToBounds = YES;
    self.bgImageView.image = [self loadBackgroundImage];
    [self.view addSubview:self.bgImageView];

    self.scrimView = [[FNVLauncherGradientView alloc] initWithFrame:self.view.bounds];
    self.scrimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.scrimView.gradientLayer.colors = @[
        (id)[UIColor colorWithRed:0.025 green:0.04 blue:0.055 alpha:0.32].CGColor,
        (id)[UIColor colorWithRed:0.025 green:0.04 blue:0.055 alpha:0.08].CGColor,
        (id)[UIColor colorWithRed:0.025 green:0.04 blue:0.055 alpha:0.84].CGColor,
    ];
    self.scrimView.gradientLayer.locations = @[@0.0, @0.52, @1.0];
    self.scrimView.gradientLayer.startPoint = CGPointMake(0.0, 0.5);
    self.scrimView.gradientLayer.endPoint = CGPointMake(1.0, 0.5);
    [self.view addSubview:self.scrimView];
}

- (void)setupForegroundLayout {
    BOOL compactPhone = [self isCompactPhone];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

    // Separate scroll areas keep installation and optimization actions reachable
    // above the safe area on short phones, independent of the Steam keyboard.
    UIScrollView *leftScroll = [UIScrollView new];
    self.installationScroll = leftScroll;
    leftScroll.translatesAutoresizingMaskIntoConstraints = NO;
    leftScroll.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    leftScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:leftScroll];
    UIStackView *leftCol = [[UIStackView alloc] init];
    leftCol.axis = UILayoutConstraintAxisVertical;
    leftCol.spacing = compactPhone ? 10 : 14;
    leftCol.alignment = UIStackViewAlignmentFill;
    leftCol.translatesAutoresizingMaskIntoConstraints = NO;
    [leftScroll addSubview:leftCol];

    UILabel *kicker = [UILabel new];
    kicker.text = @"NATIVE iOS EDITION";
    kicker.font = [UIFont systemFontOfSize:(compactPhone ? 11.5 : 13) weight:UIFontWeightSemibold];
    kicker.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:kicker.text];
    [attr addAttribute:NSKernAttributeName value:@(3.2) range:NSMakeRange(0, kicker.text.length)];
    kicker.attributedText = attr;

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = @"SKYRIM";
    CGFloat titleFontSize = compactPhone ? 36 : 52;
    UIFont *serif = [UIFont fontWithName:@"Georgia-Bold" size:titleFontSize];
    titleLabel.font = serif ?: [UIFont systemFontOfSize:titleFontSize weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.whiteColor;
    titleLabel.layer.shadowColor=UIColor.blackColor.CGColor;
    titleLabel.layer.shadowOpacity=0.85;titleLabel.layer.shadowRadius=5;titleLabel.layer.shadowOffset=CGSizeMake(0,2);
    titleLabel.adjustsFontSizeToFitWidth = YES;

    UIView *divider = [UIView new];
    divider.backgroundColor = [UIColor colorWithWhite:0.88 alpha:0.55];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [divider.heightAnchor constraintEqualToConstant:1.5].active = YES;

    [leftCol addArrangedSubview:kicker];
    [leftCol setCustomSpacing:2 afterView:kicker];
    [leftCol addArrangedSubview:titleLabel];
    [leftCol setCustomSpacing:(compactPhone ? 6 : 10) afterView:titleLabel];
    [leftCol addArrangedSubview:divider];
    [leftCol setCustomSpacing:(compactPhone ? 10 : 18) afterView:divider];

    // Ready state menu stack
    self.playButton = [self makeLauncherMenuButton:@"Play" primary:YES action:@selector(playTapped)];
    self.graphicsButton = [self makeLauncherMenuButton:@"Settings" primary:NO action:@selector(graphicsTapped)];
    self.filesButton = [self makeLauncherMenuButton:@"Game Files" primary:NO action:@selector(filesTapped)];
    self.savesButton = [self makeLauncherMenuButton:@"Save Manager" primary:NO action:@selector(savesTapped)];
    self.performanceButton = [self makeLauncherMenuButton:@"Performance" primary:NO action:@selector(performanceTapped)];
    self.aboutButton = [self makeLauncherMenuButton:@"About" primary:NO action:@selector(aboutTapped)];
    self.modsButton = [self makeLauncherMenuButton:@"Mod Manager" primary:NO action:@selector(modsTapped)];
    self.supportButton = [self makeLauncherMenuButton:@"Support" primary:NO action:@selector(supportTapped)];
    self.editionLabel=[UILabel new];
    self.editionLabel.font=[UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.editionLabel.textColor=[UIColor colorWithWhite:0.88 alpha:1];
    self.editionLabel.numberOfLines=0;
    NSString *version=[NSBundle.mainBundle objectForInfoDictionaryKey:@"FNVDevelopmentVersion"] ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0.4.0.1";
    self.editionLabel.text=[NSString stringWithFormat:@"Native iOS edition · %@\n%@",version,UIDevice.currentDevice.systemVersion.length?[NSString stringWithFormat:@"iOS %@",UIDevice.currentDevice.systemVersion]:@"Apple device"];
    [leftCol addArrangedSubview:self.editionLabel];

    self.footerSummaryLabel = [UILabel new];
    self.footerSummaryLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    self.footerSummaryLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.footerSummaryLabel.numberOfLines = 0;
    self.footerSummaryLabel.textAlignment=NSTextAlignmentRight;

    self.menuStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.playButton, self.graphicsButton, self.filesButton, self.savesButton,
        self.modsButton, self.performanceButton, self.supportButton, self.aboutButton, self.footerSummaryLabel
    ]];
    self.menuStack.axis = UILayoutConstraintAxisVertical;
    self.menuStack.spacing=compactPhone?2:6;
    [self.menuStack setCustomSpacing:12 afterView:self.aboutButton];
    // Independent scroll container prevents a tall menu or large text from
    // pushing the Play action outside the landscape safe area.
    self.readyMenuScroll=[UIScrollView new];
    self.readyMenuScroll.translatesAutoresizingMaskIntoConstraints=NO;
    self.readyMenuScroll.showsVerticalScrollIndicator=YES;
    self.readyMenuScroll.indicatorStyle=UIScrollViewIndicatorStyleWhite;
    self.readyMenuScroll.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;
    self.menuStack.translatesAutoresizingMaskIntoConstraints=NO;
    [self.readyMenuScroll addSubview:self.menuStack];
    [self.view addSubview:self.readyMenuScroll];
    NSLayoutConstraint *menuWidth=[self.readyMenuScroll.widthAnchor constraintEqualToAnchor:safe.widthAnchor multiplier:0.42];
    menuWidth.priority=UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *menuHeight=[self.readyMenuScroll.heightAnchor constraintEqualToAnchor:self.readyMenuScroll.contentLayoutGuide.heightAnchor];
    menuHeight.priority=UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *menuCenter=[self.readyMenuScroll.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor];
    menuCenter.priority=UILayoutPriorityDefaultLow;
    [NSLayoutConstraint activateConstraints:@[
        [self.readyMenuScroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-(compactPhone?12:30)],
        [self.readyMenuScroll.leadingAnchor constraintGreaterThanOrEqualToAnchor:leftScroll.trailingAnchor constant:12],
        [self.readyMenuScroll.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:8],
        [self.readyMenuScroll.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-8],
        [self.readyMenuScroll.widthAnchor constraintLessThanOrEqualToConstant:340],
        menuWidth,menuHeight,menuCenter,
        [self.menuStack.topAnchor constraintEqualToAnchor:self.readyMenuScroll.contentLayoutGuide.topAnchor],
        [self.menuStack.bottomAnchor constraintEqualToAnchor:self.readyMenuScroll.contentLayoutGuide.bottomAnchor],
        [self.menuStack.leadingAnchor constraintEqualToAnchor:self.readyMenuScroll.contentLayoutGuide.leadingAnchor],
        [self.menuStack.trailingAnchor constraintEqualToAnchor:self.readyMenuScroll.contentLayoutGuide.trailingAnchor],
        [self.menuStack.widthAnchor constraintEqualToAnchor:self.readyMenuScroll.frameLayoutGuide.widthAnchor],
    ]];

    // Missing / mismatch guide & actions
    self.guideLabel = [UILabel new];
    self.guideLabel.font = [UIFont systemFontOfSize:(compactPhone ? 12.0 : 13.5) weight:UIFontWeightRegular];
    self.guideLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.guideLabel.numberOfLines = 0;
    [self.guideLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [leftCol addArrangedSubview:self.guideLabel];

    self.recheckButton = [self makeGlassButtonWithTitle:@"Recheck Folder" symbol:@"arrow.clockwise" action:@selector(recheckTapped)];
    [leftCol addArrangedSubview:self.recheckButton];

    self.forceSteamButton = [self makeGoldPrimaryButtonWithTitle:@"Download from Steam" symbol:@"icloud.and.arrow.down" action:@selector(forceSteamSetupTapped)];
    [leftCol addArrangedSubview:self.forceSteamButton];

    // Unpack status view
    self.unpackCard = [UIView new];
    self.unpackCard.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    self.unpackCard.layer.cornerRadius = 12;
    self.unpackSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.unpackSpinner.color = UIColor.whiteColor;
    self.unpackLabel = [UILabel new];
    self.unpackLabel.text = @"Preparing TESV.exe...";
    self.unpackLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.unpackLabel.textColor = UIColor.whiteColor;
    self.unpackLabel.numberOfLines = 0;
    self.retryUnpackButton = [self makeGlassButtonWithTitle:@"Retry Unpack" symbol:@"arrow.clockwise" action:@selector(retryUnpackTapped)];

    UIStackView *unpackRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.unpackSpinner, self.unpackLabel]];
    unpackRow.axis = UILayoutConstraintAxisHorizontal;
    unpackRow.spacing = 10;
    unpackRow.alignment = UIStackViewAlignmentCenter;
    unpackRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.unpackCard addSubview:unpackRow];
    [NSLayoutConstraint activateConstraints:@[
        [unpackRow.topAnchor constraintEqualToAnchor:self.unpackCard.topAnchor constant:12],
        [unpackRow.bottomAnchor constraintEqualToAnchor:self.unpackCard.bottomAnchor constant:-12],
        [unpackRow.leadingAnchor constraintEqualToAnchor:self.unpackCard.leadingAnchor constant:14],
        [unpackRow.trailingAnchor constraintEqualToAnchor:self.unpackCard.trailingAnchor constant:-14],
    ]];
    [leftCol addArrangedSubview:self.unpackCard];
    [leftCol addArrangedSubview:self.retryUnpackButton];

    // ASTC one-time optimization card
    self.astcCard = [UIView new];
    self.astcCard.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    self.astcCard.layer.cornerRadius = 14;
    self.astcCard.layer.borderWidth = 1.0;
    self.astcCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.astcTitleLabel = [UILabel new];
    self.astcTitleLabel.text = @"Optimizing Textures";
    self.astcTitleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    self.astcTitleLabel.textColor = UIColor.whiteColor;
    self.astcStatusLabel = [UILabel new];
    self.astcStatusLabel.text = @"Preparing one-time ASTC texture cache...";
    self.astcStatusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.astcStatusLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    self.astcStatusLabel.numberOfLines = 0;
    self.astcProgressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.astcProgressView.progressTintColor = [UIColor colorWithRed:0.83 green:0.62 blue:0.30 alpha:1.0];
    self.astcProgressView.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    self.astcDetailLabel = [UILabel new];
    self.astcDetailLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.astcDetailLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    self.astcDetailLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.astcSkipButton = [self makeGlassButtonWithTitle:@"Skip for Now" symbol:@"forward.fill" action:@selector(skipAstcTapped)];
    UIStackView *astcStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.astcTitleLabel, self.astcStatusLabel, self.astcProgressView, self.astcDetailLabel, self.astcSkipButton
    ]];
    astcStack.axis = UILayoutConstraintAxisVertical;
    astcStack.spacing = 8;
    astcStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.astcCard addSubview:astcStack];
    [NSLayoutConstraint activateConstraints:@[
        [astcStack.topAnchor constraintEqualToAnchor:self.astcCard.topAnchor constant:14],
        [astcStack.bottomAnchor constraintEqualToAnchor:self.astcCard.bottomAnchor constant:-14],
        [astcStack.leadingAnchor constraintEqualToAnchor:self.astcCard.leadingAnchor constant:14],
        [astcStack.trailingAnchor constraintEqualToAnchor:self.astcCard.trailingAnchor constant:-14],
    ]];
    [leftCol addArrangedSubview:self.astcCard];

    // --- Right Steam Card ---
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    self.steamCard = [[UIVisualEffectView alloc] initWithEffect:blur];
    self.steamCard.layer.cornerRadius = 18;
    self.steamCard.layer.masksToBounds = YES;
    self.steamCard.layer.borderWidth = 1.0;
    self.steamCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    self.steamCard.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.steamCard];

    self.steamCardScrollView = [UIScrollView new];
    self.steamCardScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.steamCardScrollView.alwaysBounceVertical = NO;
    self.steamCardScrollView.showsVerticalScrollIndicator = YES;
    self.steamCardScrollView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.steamCardScrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.steamCard.contentView addSubview:self.steamCardScrollView];

    UIStackView *cardStack = [UIStackView new];
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.alignment = UIStackViewAlignmentCenter;
    cardStack.spacing = compactPhone ? 8 : 10;
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.steamCardScrollView addSubview:cardStack];

    self.steamCardTitle = [UILabel new];
    self.steamCardTitle.font = [UIFont systemFontOfSize:(compactPhone ? 16 : 18) weight:UIFontWeightBold];
    self.steamCardTitle.textColor = UIColor.whiteColor;
    self.steamCardTitle.text = @"Sign In with Steam";
    self.steamCardTitle.textAlignment = NSTextAlignmentCenter;
    [self.steamCardTitle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    self.authModeSegment = [[UISegmentedControl alloc] initWithItems:@[@"QR Code", @"Password"]];
    self.authModeSegment.selectedSegmentIndex = compactPhone ? 1 : 0;
    self.authModeSegment.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    self.authModeSegment.selectedSegmentTintColor = [UIColor colorWithRed:0.83 green:0.62 blue:0.30 alpha:1.0];
    [self.authModeSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.88 alpha:1.0]}
                                        forState:UIControlStateNormal];
    [self.authModeSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.blackColor}
                                        forState:UIControlStateSelected];
    [self.authModeSegment addTarget:self action:@selector(authModeChanged:) forControlEvents:UIControlEventValueChanged];
    self.authModeSegment.translatesAutoresizingMaskIntoConstraints = NO;
    [self.authModeSegment setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    self.qrFrameView = [UIView new];
    self.qrFrameView.backgroundColor = UIColor.whiteColor;
    self.qrFrameView.layer.cornerRadius = 12;
    self.qrFrameView.translatesAutoresizingMaskIntoConstraints = NO;

    self.qrImageView = [UIImageView new];
    self.qrImageView.contentMode = UIViewContentModeScaleAspectFit;
    self.qrImageView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.qrFrameView addSubview:self.qrImageView];

    self.usernameField = [self makeGlassTextFieldWithPlaceholder:@"Steam username" secure:NO];
    self.usernameField.textContentType = UITextContentTypeUsername;
    self.usernameField.returnKeyType = UIReturnKeyNext;

    self.passwordField = [self makeGlassTextFieldWithPlaceholder:@"Password" secure:YES];
    self.passwordField.textContentType = UITextContentTypePassword;
    self.passwordField.returnKeyType = UIReturnKeyGo;

    self.passwordSignInButton = [self makeGoldPrimaryButtonWithTitle:@"Sign In" symbol:@"lock.shield" action:@selector(passwordSignInTapped)];

    self.securityNoteLabel = [UILabel new];
    self.securityNoteLabel.text = @"RSA-encrypted to Steam · Password is never saved";
    self.securityNoteLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.securityNoteLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    self.securityNoteLabel.textAlignment = NSTextAlignmentCenter;
    self.securityNoteLabel.numberOfLines = 0;
    [self.securityNoteLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    self.guardCodeField = [self makeGlassTextFieldWithPlaceholder:@"Steam Guard code (5 chars)" secure:NO];
    self.guardCodeField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    self.guardCodeField.textContentType = UITextContentTypeOneTimeCode;
    self.guardCodeField.returnKeyType = UIReturnKeyDone;

    self.verifyGuardButton = [self makeGoldPrimaryButtonWithTitle:@"Verify Code" symbol:@"checkmark.shield" action:@selector(verifyGuardTapped)];
    self.backToLoginButton = [self makeGlassButtonWithTitle:@"Back" symbol:@"chevron.left" action:@selector(backToLoginTapped)];

    self.steamSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.steamSpinner.color = [UIColor colorWithRed:0.85 green:0.67 blue:0.38 alpha:1.0];

    self.steamStatusLabel = [UILabel new];
    self.steamStatusLabel.font = [UIFont systemFontOfSize:(compactPhone ? 13 : 14) weight:UIFontWeightMedium];
    self.steamStatusLabel.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    self.steamStatusLabel.numberOfLines = 0;
    self.steamStatusLabel.textAlignment = NSTextAlignmentCenter;
    [self.steamStatusLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    self.downloadProgressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.downloadProgressView.progressTintColor = [UIColor colorWithRed:0.83 green:0.62 blue:0.30 alpha:1.0];
    self.downloadProgressView.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    self.downloadProgressView.translatesAutoresizingMaskIntoConstraints = NO;

    self.downloadDetailLabel = [UILabel new];
    self.downloadDetailLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightRegular];
    self.downloadDetailLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.downloadDetailLabel.numberOfLines = 2;
    self.downloadDetailLabel.textAlignment = NSTextAlignmentCenter;
    [self.downloadDetailLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    self.refreshQRButton = [self makeGlassButtonWithTitle:@"Refresh QR" symbol:@"qrcode" action:@selector(refreshQRTapped)];
    self.tryAnotherAccountButton = [self makeGlassButtonWithTitle:@"Try Another Account" symbol:@"person.crop.circle.badge.xmark" action:@selector(refreshQRTapped)];
    self.retryDownloadButton = [self makeGoldPrimaryButtonWithTitle:@"Retry Download" symbol:@"arrow.clockwise" action:@selector(retryDownloadTapped)];
    self.cancelDownloadButton = [self makeGlassButtonWithTitle:@"Cancel" symbol:@"xmark" action:@selector(cancelDownloadTapped)];
    self.cancelCloudAuthButton = [self makeGlassButtonWithTitle:@"Cancel" symbol:@"xmark" action:@selector(cancelCloudAuthTapped)];

    [cardStack addArrangedSubview:self.steamCardTitle];
    [cardStack addArrangedSubview:self.authModeSegment];
    [cardStack addArrangedSubview:self.qrFrameView];
    [cardStack addArrangedSubview:self.usernameField];
    [cardStack addArrangedSubview:self.passwordField];
    [cardStack addArrangedSubview:self.passwordSignInButton];
    [cardStack addArrangedSubview:self.securityNoteLabel];
    [cardStack addArrangedSubview:self.guardCodeField];
    [cardStack addArrangedSubview:self.verifyGuardButton];
    [cardStack addArrangedSubview:self.steamSpinner];
    [cardStack addArrangedSubview:self.steamStatusLabel];
    [cardStack addArrangedSubview:self.downloadProgressView];
    [cardStack addArrangedSubview:self.downloadDetailLabel];
    [cardStack addArrangedSubview:self.refreshQRButton];
    [cardStack addArrangedSubview:self.backToLoginButton];
    [cardStack addArrangedSubview:self.tryAnotherAccountButton];
    [cardStack addArrangedSubview:self.retryDownloadButton];
    [cardStack addArrangedSubview:self.cancelDownloadButton];
    [cardStack addArrangedSubview:self.cancelCloudAuthButton];

    CGFloat outerPad = compactPhone ? 10.0 : 16.0;
    CGFloat cardPad = compactPhone ? 14.0 : 20.0;
    CGFloat qrSize = compactPhone ? 132.0 : 176.0;

    NSLayoutConstraint *leftWidthProp = [leftScroll.widthAnchor constraintEqualToAnchor:safe.widthAnchor
                                                                          multiplier:(compactPhone ? 0.42 : 0.36)];
    leftWidthProp.priority = UILayoutPriorityDefaultHigh;

    NSLayoutConstraint *leftHeight = [leftScroll.heightAnchor constraintEqualToAnchor:leftScroll.contentLayoutGuide.heightAnchor];
    leftHeight.priority = UILayoutPriorityDefaultHigh - 50;
    NSLayoutConstraint *cardContentHeight = [self.steamCardScrollView.heightAnchor
        constraintEqualToAnchor:self.steamCardScrollView.contentLayoutGuide.heightAnchor];
    cardContentHeight.priority = UILayoutPriorityDefaultHigh - 50; // 700: hugs content without crushing subviews

    self.steamCardCenterYConstraint = [self.steamCard.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor];
    self.steamCardCenterYConstraint.priority = UILayoutPriorityDefaultLow; // 250

    self.steamCardBottomConstraint = [self.steamCard.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.bottomAnchor
                                                                                           constant:-outerPad];

    [NSLayoutConstraint activateConstraints:@[
        [leftScroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:(compactPhone ? 16 : 32)],
        [leftScroll.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [leftScroll.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:outerPad],
        [leftScroll.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-outerPad],
        [leftScroll.widthAnchor constraintLessThanOrEqualToConstant:350],
        leftWidthProp, leftHeight,
        [leftCol.leadingAnchor constraintEqualToAnchor:leftScroll.contentLayoutGuide.leadingAnchor],
        [leftCol.trailingAnchor constraintEqualToAnchor:leftScroll.contentLayoutGuide.trailingAnchor],
        [leftCol.topAnchor constraintEqualToAnchor:leftScroll.contentLayoutGuide.topAnchor],
        [leftCol.bottomAnchor constraintEqualToAnchor:leftScroll.contentLayoutGuide.bottomAnchor],
        [leftCol.widthAnchor constraintEqualToAnchor:leftScroll.frameLayoutGuide.widthAnchor],

        // Right Steam card
        [self.steamCard.leadingAnchor constraintGreaterThanOrEqualToAnchor:leftScroll.trailingAnchor constant:(compactPhone ? 16 : 28)],
        [self.steamCard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-(compactPhone ? 16 : 28)],
        self.steamCardCenterYConstraint,
        [self.steamCard.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:outerPad],
        self.steamCardBottomConstraint,
        [self.steamCard.widthAnchor constraintLessThanOrEqualToConstant:400],
        [self.steamCard.widthAnchor constraintGreaterThanOrEqualToConstant:(compactPhone ? 280 : 300)],

        // Scroll container inside steamCard
        [self.steamCardScrollView.topAnchor constraintEqualToAnchor:self.steamCard.contentView.topAnchor],
        [self.steamCardScrollView.bottomAnchor constraintEqualToAnchor:self.steamCard.contentView.bottomAnchor],
        [self.steamCardScrollView.leadingAnchor constraintEqualToAnchor:self.steamCard.contentView.leadingAnchor],
        [self.steamCardScrollView.trailingAnchor constraintEqualToAnchor:self.steamCard.contentView.trailingAnchor],
        cardContentHeight,

        // Card inner layout inside scroll view
        [cardStack.topAnchor constraintEqualToAnchor:self.steamCardScrollView.contentLayoutGuide.topAnchor constant:cardPad],
        [cardStack.bottomAnchor constraintEqualToAnchor:self.steamCardScrollView.contentLayoutGuide.bottomAnchor constant:-cardPad],
        [cardStack.leadingAnchor constraintEqualToAnchor:self.steamCardScrollView.contentLayoutGuide.leadingAnchor constant:cardPad],
        [cardStack.trailingAnchor constraintEqualToAnchor:self.steamCardScrollView.contentLayoutGuide.trailingAnchor constant:-cardPad],
        [cardStack.widthAnchor constraintEqualToAnchor:self.steamCardScrollView.frameLayoutGuide.widthAnchor constant:-(cardPad * 2.0)],

        [self.authModeSegment.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.authModeSegment.heightAnchor constraintEqualToConstant:(compactPhone ? 34.0 : 36.0)],
        [self.qrFrameView.widthAnchor constraintEqualToConstant:qrSize],
        [self.qrFrameView.heightAnchor constraintEqualToConstant:qrSize],
        [self.qrImageView.topAnchor constraintEqualToAnchor:self.qrFrameView.topAnchor constant:6],
        [self.qrImageView.bottomAnchor constraintEqualToAnchor:self.qrFrameView.bottomAnchor constant:-6],
        [self.qrImageView.leadingAnchor constraintEqualToAnchor:self.qrFrameView.leadingAnchor constant:6],
        [self.qrImageView.trailingAnchor constraintEqualToAnchor:self.qrFrameView.trailingAnchor constant:-6],

        [self.usernameField.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.passwordField.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.passwordSignInButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.securityNoteLabel.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.guardCodeField.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.verifyGuardButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.downloadProgressView.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.refreshQRButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.backToLoginButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.tryAnotherAccountButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.retryDownloadButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.cancelDownloadButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [self.cancelCloudAuthButton.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
    ]];
}

#pragma mark - State Management & Refresh

- (void)refreshGameState {
    [self inspectFolderIfChanged:NO];
}

- (void)inspectFolderIfChanged:(BOOL)onlyChanges {
    if (self.checkingFiles || self.astcBuilding || self.shaderBuilding || self.downloader || self.unpackingInFlight) return;
    NSUInteger request = ++self.inspectionID;
    NSURL *root = self.gameRoot;
    NSString *expected = self.expectedExeSHA256;
    if (!onlyChanges) {
        self.checkingFiles = YES;
        self.steamSetupActive = NO;
        [self stopQRPolling];
        [self clearSensitiveInputs];
        [self applyVisibleUIForState];
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *detail = nil;
        FNVLauncherGameState state = FNVLauncherInspectGameRoot(root, expected, &detail);
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVLauncherViewController *vc = weakSelf;
            if (!vc || request != vc.inspectionID) return;
            vc.checkingFiles = NO;
            if (onlyChanges && (state == vc.gameState || vc.downloader || vc.unpackingInFlight)) return;
            vc.steamSetupActive = NO;
            [vc stopQRPolling];
            [vc clearSensitiveInputs];
            [vc applyInspection:state detail:detail];
        });
    });
}

- (void)applyInspection:(FNVLauncherGameState)state detail:(NSString *)detail {
    self.gameState = state;
    self.stateDetailMessage = detail;
    self.installationScroll.contentOffset = CGPointZero;
    if (self.gameState == FNVLauncherGameStateReady) {
        self.steamSetupActive = NO;
        [self stopQRPolling];
        [self.steamClient disconnect];
        if (self.prepareCallback) self.prepareCallback(self.gameRoot);
        [self updateFooterSummary];
        const char *rootPath = self.gameRoot.fileSystemRepresentation;
        if (FNVDeviceNeedsASTCTextureCache() && !self.astcSkipped && !self.astcBuilding &&
            rootPath && astc_cache_has_bsa_textures(rootPath) && !astc_cache_is_ready(rootPath)) {
            [self startASTCOptimization];
        } else {
            [self maybeStartShaderOptimization];
        }
    }

    [self applyVisibleUIForState];

    if (self.gameState == FNVLauncherGameStateMissingGame && !self.steamSetupActive && !self.downloader) {
        [self startSelectedAuthFlow];
    } else if (self.gameState == FNVLauncherGameStateNeedsUnpack && !self.unpackingInFlight) {
        [self performAutoUnpack];
    }
}

- (void)updateFooterSummary {
    FNVSettings *s = FNVSettings.shared;
    NSString *presetName = s.gameGraphics ? FNVQualityPresetName([s.gameGraphics matchAtLaunch:NO].preset) : @"Default";
    NSString *scaleStr = [NSString stringWithFormat:@"%ld%% scale · %ld FPS target", (long)s.renderScalePct, (long)s.fpsLimit];
    FNVSteamCloud *cloud = [FNVSteamCloud shared];
    NSString *cloudStr = cloud.isSignedIn ? @" · Steam Cloud" : @"";
    const char *rootPath = self.gameRoot.fileSystemRepresentation;
    NSString *astcStr = (rootPath && astc_cache_is_ready(rootPath)) ? @" · ASTC cache" : @"";
    NSString *shaderStr = FNVShaderPrewarmIsReady(self.gameRoot) ? @" · Shader cache" : @"";
    FNVModManager *mm = [FNVModManager shared];
    [mm configureWithGameRoot:self.gameRoot];
    NSString *skseStr = mm.hasSKSEScriptsInstalled ? @" · SKSE 1.7.3" : @"";
    NSUInteger modCount = mm.enabledModCount;
    NSString *modsStr = modCount > 0 ? [NSString stringWithFormat:@" · %lu mod%s", (unsigned long)modCount, modCount == 1 ? "" : "s"] : @"";
    self.footerSummaryLabel.text = [NSString stringWithFormat:@"Skyrim ready · Graphics: %@ (%@)%@%@%@%@%@", presetName, scaleStr, cloudStr, astcStr, shaderStr, skseStr, modsStr];
}

- (void)applyVisibleUIForState {
    BOOL ready = !self.checkingFiles && (self.gameState == FNVLauncherGameStateReady && !self.steamSetupActive);
    BOOL optimizing = (ready && (self.astcBuilding || self.shaderBuilding));
    BOOL unpacking = !self.checkingFiles && (self.gameState == FNVLauncherGameStateNeedsUnpack && !self.steamSetupActive);
    BOOL mismatch = !self.checkingFiles && (self.gameState == FNVLauncherGameStateHashMismatch && !self.steamSetupActive);
    BOOL showSteamCard = !self.checkingFiles && (self.gameState == FNVLauncherGameStateMissingGame || self.steamSetupActive);

    BOOL revealMenu = self.readyMenuScroll.hidden && ready && !optimizing;
    self.menuStack.hidden = !ready || optimizing;
    self.readyMenuScroll.hidden = self.menuStack.hidden;
    self.editionLabel.hidden = !ready || optimizing;
    if (revealMenu) {
        self.readyMenuScroll.contentOffset = CGPointZero;
        if (!UIAccessibilityIsReduceMotionEnabled() && self.view.window) {
            self.readyMenuScroll.alpha = 0;
            [UIView animateWithDuration:0.22 delay:0
                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                animations:^{ self.readyMenuScroll.alpha = 1; } completion:nil];
        }
    }
    self.scrimView.gradientLayer.colors = (ready && !optimizing) ? @[
        (id)[UIColor colorWithWhite:0.02 alpha:0.32].CGColor,
        (id)[UIColor colorWithWhite:0.02 alpha:0.08].CGColor,
        (id)[UIColor colorWithWhite:0.02 alpha:0.84].CGColor
    ] : @[(id)[UIColor colorWithWhite:0.02 alpha:0.86].CGColor,
        (id)[UIColor colorWithWhite:0.02 alpha:0.42].CGColor,
        (id)[UIColor colorWithWhite:0.02 alpha:0.66].CGColor];
    self.astcCard.hidden = !optimizing;
    self.unpackCard.hidden = !unpacking;
    self.retryUnpackButton.hidden = !(unpacking && !self.unpackingInFlight);
    self.guideLabel.hidden = !(self.checkingFiles || mismatch || showSteamCard);
    self.recheckButton.hidden = self.steamCloudAuthOnly || self.steamPanelPhase == FNVSteamPanelDownloading || self.downloader || !(mismatch || showSteamCard);
    self.forceSteamButton.hidden = !mismatch;
    self.steamCard.hidden = !showSteamCard;

    if (self.checkingFiles) {
        self.guideLabel.text = @"Checking game files…";
    } else if (mismatch) {
        self.guideLabel.text = [NSString stringWithFormat:
            @"%@\n\nReplace TESV.exe in Documents/Skyrim or sign in to Steam to download a matching copy.",
            self.stateDetailMessage ?: @"TESV.exe version mismatch."];
    } else if (self.steamCloudAuthOnly && showSteamCard) {
        self.guideLabel.text =
            @"Sign in with QR or your Steam username & password (Steam Guard confirmation) to enable automatic Steam Cloud save sync.";
    } else if (showSteamCard) {
        self.guideLabel.text =
            @"Install Skyrim (2011) in either way:\n\n"
            @"• Sign in with Steam: Use Password + Steam Guard or scan the QR code to verify ownership and download.\n\n"
            @"• Manual PC Copy (no Steam sign-in): Transfer your purchased PC copy of Skyrim (2011) into Files → On My iPad / iPhone → Skyrim_iOS → Skyrim, then tap Recheck Folder.";
    }

    if (unpacking && self.unpackingInFlight) {
        [self.unpackSpinner startAnimating];
    } else {
        [self.unpackSpinner stopAnimating];
    }

    if (showSteamCard) {
        [self applySteamCardPhaseUI];
    }
}

- (void)applySteamCardPhaseUI {
    FNVSteamPanelPhase p = self.steamPanelPhase;
    self.authModeSegment.hidden = !(p == FNVSteamPanelQR || p == FNVSteamPanelCredentials);
    self.qrFrameView.hidden = (p != FNVSteamPanelQR);
    self.refreshQRButton.hidden = (p != FNVSteamPanelQR);

    self.usernameField.hidden = (p != FNVSteamPanelCredentials);
    self.passwordField.hidden = (p != FNVSteamPanelCredentials);
    self.passwordSignInButton.hidden = (p != FNVSteamPanelCredentials);
    self.securityNoteLabel.hidden = (p != FNVSteamPanelCredentials);

    BOOL showGuardCode = (p == FNVSteamPanelGuard && self.credCanEnterCode);
    self.guardCodeField.hidden = !showGuardCode;
    self.verifyGuardButton.hidden = !showGuardCode;
    self.backToLoginButton.hidden = (p != FNVSteamPanelGuard);

    BOOL showSpinner = (p == FNVSteamPanelVerifying || (p == FNVSteamPanelGuard && self.credCanPushApprove));
    self.steamSpinner.hidden = !showSpinner;
    if (showSpinner) [self.steamSpinner startAnimating];
    else [self.steamSpinner stopAnimating];

    self.downloadProgressView.hidden = (p != FNVSteamPanelDownloading);
    self.downloadDetailLabel.hidden = (p != FNVSteamPanelDownloading);
    self.cancelDownloadButton.hidden = (p != FNVSteamPanelDownloading);
    self.tryAnotherAccountButton.hidden = !(p == FNVSteamPanelNotOwned || (p == FNVSteamPanelError && !self.steamCloudAuthOnly));
    self.retryDownloadButton.hidden = !(p == FNVSteamPanelError && self.lastAuth != nil && !self.steamCloudAuthOnly);
    self.cancelCloudAuthButton.hidden = !(self.steamCloudAuthOnly && p != FNVSteamPanelDownloading);

    if (!self.activeTextField && self.steamCardScrollView) {
        self.steamCardScrollView.contentOffset = CGPointZero;
    }
}

#pragma mark - Ready Actions

- (void)playTapped {
    if (self.checkingFiles || self.gameState != FNVLauncherGameStateReady || self.steamSetupActive ||
        self.astcBuilding || self.shaderBuilding || self.unpackingInFlight || self.downloader) return;
    if (self.playCallback) self.playCallback();
}

- (void)presentLauncherSheet:(UIViewController *)page {
    if (self.presentedViewController || self.checkingFiles) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:page];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)showInfoPage:(FNVLauncherPage)page {
    FNVLauncherInfoViewController *vc = [[FNVLauncherInfoViewController alloc]
        initWithPage:page root:self.gameRoot expectedHash:self.expectedExeSHA256];
    __weak typeof(self) weakSelf = self;
    vc.onRecheck = ^{ [weakSelf recheckTapped]; };
    [self presentLauncherSheet:vc];
}

- (void)filesTapped   { [self showInfoPage:FNVLauncherPageFiles]; }
- (void)supportTapped { [self showInfoPage:FNVLauncherPageSupport]; }
- (void)aboutTapped   { [self showInfoPage:FNVLauncherPageAbout]; }

- (void)savesTapped {
    [self presentLauncherSheet:[[FNVSaveManagerViewController alloc] initWithGameRoot:self.gameRoot]];
}

- (void)performanceTapped {
    FNVSettingsViewController *vc = [[FNVSettingsViewController alloc] initWithMode:FNVSettingsModePerformance];
    __weak typeof(self) weakSelf = self;
    vc.onDismiss = ^{ [weakSelf updateFooterSummary]; };
    [self presentLauncherSheet:vc];
}

- (void)graphicsTapped {
    FNVSettingsViewController *vc = [[FNVSettingsViewController alloc] initWithMode:FNVSettingsModeLauncher];
    __weak typeof(self) weakSelf = self;
    vc.steamCloudSignedInProvider = ^BOOL{
        return [FNVSteamCloud shared].isSignedIn;
    };
    vc.steamCloudStatusProvider = ^NSString *{
        FNVSteamCloud *cloud = [FNVSteamCloud shared];
        NSString *acct = cloud.signedInAccountName;
        NSString *prefix = acct.length ? [NSString stringWithFormat:@"Signed in as %@ · ", acct] : @"";
        return [NSString stringWithFormat:@"%@%@\nConfirm your latest sync before removing the app. Keep a separate copy of plugin companions.",
                prefix, cloud.lastSyncSummary];
    };
    vc.onSteamCloudSignIn = ^{
        [weakSelf dismissViewControllerAnimated:YES completion:^{
            [weakSelf startSteamCloudQRSignIn];
        }];
    };
    vc.onSteamCloudSyncNow = ^(void (^done)(void)) {
        [[FNVSteamCloud shared] syncNowWithCompletion:^(FNVSteamCloudSyncReport *report) {
            (void)report;
            [weakSelf updateFooterSummary];
            if (done) done();
        }];
    };
    vc.onSteamCloudSignOut = ^{
        [[FNVSteamCloud shared] signOut];
        [weakSelf updateFooterSummary];
    };
    vc.onDismiss = ^{ [weakSelf updateFooterSummary]; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)modsTapped {
    FNVModOrganizerViewController *mods = [[FNVModOrganizerViewController alloc] initWithGameRoot:self.gameRoot];
    __weak typeof(self) weakSelf = self;
    mods.onDismiss = ^{
        [weakSelf updateFooterSummary];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:mods];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)recheckTapped {
    [self refreshGameState];
}

- (void)forceSteamSetupTapped {
    self.steamCloudAuthOnly = NO;
    self.steamSetupActive = YES;
    [self startSelectedAuthFlow];
}

- (void)startSteamCloudQRSignIn {
    self.steamCloudAuthOnly = YES;
    [self startSelectedAuthFlow];
}

- (void)cancelCloudAuthTapped {
    [self stopQRPolling];
    [self clearSensitiveInputs];
    self.credSession = nil;
    [self.steamClient disconnect];
    self.steamCloudAuthOnly = NO;
    self.steamSetupActive = NO;
    [self refreshGameState];
}

- (void)retryUnpackTapped {
    [self performAutoUnpack];
}

- (void)skipAstcTapped {
    // The worker still owns the cache until its completion callback. Keep
    // Play and the next optimization blocked while cancellation drains.
    if (self.astcBuilding) {
        self.astcSkipped = YES;
        __atomic_store_n(&_astcCancelFlag, 1, __ATOMIC_RELAXED);
    } else if (self.shaderBuilding) {
        self.shaderSkipped = YES;
        __atomic_store_n(&_shaderCancelFlag, 1, __ATOMIC_RELAXED);
    } else return;
    self.astcSkipButton.enabled = NO;
    self.astcStatusLabel.text = @"Stopping optimization…";
}

- (void)startASTCOptimization {
    if (self.astcBuilding) return;
    __atomic_store_n(&_astcCancelFlag, 0, __ATOMIC_RELAXED);
    self.astcBuilding = YES;
    self.astcSkipButton.enabled = YES;
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    self.astcTitleLabel.text = @"Optimizing Textures";
    self.astcProgressView.progress = 0.0f;
    self.astcStatusLabel.text = @"Optimizing textures for this device (one-time)...";
    self.astcDetailLabel.text = @"Scanning BSA archives...";
    [self applyVisibleUIForState];

    NSURL *root = self.gameRoot;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // astc_cache_build calls progress synchronously and joins its workers.
        // Retain the controller for the full lifetime of the cancel flag.
        FNVAstcProgressBox box = { .vc = self };
        char errBuf[256] = {0};
        int ok = astc_cache_build(root.fileSystemRepresentation, &self->_astcCancelFlag,
                                  FNVLauncherAstcProgress, &box, errBuf, sizeof(errBuf));
        NSString *errMsg = (!ok && errBuf[0]) ? [NSString stringWithUTF8String:errBuf] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVLauncherViewController *s = self;
            s.astcBuilding = NO;
            UIApplication.sharedApplication.idleTimerDisabled = NO;
            if (!ok) {
                s.astcSkipped = YES;
                if (errMsg.length && !__atomic_load_n(&s->_astcCancelFlag, __ATOMIC_RELAXED)) {
                    NSLog(@"[launcher] ASTC optimization skipped: %@", errMsg);
                }
            }
            [s updateFooterSummary];
            [s maybeStartShaderOptimization];
            [s applyVisibleUIForState];
        });
    });
}

- (void)maybeStartShaderOptimization {
    if (self.gameState != FNVLauncherGameStateReady || self.steamSetupActive) return;
    if (self.astcBuilding || self.shaderBuilding || self.shaderSkipped) return;
    if (!FNVShaderPrewarmNeedsRun(self.gameRoot)) return;
    [self startShaderOptimization];
}

- (void)startShaderOptimization {
    if (self.shaderBuilding) return;
    __atomic_store_n(&_shaderCancelFlag, 0, __ATOMIC_RELAXED);
    self.shaderBuilding = YES;
    self.astcSkipButton.enabled = YES;
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    self.astcTitleLabel.text = @"Optimizing Shaders";
    self.astcProgressView.progress = 0.0f;
    self.astcStatusLabel.text = @"Precompiling shaders for smooth gameplay (one-time)...";
    self.astcDetailLabel.text = @"Scanning shader archives...";
    [self applyVisibleUIForState];

    NSURL *root = self.gameRoot;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        BOOL ok = FNVShaderPrewarmRun(root, &self->_shaderCancelFlag, ^(NSUInteger done, NSUInteger total, NSUInteger compiled, NSString *phase) {
            (void)compiled;
            dispatch_async(dispatch_get_main_queue(), ^{
                FNVLauncherViewController *s = weakSelf;
                if (!s || !s.shaderBuilding || s.shaderSkipped) return;
                float frac = total > 0 ? (float)done / (float)total : 0.0f;
                s.astcProgressView.progress = MIN(1.0f, MAX(0.0f, frac));
                s.astcStatusLabel.text = total > 0
                    ? [NSString stringWithFormat:@"Precompiling shaders for smooth gameplay (%lu / %lu)...",
                       (unsigned long)done, (unsigned long)total]
                    : (phase ?: @"Scanning shader archives...");
                if (total > 0) {
                    s.astcDetailLabel.text = [NSString stringWithFormat:@"%u%% complete · prevents mid-combat shader hitches",
                                              (unsigned)(frac * 100.0f + 0.5f)];
                } else {
                    s.astcDetailLabel.text = phase ?: @"";
                }
            });
        }, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVLauncherViewController *s = weakSelf;
            if (!s) return;
            s.shaderBuilding = NO;
            UIApplication.sharedApplication.idleTimerDisabled = NO;
            if (!ok) {
                s.shaderSkipped = YES;
                if (err && !__atomic_load_n(&s->_shaderCancelFlag, __ATOMIC_RELAXED)) {
                    NSLog(@"[launcher] Shader prewarm skipped: %@", err.localizedDescription);
                }
            }
            [s updateFooterSummary];
            [s applyVisibleUIForState];
        });
    });
}

- (void)performAutoUnpack {
    if (self.unpackingInFlight) return;
    self.unpackingInFlight = YES;
    self.unpackLabel.text = @"Unpacking SteamStub protection on TESV.exe...";
    [self applyVisibleUIForState];

    NSURL *root = self.gameRoot;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *exePath = [root URLByAppendingPathComponent:@"TESV.exe"].path;
        NSString *bakPath = [root URLByAppendingPathComponent:@"TESV.exe.og"].path;
        NSString *tmpPath = [root URLByAppendingPathComponent:@"TESV.exe.unpacked"].path;
        if (![fm fileExistsAtPath:bakPath]) {
            [fm copyItemAtPath:exePath toPath:bakPath error:NULL];
        }
        char errBuf[256] = {0};
        BOOL ok = fnv_steamstub_unpack_file(exePath.fileSystemRepresentation,
                                            tmpPath.fileSystemRepresentation,
                                            errBuf, sizeof(errBuf));
        NSString *errText = ok ? nil : [NSString stringWithUTF8String:errBuf];
        if (ok && rename(tmpPath.fileSystemRepresentation, exePath.fileSystemRepresentation) != 0) {
            ok = NO;
            errText = [NSString stringWithFormat:@"Could not replace TESV.exe (%s)", strerror(errno)];
            [fm removeItemAtPath:tmpPath error:NULL];
        }
            dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s.unpackingInFlight = NO;
            if (ok) {
                [fm removeItemAtURL:[root URLByAppendingPathComponent:@".steam_download_state.json"] error:NULL];
                [s refreshGameState];
            } else {
                s.unpackLabel.text = errText ?: @"Could not unpack TESV.exe.";
                [s applyVisibleUIForState];
            }
        });
    });
}

#pragma mark - Steam Auth (QR + Password) & Download Flow

- (void)stopQRPolling {
    ++self.authID;
    [self.qrPollTimer invalidate];
    self.qrPollTimer = nil;
    self.qrPollInFlight = NO;
}

- (void)startSelectedAuthFlow {
    if (self.authModeSegment.selectedSegmentIndex == 1) {
        [self showCredentialsLoginFormWithStatus:nil];
    } else {
        [self startSteamQRFlow];
    }
}

- (void)authModeChanged:(UISegmentedControl *)sender {
    [self clearSensitiveInputs];
    [self stopQRPolling];
    self.credSession = nil;
    if (sender.selectedSegmentIndex == 1) {
        [self showCredentialsLoginFormWithStatus:nil];
    } else {
        [self startSteamQRFlow];
    }
}

- (void)showCredentialsLoginFormWithStatus:(NSString * _Nullable)status {
    self.steamSetupActive = YES;
    [self stopQRPolling];
    [self.downloader cancel];
    self.downloader = nil;
    self.lastOwnership = nil;
    self.qrSession = nil;
    self.credSession = nil;
    self.credCanPushApprove = NO;
    self.credCanEnterCode = NO;
    self.passwordField.text = @"";
    self.guardCodeField.text = @"";

    [self.steamClient disconnect];
    self.steamClient = [FNVSteamClient new];

    self.authModeSegment.selectedSegmentIndex = 1;
    self.steamPanelPhase = FNVSteamPanelCredentials;
    self.steamCardTitle.text = self.steamCloudAuthOnly ? @"Sign In for Steam Cloud" : @"Sign In with Steam";
    self.steamStatusLabel.text = status.length
        ? status
        : @"Enter your Steam account and approve via Steam Guard on this device.";
    [self applyVisibleUIForState];
}

- (void)startSteamQRFlow {
    self.steamSetupActive = YES;
    self.authModeSegment.selectedSegmentIndex = 0;
    [self clearSensitiveInputs];
    [self stopQRPolling];
    [self.downloader cancel];
    self.downloader = nil;
    self.lastOwnership = nil;
    self.qrSession = nil;
    self.credSession = nil;

    [self.steamClient disconnect];
    self.steamClient = [FNVSteamClient new];

    self.steamPanelPhase = FNVSteamPanelVerifying;
    self.steamCardTitle.text = self.steamCloudAuthOnly ? @"Sign In for Steam Cloud" : @"Sign In with Steam";
    self.steamStatusLabel.text = @"Requesting Steam QR login session...";
    [self applyVisibleUIForState];

    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.authID;
    [self.steamClient beginQRAuthSessionWithCompletion:^(FNVSteamQRSession *session, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (!s || !s.steamSetupActive) return;
        if (error || !session) {
            s.steamPanelPhase = FNVSteamPanelError;
            s.steamCardTitle.text = @"Steam Connection Error";
            s.steamStatusLabel.text = error.localizedDescription ?: @"Could not start Steam QR login.";
            [s applyVisibleUIForState];
            return;
        }
        [s displayQRSession:session];
    }];
}

- (void)passwordSignInTapped {
    NSString *user = [self.usernameField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    NSString *pw = self.passwordField.text ?: @"";
    if (!user.length || !pw.length) {
        self.steamStatusLabel.text = @"Please enter both your Steam username and password.";
        return;
    }

    const char *pwUtf8 = pw.UTF8String;
    size_t pwLen = pwUtf8 ? strlen(pwUtf8) : 0;
    NSMutableData *pwData = [NSMutableData dataWithBytes:pwUtf8 length:pwLen];
    // Clear UI field immediately so password never lingers in UITextField or keyboard state.
    [self clearSensitiveInputs];

    [self stopQRPolling];
    self.credSession = nil;
    self.steamClient = [FNVSteamClient new];
    self.steamPanelPhase = FNVSteamPanelVerifying;
    self.steamCardTitle.text = self.steamCloudAuthOnly ? @"Sign In for Steam Cloud" : @"Sign In with Steam";
    self.steamStatusLabel.text = @"Encrypting password and contacting Steam...";
    [self applyVisibleUIForState];

    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.authID;
    [self.steamClient beginCredentialAuthWithAccountName:user
                                            passwordUTF8:pwData
                                              completion:^(FNVSteamCredentialSession *session, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (!s || !s.steamSetupActive) return;
        if (error || !session) {
            [s showCredentialsLoginFormWithStatus:(error.localizedDescription ?: @"Steam sign-in failed.")];
            return;
        }
        [s handleCredentialSession:session];
    }];
}

- (void)handleCredentialSession:(FNVSteamCredentialSession *)session {
    self.credSession = session;
    BOOL hasPush = NO, hasEmailLink = NO, hasDeviceCode = NO, hasEmailCode = NO;
    NSString *emailHint = nil;
    for (FNVSteamAllowedConfirmation *c in session.allowedConfirmations) {
        switch (c.type) {
        case FNVSteamGuardDeviceConfirmation: hasPush = YES; break;
        case FNVSteamGuardEmailConfirmation:  hasEmailLink = YES; break;
        case FNVSteamGuardDeviceCode:       hasDeviceCode = YES; break;
        case FNVSteamGuardEmailCode:
            hasEmailCode = YES;
            if (c.associatedMessage.length) emailHint = c.associatedMessage;
            break;
        default: break;
        }
    }

    if (!hasPush && !hasEmailLink && !hasDeviceCode && !hasEmailCode) {
        self.steamPanelPhase = FNVSteamPanelVerifying;
        self.steamStatusLabel.text = @"Completing Steam sign-in...";
        [self applyVisibleUIForState];
        [self pollCredentialTick];
        return;
    }

    self.credCanPushApprove = (hasPush || hasEmailLink);
    self.credCanEnterCode = (hasDeviceCode || hasEmailCode);
    self.activeCodeGuardType = hasDeviceCode ? FNVSteamGuardDeviceCode : FNVSteamGuardEmailCode;
    self.guardCodeField.text = @"";
    self.guardCodeField.placeholder = hasDeviceCode
        ? @"Steam Guard Mobile code (5 chars)"
        : @"Email Steam Guard code";

    self.steamPanelPhase = FNVSteamPanelGuard;
    self.steamCardTitle.text = @"Steam Guard Required";
    if (hasPush && hasDeviceCode) {
        self.steamStatusLabel.text = @"Approve the notification in the Steam Mobile App on this device, or enter the 5-character Steam Guard code below.";
    } else if (hasPush) {
        self.steamStatusLabel.text = @"Open the Steam Mobile App on your device and tap Approve sign-in.";
    } else if (hasEmailCode) {
        self.steamStatusLabel.text = emailHint.length
            ? [NSString stringWithFormat:@"Enter the Steam Guard code sent to %@.", emailHint]
            : @"Enter the Steam Guard code sent to your email.";
    } else if (hasDeviceCode) {
        self.steamStatusLabel.text = @"Enter your 5-character Steam Guard Mobile Authenticator code.";
    } else {
        self.steamStatusLabel.text = @"Confirm sign-in via the link sent to your email.";
    }
    [self applyVisibleUIForState];

    [self stopQRPolling];
    if (self.credCanPushApprove) {
        __weak typeof(self) weakSelf = self;
        self.qrPollTimer = [NSTimer scheduledTimerWithTimeInterval:session.pollInterval
                                                           repeats:YES
                                                             block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf pollCredentialTick];
        }];
    }
}

- (void)verifyGuardTapped {
    if (!self.credSession) return;
    NSString *code = [self.guardCodeField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if (!code.length) {
        self.steamStatusLabel.text = @"Please enter the Steam Guard code.";
        return;
    }
    self.guardCodeField.text = @"";
    [self.view endEditing:YES];

    [self stopQRPolling];
    self.steamPanelPhase = FNVSteamPanelVerifying;
    self.steamStatusLabel.text = @"Verifying Steam Guard code...";
    [self applyVisibleUIForState];

    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.authID;
    [self.steamClient submitSteamGuardCode:code
                                  codeType:self.activeCodeGuardType
                                   session:self.credSession
                                completion:^(NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (!s || !s.credSession) return;
        if (error) {
            s.steamPanelPhase = FNVSteamPanelGuard;
            s.steamStatusLabel.text = error.localizedDescription ?: @"Invalid Steam Guard code.";
            [s applyVisibleUIForState];
            return;
        }
        [s pollCredentialTick];
    }];
}

- (void)pollCredentialTick {
    if (!self.credSession || self.qrPollInFlight) return;
    if (self.steamPanelPhase != FNVSteamPanelGuard && self.steamPanelPhase != FNVSteamPanelVerifying) return;
    self.qrPollInFlight = YES;

    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.authID;
    [self.steamClient pollCredentialAuthSession:self.credSession
                                     completion:^(FNVSteamAuthResult *auth, BOOL expired, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (!s) return;
        s.qrPollInFlight = NO;
        if (s.steamPanelPhase != FNVSteamPanelGuard && s.steamPanelPhase != FNVSteamPanelVerifying) return;

        if (expired) {
            [s stopQRPolling];
            [s showCredentialsLoginFormWithStatus:@"Login session expired. Please sign in again."];
            return;
        }
        if (error) {
            s.steamStatusLabel.text = error.localizedDescription;
            return;
        }
        if (auth) {
            [s stopQRPolling];
            s.credSession = nil;
            [s verifyOwnershipWithAuth:auth];
        }
    }];
}

- (void)backToLoginTapped {
    [self showCredentialsLoginFormWithStatus:nil];
}

- (void)displayQRSession:(FNVSteamQRSession *)session {
    self.qrSession = session;
    self.steamPanelPhase = FNVSteamPanelQR;
    self.steamCardTitle.text = self.steamCloudAuthOnly ? @"Sign In for Steam Cloud" : @"Sign In with Steam";
    self.steamStatusLabel.text = @"Scan with the Steam Mobile App to sign in.";
    self.qrImageView.image = FNVQRCodeImageForString(session.challengeURL, 320);
    [self applyVisibleUIForState];

    [self stopQRPolling];
    __weak typeof(self) weakSelf = self;
    self.qrPollTimer = [NSTimer scheduledTimerWithTimeInterval:session.pollInterval
                                                       repeats:YES
                                                         block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf pollQRSessionTick];
    }];
}

- (void)pollQRSessionTick {
    if (!self.qrSession || self.qrPollInFlight || self.steamPanelPhase != FNVSteamPanelQR) return;
    self.qrPollInFlight = YES;

    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.authID;
    [self.steamClient pollQRAuthSession:self.qrSession
                             completion:^(FNVSteamQRSession *updated,
                                          FNVSteamAuthResult *auth,
                                          BOOL remoteInteraction,
                                          BOOL expired,
                                          NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (!s) return;
        s.qrPollInFlight = NO;
        if (s.steamPanelPhase != FNVSteamPanelQR) return;

        if (expired) {
            [s stopQRPolling];
            s.steamStatusLabel.text = @"QR code expired. Tap Refresh QR to generate a new one.";
            return;
        }
        if (error) {
            // Transient poll error; keep status visible and allow retry on next tick
            s.steamStatusLabel.text = error.localizedDescription;
            return;
        }
        if (updated) {
            s.qrSession = updated;
            s.qrImageView.image = FNVQRCodeImageForString(updated.challengeURL, 320);
            [s applyVisibleUIForState];
        }
        if (auth) {
            [s stopQRPolling];
            [s verifyOwnershipWithAuth:auth];
            return;
        }
        if (remoteInteraction) {
            s.steamStatusLabel.text = @"Scan detected — confirm sign-in in your Steam Mobile App...";
        }
    }];
}

- (void)refreshQRTapped {
    [self startSelectedAuthFlow];
}

- (void)verifyOwnershipWithAuth:(FNVSteamAuthResult *)auth {
    self.lastAuth = auth;

    if (self.steamCloudAuthOnly) {
        [FNVSteamAuthStore saveAuth:auth];
        [self.steamClient disconnect];
        self.steamPanelPhase = FNVSteamPanelVerifying;
        self.steamCardTitle.text = auth.accountName.length
            ? [NSString stringWithFormat:@"Signed in as %@", auth.accountName]
            : @"Steam Cloud";
        self.steamStatusLabel.text = @"Syncing Skyrim saves with Steam Cloud...";
        [self applyVisibleUIForState];

        __weak typeof(self) weakSelf = self;
        NSUInteger generation = self.authID;
        [[FNVSteamCloud shared] syncNowWithCompletion:^(FNVSteamCloudSyncReport *report) {
            (void)report;
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s.authID != generation) return;
            s.steamCloudAuthOnly = NO;
            s.steamSetupActive = NO;
            [s refreshGameState];
        }];
        return;
    }

    self.steamPanelPhase = FNVSteamPanelVerifying;
    self.steamCardTitle.text = auth.accountName.length
        ? [NSString stringWithFormat:@"Signed in as %@", auth.accountName]
        : @"Verifying Account";
    self.steamStatusLabel.text = @"Checking Skyrim (2011) license...";
    [self applyVisibleUIForState];

    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.authID;
    [self.steamClient verifySkyrimOwnershipWithAuth:auth
                                      statusHandler:^(NSString *status) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (s && s.steamPanelPhase == FNVSteamPanelVerifying) {
            s.steamStatusLabel.text = status;
        }
    } completion:^(FNVSteamOwnershipResult *result, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s.authID != generation) return;
        if (!s) return;
        if (error || !result) {
            s.steamPanelPhase = FNVSteamPanelError;
            s.steamCardTitle.text = @"Verification Failed";
            s.steamStatusLabel.text = error.localizedDescription ?: @"Could not verify Steam account.";
            [s applyVisibleUIForState];
            return;
        }
        if (!result.ownsSkyrim2011) {
            s.lastAuth = nil;
            s.steamPanelPhase = FNVSteamPanelNotOwned;
            s.steamCardTitle.text = @"Skyrim (2011) Not Owned";
            s.steamStatusLabel.text = [NSString stringWithFormat:
                @"%@\n\nNote: The Elder Scrolls V: Skyrim (2011, AppID 72850) is required; Skyrim Special Edition (489830) is a separate Steam product.",
                result.detailMessage];
            [s applyVisibleUIForState];
            return;
        }
        [FNVSteamAuthStore saveAuth:auth];
        s.lastOwnership = result;
        [s beginGameDownloadWithOwnership:result];
    }];
}

- (void)beginGameDownloadWithOwnership:(FNVSteamOwnershipResult *)ownership {
    self.steamPanelPhase = FNVSteamPanelDownloading;
    self.steamCardTitle.text = @"Downloading Skyrim";
    self.steamStatusLabel.text = @"Preparing download...";
    self.downloadProgressView.progress = 0.0f;
    self.downloadDetailLabel.text = @"";
    [self applyVisibleUIForState];

    self.downloader = [[FNVSteamDownloader alloc] initWithSteamClient:self.steamClient gameRoot:self.gameRoot];
    __weak typeof(self) weakSelf = self;
    [self.downloader downloadDepots:ownership.depots
                             cellID:ownership.cellID
                    progressHandler:^(FNVSteamDownloadProgress *prog) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.steamPanelPhase != FNVSteamPanelDownloading) return;
        s.steamStatusLabel.text = prog.totalDepots > 0
            ? [NSString stringWithFormat:@"%@ (Depot %u of %u)", prog.phase, prog.currentDepotIndex, prog.totalDepots]
            : prog.phase;
        if (prog.totalBytes > 0) {
            float frac = (float)((double)prog.bytesDownloaded / (double)prog.totalBytes);
            s.downloadProgressView.progress = MIN(1.0f, MAX(0.0f, frac));
            double doneMB = (double)prog.bytesDownloaded / (1024.0 * 1024.0);
            double totGB = (double)prog.totalBytes / (1024.0 * 1024.0 * 1024.0);
            double mbps = prog.bytesPerSecond / (1024.0 * 1024.0);
            NSString *fileShort = prog.currentFile.lastPathComponent ?: @"";
            s.downloadDetailLabel.text = [NSString stringWithFormat:
                @"%.0f MB / %.2f GB · %.1f MB/s\n%@", doneMB, totGB, mbps, fileShort];
        } else {
            s.downloadDetailLabel.text = prog.currentFile ?: @"";
        }
    } completion:^(BOOL success, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.downloader = nil;
        if (success) {
            s.steamPanelPhase = FNVSteamPanelQR;
            s.steamSetupActive = NO;
            [s refreshGameState];
            return;
        }
        s.steamPanelPhase = FNVSteamPanelError;
        s.steamCardTitle.text = @"Download Interrupted";
        s.steamStatusLabel.text = error.localizedDescription ?: @"Download did not finish.";
        [s applyVisibleUIForState];
    }];
}

- (void)retryDownloadTapped {
    if (!self.lastAuth) {
        [self startSteamQRFlow];
        return;
    }
    [self verifyOwnershipWithAuth:self.lastAuth];
}

- (void)cancelDownloadTapped {
    [self.downloader cancel];
}

@end
