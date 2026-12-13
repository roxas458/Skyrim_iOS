#import "FNVModOrganizerViewController.h"
#import "FNVModManager.h"
#import "FNVModArchive.h"
#import "FNVFomodParser.h"
#import "FNVFomodWizardViewController.h"
#import "FNVNexusAPI.h"
#import <WebKit/WebKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <math.h>
#include <sys/stat.h>

static UIColor *MO2BgColor(void)      { return [UIColor colorWithRed:0.043 green:0.059 blue:0.090 alpha:1.0]; }
static UIColor *MO2CardColor(void)    { return [UIColor colorWithRed:0.082 green:0.106 blue:0.157 alpha:1.0]; }
static UIColor *MO2SurfaceColor(void) { return [UIColor colorWithRed:0.118 green:0.149 blue:0.220 alpha:1.0]; }
static UIColor *MO2GoldColor(void)    { return [UIColor colorWithRed:0.831 green:0.620 blue:0.302 alpha:1.0]; }
static UIColor *MO2GreenColor(void)   { return [UIColor colorWithRed:0.290 green:0.871 blue:0.502 alpha:1.0]; }
static UIColor *MO2RedColor(void)     { return [UIColor colorWithRed:0.973 green:0.443 blue:0.443 alpha:1.0]; }

static NSString *FormatByteCount(uint64_t bytes) {
    if (bytes >= 1024ULL * 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0)];
    }
    if (bytes >= 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
    }
    if (bytes >= 1024ULL) {
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    }
    return [NSString stringWithFormat:@"%llu B", bytes];
}

#pragma mark - Mod Details & Conflict Inspector Sheet

@interface FNVModDetailViewController : UITableViewController
@property (nonatomic, strong) FNVModManager *modManager;
@property (nonatomic, copy) NSString *modID;
@property (nonatomic, copy) NSArray<FNVModFileConflict *> *overwrites;
@property (nonatomic, copy) NSArray<FNVModFileConflict *> *overwrittenBy;
@property (nonatomic, copy) void (^onMutated)(void);
@property (nonatomic, copy) void (^onOpenNexus)(NSInteger nexusModID);
@end

@implementation FNVModDetailViewController

- (nullable FNVModEntry *)currentMod {
    for (FNVModEntry *m in self.modManager.mods) {
        if ([m.modID isEqualToString:self.modID]) return m;
    }
    return nil;
}

- (NSUInteger)currentModIndex {
    NSArray<FNVModEntry *> *mods = self.modManager.mods;
    for (NSUInteger i = 0; i < mods.count; i++) {
        if ([mods[i].modID isEqualToString:self.modID]) return i;
    }
    return NSNotFound;
}

- (void)reloadDetails {
    FNVModEntry *m = [self currentMod];
    if (!m) return;
    self.title = m.name;
    NSArray<FNVModFileConflict *> *wins = nil, *losses = nil;
    [self.modManager conflictsForModID:m.modID overwrites:&wins overwrittenBy:&losses];
    self.overwrites = wins ?: @[];
    self.overwrittenBy = losses ?: @[];
    [self.tableView reloadData];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = MO2BgColor();
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [self reloadDetails];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 4; // Overview, Overwrites (winning), Overwritten By (losing), Actions
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
    case 0: return @"Overview";
    case 1: return [NSString stringWithFormat:@"Overwrites Lower Mods (%lu)", (unsigned long)self.overwrites.count];
    case 2: return [NSString stringWithFormat:@"Overwritten By Higher Mods (%lu)", (unsigned long)self.overwrittenBy.count];
    case 3: return @"Actions";
    default: return nil;
    }
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    (void)tableView; (void)section;
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        ((UITableViewHeaderFooterView *)view).textLabel.textColor = MO2GoldColor();
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    FNVModEntry *m = [self currentMod];
    if (!m) return 0;
    switch (section) {
    case 0: return m.seCompatibilityWarning.length ? 4 : 3;
    case 1: return MAX(1, (NSInteger)MIN(self.overwrites.count, (NSUInteger)50));
    case 2: return MAX(1, (NSInteger)MIN(self.overwrittenBy.count, (NSUInteger)50));
    case 3: return m.nexusModID > 0 ? 3 : 2;
    default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"detailCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"detailCell"];
        cell.backgroundColor = MO2CardColor();
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
        cell.detailTextLabel.numberOfLines = 0;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.whiteColor;
    cell.imageView.image = nil;

    FNVModEntry *m = [self currentMod];
    if (!m) return cell;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            NSUInteger idx = [self currentModIndex];
            cell.textLabel.text = [NSString stringWithFormat:@"Priority #%lu · Version %@",
                                   (unsigned long)(idx == NSNotFound ? 0 : idx + 1), m.version];
            cell.detailTextLabel.text = m.nexusModID > 0
                ? [NSString stringWithFormat:@"Nexus Mods ID #%ld", (long)m.nexusModID]
                : @"Local Archive Import";
        } else if (indexPath.row == 1) {
            cell.textLabel.text = [NSString stringWithFormat:@"%lu files · %@",
                                   (unsigned long)m.fileCount, FormatByteCount(m.totalBytes)];
            cell.detailTextLabel.text = [NSString stringWithFormat:@"Folder: Mods/mods/%@", m.folderName];
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"Plugins Included";
            cell.detailTextLabel.text = m.plugins.count
                ? [m.plugins componentsJoinedByString:@", "]
                : @"Asset-only mod (textures / meshes / interface / sounds)";
        } else {
            cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle.fill"];
            cell.imageView.tintColor = MO2RedColor();
            cell.textLabel.text = @"Compatibility Notice";
            cell.textLabel.textColor = MO2RedColor();
            cell.detailTextLabel.text = m.seCompatibilityWarning;
        }
    } else if (indexPath.section == 1) {
        if (self.overwrites.count == 0) {
            cell.textLabel.text = @"No winning file conflicts";
            cell.detailTextLabel.text = nil;
        } else {
            FNVModFileConflict *c = self.overwrites[(NSUInteger)indexPath.row];
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.up.circle.fill"];
            cell.imageView.tintColor = MO2GreenColor();
            cell.textLabel.text = c.relativePath;
            cell.detailTextLabel.text = [NSString stringWithFormat:@"Overrides: %@",
                                         [c.loserModNames componentsJoinedByString:@", "]];
        }
    } else if (indexPath.section == 2) {
        if (self.overwrittenBy.count == 0) {
            cell.textLabel.text = @"No losing file conflicts";
            cell.detailTextLabel.text = nil;
        } else {
            FNVModFileConflict *c = self.overwrittenBy[(NSUInteger)indexPath.row];
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.circle.fill"];
            cell.imageView.tintColor = MO2RedColor();
            cell.textLabel.text = c.relativePath;
            cell.detailTextLabel.text = [NSString stringWithFormat:@"Overwritten by: %@", c.winnerModName];
        }
    } else if (indexPath.section == 3) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (indexPath.row == 0) {
            cell.imageView.image = [UIImage systemImageNamed:@"pencil"];
            cell.imageView.tintColor = MO2GoldColor();
            cell.textLabel.text = @"Rename Mod";
            cell.detailTextLabel.text = nil;
        } else if (m.nexusModID > 0 && indexPath.row == 1) {
            cell.imageView.image = [UIImage systemImageNamed:@"safari"];
            cell.imageView.tintColor = MO2GoldColor();
            cell.textLabel.text = @"Open on Nexus Mods";
            cell.detailTextLabel.text = nil;
        } else {
            cell.imageView.image = [UIImage systemImageNamed:@"trash"];
            cell.imageView.tintColor = MO2RedColor();
            cell.textLabel.text = @"Uninstall Mod";
            cell.textLabel.textColor = MO2RedColor();
            cell.detailTextLabel.text = nil;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 3) return;
    FNVModEntry *m = [self currentMod];
    NSUInteger idx = [self currentModIndex];
    if (!m || idx == NSNotFound) return;

    if (indexPath.row == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Rename Mod"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.text = m.name;
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            NSString *newName = alert.textFields.firstObject.text ?: @"";
            [self.modManager renameModAtIndex:idx toName:newName];
            [self reloadDetails];
            if (self.onMutated) self.onMutated();
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else if (m.nexusModID > 0 && indexPath.row == 1) {
        if (self.onOpenNexus) self.onOpenNexus(m.nexusModID);
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Uninstall Mod?"
                                                                         message:[NSString stringWithFormat:@"Remove \"%@\" and delete its files from Mods/mods/? Vanilla Data/ will stay untouched.", m.name]
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Uninstall" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            (void)a;
            [self.modManager uninstallModAtIndex:idx error:NULL];
            if (self.onMutated) self.onMutated();
            [self.navigationController popViewControllerAnimated:YES];
        }]];
        [self presentViewController:confirm animated:YES completion:nil];
    }
}

@end

#pragma mark - Mod Organizer Main Controller

@interface FNVModOrganizerViewController () <
    UITableViewDataSource,
    UITableViewDelegate,
    UIDocumentPickerDelegate,
    WKNavigationDelegate,
    WKUIDelegate,
    WKDownloadDelegate
>
@property (nonatomic, copy) NSURL *gameRoot;
@property (nonatomic, strong) FNVModManager *modManager;
@property (nonatomic, strong, readwrite) UISegmentedControl *modeSegment;

// Containers per tab
@property (nonatomic, strong) UIView *modsContainer;
@property (nonatomic, strong) UIView *pluginsContainer;
@property (nonatomic, strong) UIView *nexusContainer;

// Mods tab
@property (nonatomic, strong) UILabel *modsSummaryLabel;
@property (nonatomic, strong) UIButton *modsReorderButton;
@property (nonatomic, strong) UIButton *modsImportButton;
@property (nonatomic, strong) UIView *skseStatusBanner;
@property (nonatomic, strong) UIImageView *skseStatusIcon;
@property (nonatomic, strong) UILabel *skseStatusLabel;
@property (nonatomic, strong) UIButton *skseInstallButton;
@property (nonatomic, strong) UIView *pluginPackBanner;
@property (nonatomic, strong) UIImageView *pluginPackIcon;
@property (nonatomic, strong) UILabel *pluginPackLabel;
@property (nonatomic, strong) UIButton *pluginPackInstallButton;
@property (nonatomic, strong) UITableView *modsTableView;
@property (nonatomic, strong) UIView *modsEmptyView;

// Plugins tab
@property (nonatomic, strong) UILabel *pluginsSummaryLabel;
@property (nonatomic, strong) UIButton *pluginsSortButton;
@property (nonatomic, strong) UIButton *pluginsReorderButton;
@property (nonatomic, strong) UITableView *pluginsTableView;

// Nexus browser tab
@property (nonatomic, strong) UIView *webToolbar;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) UIButton *webBackButton;
@property (nonatomic, strong) UIButton *webForwardButton;
@property (nonatomic, strong) UIButton *webHostButton;
@property (nonatomic, strong) UIButton *nexusKeyButton;
@property (nonatomic, strong) UIView *seBannerView;
@property (nonatomic, strong) UIProgressView *webLoadProgress;

// Shared floating download / install status bar
@property (nonatomic, strong) UIView *transferCard;
@property (nonatomic, strong) UILabel *transferTitleLabel;
@property (nonatomic, strong) UILabel *transferDetailLabel;
@property (nonatomic, strong) UIProgressView *transferProgressView;
@property (nonatomic, strong) UIButton *transferActionButton;

// Active download state
@property (nonatomic, strong, nullable) WKDownload *activeWKDownload;
@property (nonatomic, strong, nullable) NSURLSessionDownloadTask *activeURLDownloadTask;
@property (nonatomic, strong, nullable) NSTimer *downloadProgressTimer;
@property (nonatomic, copy, nullable) NSURL *activeDownloadDestURL;
@property (nonatomic) int64_t activeDownloadExpectedBytes;
@property (nonatomic, strong, nullable) NSProgress *observedDownloadProgress;
@property (nonatomic, copy, nullable) NSString *pendingModName;
@property (nonatomic) NSInteger pendingNexusModID;
@property (nonatomic) NSInteger pendingNexusFileID;
@property (nonatomic, copy, nullable) NSString *pendingModVersion;
@property (nonatomic, copy, nullable) NSString *lastInstalledModID;
@property (nonatomic) BOOL pendingSKSEScriptsInstall;
@end

@implementation FNVModOrganizerViewController

- (instancetype)initWithGameRoot:(NSURL *)gameRoot {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _gameRoot = [gameRoot copy];
        _modManager = [FNVModManager shared];
        [_modManager configureWithGameRoot:_gameRoot];
    }
    return self;
}

- (void)dealloc {
    [_downloadProgressTimer invalidate];
    if (_observedDownloadProgress) {
        [_observedDownloadProgress removeObserver:self forKeyPath:@"fractionCompleted"];
        [_observedDownloadProgress removeObserver:self forKeyPath:@"completedUnitCount"];
        _observedDownloadProgress = nil;
    }
    if (_webView) {
        _webView.navigationDelegate = nil;
        _webView.UIDelegate = nil;
        [_webView removeObserver:self forKeyPath:@"estimatedProgress"];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = MO2BgColor();

    UINavigationBarAppearance *navApp = [[UINavigationBarAppearance alloc] init];
    [navApp configureWithOpaqueBackground];
    navApp.backgroundColor = MO2BgColor();
    navApp.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    navApp.titleTextAttributes = @{NSForegroundColorAttributeName: UIColor.whiteColor};
    self.navigationController.navigationBar.standardAppearance = navApp;
    self.navigationController.navigationBar.scrollEdgeAppearance = navApp;
    self.navigationController.navigationBar.tintColor = MO2GoldColor();

    self.modeSegment = [[UISegmentedControl alloc] initWithItems:@[@"Mods", @"Plugins", @"Nexus Mods"]];
    self.modeSegment.selectedSegmentIndex = 0;
    self.modeSegment.backgroundColor = MO2SurfaceColor();
    self.modeSegment.selectedSegmentTintColor = [UIColor colorWithRed:0.20 green:0.25 blue:0.36 alpha:1.0];
    [self.modeSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.74 alpha:1.0],
                                               NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]}
                                    forState:UIControlStateNormal];
    [self.modeSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithRed:0.95 green:0.78 blue:0.44 alpha:1.0],
                                               NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightBold]}
                                    forState:UIControlStateSelected];
    [self.modeSegment addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.modeSegment;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(closeTapped)];

    [self buildLayout];
    [self switchToTab:0];
    [self refreshAllLists];
}

- (UIButton *)makeToolbarPillWithTitle:(NSString *)title symbol:(NSString *)sym gold:(BOOL)gold action:(SEL)action {
    BOOL compact = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = title;
    if (sym.length) cfg.image = [UIImage systemImageNamed:sym];
    cfg.imagePadding = compact ? 4 : 5;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    cfg.baseBackgroundColor = gold ? MO2GoldColor() : MO2SurfaceColor();
    cfg.baseForegroundColor = gold ? UIColor.blackColor : UIColor.whiteColor;
    cfg.contentInsets = compact ? NSDirectionalEdgeInsetsMake(4, 8, 4, 8) : NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
    cfg.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attrs) {
        NSMutableDictionary *d = [attrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:(compact ? 12 : 13) weight:(gold ? UIFontWeightBold : UIFontWeightSemibold)];
        return d;
    };
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildLayout {
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    BOOL compact = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    CGFloat pad = compact ? 10.0 : 16.0;

    self.modsContainer = [UIView new];
    self.modsContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.pluginsContainer = [UIView new];
    self.pluginsContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.nexusContainer = [UIView new];
    self.nexusContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.modsContainer];
    [self.view addSubview:self.pluginsContainer];
    [self.view addSubview:self.nexusContainer];

    for (UIView *c in @[self.modsContainer, self.pluginsContainer, self.nexusContainer]) {
        [NSLayoutConstraint activateConstraints:@[
            [c.topAnchor constraintEqualToAnchor:safe.topAnchor],
            [c.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
            [c.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
            [c.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        ]];
    }

    // ---- Tab 0: Mods ----
    UIView *modsHeader = [UIView new];
    modsHeader.translatesAutoresizingMaskIntoConstraints = NO;
    modsHeader.backgroundColor = MO2CardColor();
    [self.modsContainer addSubview:modsHeader];

    self.modsSummaryLabel = [UILabel new];
    self.modsSummaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.modsSummaryLabel.font = [UIFont systemFontOfSize:(compact ? 12 : 13) weight:UIFontWeightMedium];
    self.modsSummaryLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.modsSummaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.modsSummaryLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [modsHeader addSubview:self.modsSummaryLabel];

    self.modsReorderButton = [self makeToolbarPillWithTitle:@"Reorder" symbol:@"arrow.up.arrow.down" gold:NO action:@selector(toggleModsEditTapped)];
    self.modsImportButton = [self makeToolbarPillWithTitle:@"Import" symbol:@"plus" gold:YES action:@selector(importArchiveTapped)];
    [modsHeader addSubview:self.modsReorderButton];
    [modsHeader addSubview:self.modsImportButton];

    self.skseStatusBanner = [UIView new];
    self.skseStatusBanner.translatesAutoresizingMaskIntoConstraints = NO;
    self.skseStatusBanner.backgroundColor = [UIColor colorWithRed:0.14 green:0.17 blue:0.25 alpha:1.0];
    [self.modsContainer addSubview:self.skseStatusBanner];

    self.skseStatusIcon = [UIImageView new];
    self.skseStatusIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.skseStatusIcon.contentMode = UIViewContentModeScaleAspectFit;
    [self.skseStatusBanner addSubview:self.skseStatusIcon];

    self.skseStatusLabel = [UILabel new];
    self.skseStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.skseStatusLabel.font = [UIFont systemFontOfSize:(compact ? 11.5 : 12.5) weight:UIFontWeightSemibold];
    self.skseStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.skseStatusLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [self.skseStatusBanner addSubview:self.skseStatusLabel];

    self.skseInstallButton = [self makeToolbarPillWithTitle:@"Install Scripts" symbol:@"arrow.down.circle.fill" gold:YES action:@selector(installSKSEScriptsTapped)];
    [self.skseStatusBanner addSubview:self.skseInstallButton];

    UIView *skseSep = [UIView new];
    skseSep.translatesAutoresizingMaskIntoConstraints = NO;
    skseSep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [self.skseStatusBanner addSubview:skseSep];

    self.pluginPackBanner = [UIView new];
    self.pluginPackBanner.translatesAutoresizingMaskIntoConstraints = NO;
    self.pluginPackBanner.backgroundColor = [UIColor colorWithRed:0.12 green:0.15 blue:0.22 alpha:1.0];
    [self.modsContainer addSubview:self.pluginPackBanner];

    self.pluginPackIcon = [UIImageView new];
    self.pluginPackIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.pluginPackIcon.contentMode = UIViewContentModeScaleAspectFit;
    [self.pluginPackBanner addSubview:self.pluginPackIcon];

    self.pluginPackLabel = [UILabel new];
    self.pluginPackLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.pluginPackLabel.font = [UIFont systemFontOfSize:(compact ? 11.5 : 12.5) weight:UIFontWeightSemibold];
    self.pluginPackLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.pluginPackLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [self.pluginPackBanner addSubview:self.pluginPackLabel];

    self.pluginPackInstallButton = [self makeToolbarPillWithTitle:@"Install Pack" symbol:@"shippingbox.fill" gold:YES action:@selector(installPluginPackTapped)];
    [self.pluginPackBanner addSubview:self.pluginPackInstallButton];

    UIView *packSep = [UIView new];
    packSep.translatesAutoresizingMaskIntoConstraints = NO;
    packSep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [self.pluginPackBanner addSubview:packSep];

    self.modsTableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.modsTableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.modsTableView.backgroundColor = MO2BgColor();
    self.modsTableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.modsTableView.dataSource = self;
    self.modsTableView.delegate = self;
    [self.modsContainer addSubview:self.modsTableView];

    // Empty state overlay (scrollable & clipped so it never overlaps banners on short iPhone screens)
    self.modsEmptyView = [UIView new];
    self.modsEmptyView.translatesAutoresizingMaskIntoConstraints = NO;
    self.modsEmptyView.clipsToBounds = YES;
    [self.modsContainer addSubview:self.modsEmptyView];

    UIScrollView *emptyScroll = [UIScrollView new];
    emptyScroll.translatesAutoresizingMaskIntoConstraints = NO;
    emptyScroll.alwaysBounceVertical = NO;
    emptyScroll.showsVerticalScrollIndicator = YES;
    emptyScroll.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    emptyScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.modsEmptyView addSubview:emptyScroll];

    UIView *emptyWrap = [UIView new];
    emptyWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [emptyScroll addSubview:emptyWrap];

    UIImageSymbolConfiguration *emptySymCfg = [UIImageSymbolConfiguration configurationWithPointSize:(compact ? 26 : 40) weight:UIImageSymbolWeightMedium];
    UIImageView *emptyIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"puzzlepiece.extension.fill" withConfiguration:emptySymCfg]];
    emptyIcon.tintColor = MO2GoldColor();
    emptyIcon.contentMode = UIViewContentModeScaleAspectFit;
    emptyIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [emptyIcon.heightAnchor constraintEqualToConstant:(compact ? 30 : 48)].active = YES;

    UILabel *emptyTitle = [UILabel new];
    emptyTitle.text = @"Mod Organizer Ready";
    emptyTitle.font = [UIFont systemFontOfSize:(compact ? 17 : 20) weight:UIFontWeightBold];
    emptyTitle.textColor = UIColor.whiteColor;
    emptyTitle.textAlignment = NSTextAlignmentCenter;

    UILabel *emptySub = [UILabel new];
    emptySub.text = @"Each mod installs into its own isolated folder via virtual file system (.zip / .7z / .rar) — your Skyrim Data folder stays clean. Higher-priority mods override lower ones.";
    emptySub.font = [UIFont systemFontOfSize:(compact ? 12 : 13.5) weight:UIFontWeightRegular];
    emptySub.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    emptySub.numberOfLines = 0;
    emptySub.textAlignment = NSTextAlignmentCenter;

    UIButton *browseBtn = [self makeToolbarPillWithTitle:@"Browse Nexus Mods" symbol:@"safari.fill" gold:YES action:@selector(openNexusTabTapped)];
    UIButton *importBtn = [self makeToolbarPillWithTitle:@"Import Archive" symbol:@"folder.badge.plus" gold:NO action:@selector(importArchiveTapped)];

    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[browseBtn, importBtn]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = compact ? 8 : 10;

    UIStackView *emptyStack = [[UIStackView alloc] initWithArrangedSubviews:@[emptyIcon, emptyTitle, emptySub, btnRow]];
    emptyStack.translatesAutoresizingMaskIntoConstraints = NO;
    emptyStack.axis = UILayoutConstraintAxisVertical;
    emptyStack.alignment = UIStackViewAlignmentCenter;
    emptyStack.spacing = compact ? 6 : 10;
    [emptyWrap addSubview:emptyStack];

    NSLayoutConstraint *emptyWrapMinH = [emptyWrap.heightAnchor constraintGreaterThanOrEqualToAnchor:emptyScroll.frameLayoutGuide.heightAnchor];
    NSLayoutConstraint *emptyCenterY = [emptyStack.centerYAnchor constraintEqualToAnchor:emptyWrap.centerYAnchor];
    emptyCenterY.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [modsHeader.topAnchor constraintEqualToAnchor:self.modsContainer.topAnchor],
        [modsHeader.leadingAnchor constraintEqualToAnchor:self.modsContainer.leadingAnchor],
        [modsHeader.trailingAnchor constraintEqualToAnchor:self.modsContainer.trailingAnchor],
        [modsHeader.heightAnchor constraintEqualToConstant:(compact ? 38 : 44)],

        [self.modsSummaryLabel.leadingAnchor constraintEqualToAnchor:modsHeader.leadingAnchor constant:pad],
        [self.modsSummaryLabel.centerYAnchor constraintEqualToAnchor:modsHeader.centerYAnchor],
        [self.modsImportButton.trailingAnchor constraintEqualToAnchor:modsHeader.trailingAnchor constant:-pad],
        [self.modsImportButton.centerYAnchor constraintEqualToAnchor:modsHeader.centerYAnchor],
        [self.modsReorderButton.trailingAnchor constraintEqualToAnchor:self.modsImportButton.leadingAnchor constant:-8],
        [self.modsReorderButton.centerYAnchor constraintEqualToAnchor:modsHeader.centerYAnchor],
        [self.modsSummaryLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.modsReorderButton.leadingAnchor constant:-8],

        [self.skseStatusBanner.topAnchor constraintEqualToAnchor:modsHeader.bottomAnchor],
        [self.skseStatusBanner.leadingAnchor constraintEqualToAnchor:self.modsContainer.leadingAnchor],
        [self.skseStatusBanner.trailingAnchor constraintEqualToAnchor:self.modsContainer.trailingAnchor],
        [self.skseStatusBanner.heightAnchor constraintEqualToConstant:(compact ? 34 : 42)],
        [self.skseStatusIcon.leadingAnchor constraintEqualToAnchor:self.skseStatusBanner.leadingAnchor constant:pad],
        [self.skseStatusIcon.centerYAnchor constraintEqualToAnchor:self.skseStatusBanner.centerYAnchor],
        [self.skseStatusIcon.widthAnchor constraintEqualToConstant:(compact ? 16 : 18)],
        [self.skseStatusIcon.heightAnchor constraintEqualToConstant:(compact ? 16 : 18)],
        [self.skseInstallButton.trailingAnchor constraintEqualToAnchor:self.skseStatusBanner.trailingAnchor constant:-pad],
        [self.skseInstallButton.centerYAnchor constraintEqualToAnchor:self.skseStatusBanner.centerYAnchor],
        [self.skseStatusLabel.leadingAnchor constraintEqualToAnchor:self.skseStatusIcon.trailingAnchor constant:8],
        [self.skseStatusLabel.centerYAnchor constraintEqualToAnchor:self.skseStatusBanner.centerYAnchor],
        [self.skseStatusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.skseInstallButton.leadingAnchor constant:-8],
        [skseSep.leadingAnchor constraintEqualToAnchor:self.skseStatusBanner.leadingAnchor],
        [skseSep.trailingAnchor constraintEqualToAnchor:self.skseStatusBanner.trailingAnchor],
        [skseSep.bottomAnchor constraintEqualToAnchor:self.skseStatusBanner.bottomAnchor],
        [skseSep.heightAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale],

        [self.pluginPackBanner.topAnchor constraintEqualToAnchor:self.skseStatusBanner.bottomAnchor],
        [self.pluginPackBanner.leadingAnchor constraintEqualToAnchor:self.modsContainer.leadingAnchor],
        [self.pluginPackBanner.trailingAnchor constraintEqualToAnchor:self.modsContainer.trailingAnchor],
        [self.pluginPackBanner.heightAnchor constraintEqualToConstant:(compact ? 34 : 42)],
        [self.pluginPackIcon.leadingAnchor constraintEqualToAnchor:self.pluginPackBanner.leadingAnchor constant:pad],
        [self.pluginPackIcon.centerYAnchor constraintEqualToAnchor:self.pluginPackBanner.centerYAnchor],
        [self.pluginPackIcon.widthAnchor constraintEqualToConstant:(compact ? 16 : 18)],
        [self.pluginPackIcon.heightAnchor constraintEqualToConstant:(compact ? 16 : 18)],
        [self.pluginPackInstallButton.trailingAnchor constraintEqualToAnchor:self.pluginPackBanner.trailingAnchor constant:-pad],
        [self.pluginPackInstallButton.centerYAnchor constraintEqualToAnchor:self.pluginPackBanner.centerYAnchor],
        [self.pluginPackLabel.leadingAnchor constraintEqualToAnchor:self.pluginPackIcon.trailingAnchor constant:8],
        [self.pluginPackLabel.centerYAnchor constraintEqualToAnchor:self.pluginPackBanner.centerYAnchor],
        [self.pluginPackLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.pluginPackInstallButton.leadingAnchor constant:-8],
        [packSep.leadingAnchor constraintEqualToAnchor:self.pluginPackBanner.leadingAnchor],
        [packSep.trailingAnchor constraintEqualToAnchor:self.pluginPackBanner.trailingAnchor],
        [packSep.bottomAnchor constraintEqualToAnchor:self.pluginPackBanner.bottomAnchor],
        [packSep.heightAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale],

        [self.modsTableView.topAnchor constraintEqualToAnchor:self.pluginPackBanner.bottomAnchor],
        [self.modsTableView.leadingAnchor constraintEqualToAnchor:self.modsContainer.leadingAnchor],
        [self.modsTableView.trailingAnchor constraintEqualToAnchor:self.modsContainer.trailingAnchor],
        [self.modsTableView.bottomAnchor constraintEqualToAnchor:self.modsContainer.bottomAnchor],

        [self.modsEmptyView.topAnchor constraintEqualToAnchor:self.pluginPackBanner.bottomAnchor],
        [self.modsEmptyView.leadingAnchor constraintEqualToAnchor:self.modsContainer.leadingAnchor],
        [self.modsEmptyView.trailingAnchor constraintEqualToAnchor:self.modsContainer.trailingAnchor],
        [self.modsEmptyView.bottomAnchor constraintEqualToAnchor:self.modsContainer.bottomAnchor],

        [emptyScroll.topAnchor constraintEqualToAnchor:self.modsEmptyView.topAnchor],
        [emptyScroll.leadingAnchor constraintEqualToAnchor:self.modsEmptyView.leadingAnchor],
        [emptyScroll.trailingAnchor constraintEqualToAnchor:self.modsEmptyView.trailingAnchor],
        [emptyScroll.bottomAnchor constraintEqualToAnchor:self.modsEmptyView.bottomAnchor],

        [emptyWrap.topAnchor constraintEqualToAnchor:emptyScroll.contentLayoutGuide.topAnchor],
        [emptyWrap.leadingAnchor constraintEqualToAnchor:emptyScroll.contentLayoutGuide.leadingAnchor],
        [emptyWrap.trailingAnchor constraintEqualToAnchor:emptyScroll.contentLayoutGuide.trailingAnchor],
        [emptyWrap.bottomAnchor constraintEqualToAnchor:emptyScroll.contentLayoutGuide.bottomAnchor],
        [emptyWrap.widthAnchor constraintEqualToAnchor:emptyScroll.frameLayoutGuide.widthAnchor],
        emptyWrapMinH,

        [emptyStack.centerXAnchor constraintEqualToAnchor:emptyWrap.centerXAnchor],
        emptyCenterY,
        [emptyStack.topAnchor constraintGreaterThanOrEqualToAnchor:emptyWrap.topAnchor constant:(compact ? 8 : 16)],
        [emptyStack.bottomAnchor constraintLessThanOrEqualToAnchor:emptyWrap.bottomAnchor constant:-(compact ? 8 : 16)],
        [emptyStack.widthAnchor constraintLessThanOrEqualToAnchor:emptyWrap.widthAnchor constant:-32],
        [emptyStack.widthAnchor constraintLessThanOrEqualToConstant:540],
    ]];

    // ---- Tab 1: Plugins ----
    UIView *pluginsHeader = [UIView new];
    pluginsHeader.translatesAutoresizingMaskIntoConstraints = NO;
    pluginsHeader.backgroundColor = MO2CardColor();
    [self.pluginsContainer addSubview:pluginsHeader];

    self.pluginsSummaryLabel = [UILabel new];
    self.pluginsSummaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.pluginsSummaryLabel.font = [UIFont systemFontOfSize:(compact ? 12 : 13) weight:UIFontWeightMedium];
    self.pluginsSummaryLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.pluginsSummaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.pluginsSummaryLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [pluginsHeader addSubview:self.pluginsSummaryLabel];

    self.pluginsSortButton = [self makeToolbarPillWithTitle:@"Auto-Sort" symbol:@"wand.and.stars" gold:YES action:@selector(autoSortPluginsTapped)];
    self.pluginsReorderButton = [self makeToolbarPillWithTitle:@"Reorder" symbol:@"arrow.up.arrow.down" gold:NO action:@selector(togglePluginsEditTapped)];
    [pluginsHeader addSubview:self.pluginsSortButton];
    [pluginsHeader addSubview:self.pluginsReorderButton];

    self.pluginsTableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.pluginsTableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.pluginsTableView.backgroundColor = MO2BgColor();
    self.pluginsTableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.pluginsTableView.dataSource = self;
    self.pluginsTableView.delegate = self;
    [self.pluginsContainer addSubview:self.pluginsTableView];

    [NSLayoutConstraint activateConstraints:@[
        [pluginsHeader.topAnchor constraintEqualToAnchor:self.pluginsContainer.topAnchor],
        [pluginsHeader.leadingAnchor constraintEqualToAnchor:self.pluginsContainer.leadingAnchor],
        [pluginsHeader.trailingAnchor constraintEqualToAnchor:self.pluginsContainer.trailingAnchor],
        [pluginsHeader.heightAnchor constraintEqualToConstant:(compact ? 38 : 44)],

        [self.pluginsSummaryLabel.leadingAnchor constraintEqualToAnchor:pluginsHeader.leadingAnchor constant:pad],
        [self.pluginsSummaryLabel.centerYAnchor constraintEqualToAnchor:pluginsHeader.centerYAnchor],
        [self.pluginsSortButton.trailingAnchor constraintEqualToAnchor:pluginsHeader.trailingAnchor constant:-pad],
        [self.pluginsSortButton.centerYAnchor constraintEqualToAnchor:pluginsHeader.centerYAnchor],
        [self.pluginsReorderButton.trailingAnchor constraintEqualToAnchor:self.pluginsSortButton.leadingAnchor constant:-8],
        [self.pluginsReorderButton.centerYAnchor constraintEqualToAnchor:pluginsHeader.centerYAnchor],
        [self.pluginsSummaryLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.pluginsReorderButton.leadingAnchor constant:-8],

        [self.pluginsTableView.topAnchor constraintEqualToAnchor:pluginsHeader.bottomAnchor],
        [self.pluginsTableView.leadingAnchor constraintEqualToAnchor:self.pluginsContainer.leadingAnchor],
        [self.pluginsTableView.trailingAnchor constraintEqualToAnchor:self.pluginsContainer.trailingAnchor],
        [self.pluginsTableView.bottomAnchor constraintEqualToAnchor:self.pluginsContainer.bottomAnchor],
    ]];

    // ---- Tab 2: Nexus Mods Browser ----
    self.webToolbar = [UIView new];
    self.webToolbar.translatesAutoresizingMaskIntoConstraints = NO;
    self.webToolbar.backgroundColor = MO2CardColor();
    [self.nexusContainer addSubview:self.webToolbar];

    self.webBackButton = [self makeToolbarPillWithTitle:@"" symbol:@"chevron.left" gold:NO action:@selector(webBackTapped)];
    self.webForwardButton = [self makeToolbarPillWithTitle:@"" symbol:@"chevron.right" gold:NO action:@selector(webForwardTapped)];
    UIButton *webReloadBtn = [self makeToolbarPillWithTitle:@"" symbol:@"arrow.clockwise" gold:NO action:@selector(webReloadTapped)];
    UIButton *webHomeBtn = [self makeToolbarPillWithTitle:@"" symbol:@"house" gold:NO action:@selector(webHomeTapped)];
    self.webHostButton = [self makeToolbarPillWithTitle:@"nexusmods.com/skyrim" symbol:@"lock.fill" gold:NO action:@selector(webAddressTapped)];
    self.nexusKeyButton = [self makeToolbarPillWithTitle:@"Key" symbol:@"key.fill" gold:NO action:@selector(nexusAPIKeyTapped)];

    [self.webToolbar addSubview:self.webBackButton];
    [self.webToolbar addSubview:self.webForwardButton];
    [self.webToolbar addSubview:webReloadBtn];
    [self.webToolbar addSubview:webHomeBtn];
    [self.webToolbar addSubview:self.webHostButton];
    [self.webToolbar addSubview:self.nexusKeyButton];

    self.webLoadProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
    self.webLoadProgress.translatesAutoresizingMaskIntoConstraints = NO;
    self.webLoadProgress.progressTintColor = MO2GoldColor();
    self.webLoadProgress.trackTintColor = UIColor.clearColor;
    self.webLoadProgress.hidden = YES;
    [self.nexusContainer addSubview:self.webLoadProgress];

    // Special Edition warning banner
    self.seBannerView = [UIView new];
    self.seBannerView.translatesAutoresizingMaskIntoConstraints = NO;
    self.seBannerView.backgroundColor = [UIColor colorWithRed:0.42 green:0.14 blue:0.10 alpha:0.95];
    self.seBannerView.hidden = YES;
    [self.nexusContainer addSubview:self.seBannerView];

    UILabel *seLabel = [UILabel new];
    seLabel.translatesAutoresizingMaskIntoConstraints = NO;
    seLabel.text = @"Special Edition page detected — SKYgame runs Skyrim LE (2011).";
    seLabel.font = [UIFont systemFontOfSize:(compact ? 11.5 : 12.5) weight:UIFontWeightSemibold];
    seLabel.textColor = UIColor.whiteColor;
    seLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [seLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [self.seBannerView addSubview:seLabel];

    UIButton *switchLEBtn = [self makeToolbarPillWithTitle:@"Switch to Skyrim LE" symbol:@"arrow.uturn.left" gold:YES action:@selector(webHomeTapped)];
    [self.seBannerView addSubview:switchLEBtn];

    [self.nexusContainer bringSubviewToFront:self.seBannerView];
    [self.nexusContainer bringSubviewToFront:self.webLoadProgress];

    [NSLayoutConstraint activateConstraints:@[
        [self.webToolbar.topAnchor constraintEqualToAnchor:self.nexusContainer.topAnchor],
        [self.webToolbar.leadingAnchor constraintEqualToAnchor:self.nexusContainer.leadingAnchor],
        [self.webToolbar.trailingAnchor constraintEqualToAnchor:self.nexusContainer.trailingAnchor],
        [self.webToolbar.heightAnchor constraintEqualToConstant:(compact ? 38 : 44)],

        [self.webBackButton.leadingAnchor constraintEqualToAnchor:self.webToolbar.leadingAnchor constant:8],
        [self.webBackButton.centerYAnchor constraintEqualToAnchor:self.webToolbar.centerYAnchor],
        [self.webForwardButton.leadingAnchor constraintEqualToAnchor:self.webBackButton.trailingAnchor constant:4],
        [self.webForwardButton.centerYAnchor constraintEqualToAnchor:self.webToolbar.centerYAnchor],
        [webReloadBtn.leadingAnchor constraintEqualToAnchor:self.webForwardButton.trailingAnchor constant:4],
        [webReloadBtn.centerYAnchor constraintEqualToAnchor:self.webToolbar.centerYAnchor],
        [webHomeBtn.leadingAnchor constraintEqualToAnchor:webReloadBtn.trailingAnchor constant:4],
        [webHomeBtn.centerYAnchor constraintEqualToAnchor:self.webToolbar.centerYAnchor],

        [self.nexusKeyButton.trailingAnchor constraintEqualToAnchor:self.webToolbar.trailingAnchor constant:-8],
        [self.nexusKeyButton.centerYAnchor constraintEqualToAnchor:self.webToolbar.centerYAnchor],
        [self.webHostButton.leadingAnchor constraintEqualToAnchor:webHomeBtn.trailingAnchor constant:8],
        [self.webHostButton.trailingAnchor constraintLessThanOrEqualToAnchor:self.nexusKeyButton.leadingAnchor constant:-8],
        [self.webHostButton.centerYAnchor constraintEqualToAnchor:self.webToolbar.centerYAnchor],

        [self.webLoadProgress.topAnchor constraintEqualToAnchor:self.webToolbar.bottomAnchor],
        [self.webLoadProgress.leadingAnchor constraintEqualToAnchor:self.nexusContainer.leadingAnchor],
        [self.webLoadProgress.trailingAnchor constraintEqualToAnchor:self.nexusContainer.trailingAnchor],

        [self.seBannerView.topAnchor constraintEqualToAnchor:self.webToolbar.bottomAnchor],
        [self.seBannerView.leadingAnchor constraintEqualToAnchor:self.nexusContainer.leadingAnchor],
        [self.seBannerView.trailingAnchor constraintEqualToAnchor:self.nexusContainer.trailingAnchor],
        [self.seBannerView.heightAnchor constraintEqualToConstant:(compact ? 34 : 40)],
        [seLabel.leadingAnchor constraintEqualToAnchor:self.seBannerView.leadingAnchor constant:12],
        [seLabel.centerYAnchor constraintEqualToAnchor:self.seBannerView.centerYAnchor],
        [switchLEBtn.trailingAnchor constraintEqualToAnchor:self.seBannerView.trailingAnchor constant:-10],
        [switchLEBtn.centerYAnchor constraintEqualToAnchor:self.seBannerView.centerYAnchor],
        [seLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchLEBtn.leadingAnchor constant:-8],
    ]];

    // ---- Shared Floating Download / Install Progress Card ----
    self.transferCard = [UIView new];
    self.transferCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.transferCard.backgroundColor = [MO2CardColor() colorWithAlphaComponent:0.96];
    self.transferCard.layer.cornerRadius = 14;
    self.transferCard.layer.borderWidth = 1.0;
    self.transferCard.layer.borderColor = MO2GoldColor().CGColor;
    self.transferCard.hidden = YES;
    [self.view addSubview:self.transferCard];

    self.transferTitleLabel = [UILabel new];
    self.transferTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.transferTitleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    self.transferTitleLabel.textColor = UIColor.whiteColor;
    [self.transferCard addSubview:self.transferTitleLabel];

    self.transferDetailLabel = [UILabel new];
    self.transferDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.transferDetailLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.transferDetailLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    [self.transferCard addSubview:self.transferDetailLabel];

    self.transferProgressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.transferProgressView.translatesAutoresizingMaskIntoConstraints = NO;
    self.transferProgressView.progressTintColor = MO2GoldColor();
    self.transferProgressView.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    [self.transferCard addSubview:self.transferProgressView];

    self.transferActionButton = [self makeToolbarPillWithTitle:@"Cancel" symbol:nil gold:NO action:@selector(transferActionTapped)];
    [self.transferCard addSubview:self.transferActionButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.transferCard.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.transferCard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.transferCard.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:(compact ? -6 : -10)],

        [self.transferActionButton.trailingAnchor constraintEqualToAnchor:self.transferCard.trailingAnchor constant:-12],
        [self.transferActionButton.centerYAnchor constraintEqualToAnchor:self.transferCard.centerYAnchor],

        [self.transferTitleLabel.topAnchor constraintEqualToAnchor:self.transferCard.topAnchor constant:10],
        [self.transferTitleLabel.leadingAnchor constraintEqualToAnchor:self.transferCard.leadingAnchor constant:14],
        [self.transferTitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.transferActionButton.leadingAnchor constant:-10],

        [self.transferDetailLabel.topAnchor constraintEqualToAnchor:self.transferTitleLabel.bottomAnchor constant:2],
        [self.transferDetailLabel.leadingAnchor constraintEqualToAnchor:self.transferTitleLabel.leadingAnchor],
        [self.transferDetailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.transferActionButton.leadingAnchor constant:-10],

        [self.transferProgressView.topAnchor constraintEqualToAnchor:self.transferDetailLabel.bottomAnchor constant:6],
        [self.transferProgressView.leadingAnchor constraintEqualToAnchor:self.transferTitleLabel.leadingAnchor],
        [self.transferProgressView.trailingAnchor constraintEqualToAnchor:self.transferActionButton.leadingAnchor constant:-12],
        [self.transferProgressView.bottomAnchor constraintEqualToAnchor:self.transferCard.bottomAnchor constant:-10],
    ]];

    [self updateNexusKeyButtonAppearance];
}

#pragma mark - Tab Switching & Refresh

- (void)ensureWebViewCreated {
    if (self.webView || !self.nexusContainer || !self.webToolbar) return;
    WKWebViewConfiguration *wkCfg = [[WKWebViewConfiguration alloc] init];
    wkCfg.websiteDataStore = WKWebsiteDataStore.defaultDataStore;
    wkCfg.allowsInlineMediaPlayback = YES;
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:wkCfg];
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    self.webView.allowsBackForwardNavigationGestures = YES;
    self.webView.backgroundColor = MO2BgColor();
    [self.webView addObserver:self forKeyPath:@"estimatedProgress" options:NSKeyValueObservingOptionNew context:NULL];
    [self.nexusContainer insertSubview:self.webView belowSubview:self.seBannerView];
    [NSLayoutConstraint activateConstraints:@[
        [self.webView.topAnchor constraintEqualToAnchor:self.webToolbar.bottomAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.nexusContainer.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.nexusContainer.trailingAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.nexusContainer.bottomAnchor],
    ]];
}

- (void)teardownWebView {
    if (!self.webView) return;
    [self.webView stopLoading];
    self.webView.navigationDelegate = nil;
    self.webView.UIDelegate = nil;
    [self.webView removeObserver:self forKeyPath:@"estimatedProgress"];
    [self.webView removeFromSuperview];
    self.webView = nil;
    self.webLoadProgress.hidden = YES;
    self.webLoadProgress.progress = 0.0f;
}

- (void)closeTapped {
    [self.downloadProgressTimer invalidate];
    self.downloadProgressTimer = nil;
    [self teardownWebView];
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onDismiss) self.onDismiss();
    }];
}

- (void)tabChanged:(UISegmentedControl *)sender {
    [self switchToTab:sender.selectedSegmentIndex];
}

- (void)switchToTab:(NSInteger)idx {
    self.modeSegment.selectedSegmentIndex = idx;
    self.modsContainer.hidden = (idx != 0);
    self.pluginsContainer.hidden = (idx != 1);
    self.nexusContainer.hidden = (idx != 2);
    if (idx == 2) {
        [self ensureWebViewCreated];
        if (!self.webView.URL) {
            [self loadNexusURLString:@"https://www.nexusmods.com/skyrim"];
        }
    }
}

- (void)openNexusTabTapped {
    [self switchToTab:2];
}

- (void)refreshAllLists {
    NSUInteger modCount = self.modManager.mods.count;
    NSUInteger enabledMods = self.modManager.enabledModCount;
    self.modsSummaryLabel.text = [NSString stringWithFormat:@"%lu enabled · %lu total · VFS %@",
                                  (unsigned long)enabledMods,
                                  (unsigned long)modCount,
                                  enabledMods > 0 ? @"Active" : @"Standby"];
    self.modsEmptyView.hidden = (modCount > 0);
    self.modsTableView.hidden = (modCount == 0);
    [self.modsTableView reloadData];

    NSUInteger plugTotal = self.modManager.plugins.count;
    NSUInteger plugEnabled = self.modManager.enabledPluginCount;
    self.pluginsSummaryLabel.text = [NSString stringWithFormat:@"%lu / %lu plugins active",
                                     (unsigned long)plugEnabled,
                                     (unsigned long)plugTotal];
    [self.pluginsTableView reloadData];

    BOOL skseReady = [self.modManager hasSKSEScriptsInstalled];
    if (skseReady) {
        self.skseStatusBanner.backgroundColor = [UIColor colorWithRed:0.10 green:0.19 blue:0.15 alpha:1.0];
        self.skseStatusIcon.image = [UIImage systemImageNamed:@"checkmark.seal.fill"];
        self.skseStatusIcon.tintColor = [UIColor colorWithRed:0.42 green:0.88 blue:0.56 alpha:1.0];
        self.skseStatusLabel.text = @"SKSE 1.7.3 Active · Native Runtime + Official Scripts Ready";
        self.skseStatusLabel.textColor = [UIColor colorWithRed:0.68 green:0.95 blue:0.76 alpha:1.0];
        self.skseInstallButton.hidden = YES;
    } else {
        self.skseStatusBanner.backgroundColor = [UIColor colorWithRed:0.14 green:0.17 blue:0.25 alpha:1.0];
        self.skseStatusIcon.image = [UIImage systemImageNamed:@"bolt.shield.fill"];
        self.skseStatusIcon.tintColor = MO2GoldColor();
        self.skseStatusLabel.text = @"SKSE 1.7.3 Runtime Built-In · Tap to Install Official Scripts";
        self.skseStatusLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
        self.skseInstallButton.hidden = NO;
    }

    BOOL packReady = [self.modManager hasLatestSKSEPluginPackInstalled];
    NSString *packVer = [FNVModManager bundledSKSEPluginPackVersion];
    if (packReady) {
        self.pluginPackBanner.backgroundColor = [UIColor colorWithRed:0.10 green:0.18 blue:0.15 alpha:1.0];
        self.pluginPackIcon.image = [UIImage systemImageNamed:@"checkmark.seal.fill"];
        self.pluginPackIcon.tintColor = [UIColor colorWithRed:0.42 green:0.88 blue:0.56 alpha:1.0];
        self.pluginPackLabel.text = [NSString stringWithFormat:@"Native Plugin Pack v%@ Ready · ConsoleUtil · FISS · Mfg · PapyrusUtil · JContainers", packVer];
        self.pluginPackLabel.textColor = [UIColor colorWithRed:0.68 green:0.95 blue:0.76 alpha:1.0];
        self.pluginPackInstallButton.hidden = YES;
    } else {
        BOOL hasOlderPack = NO;
        for (FNVModEntry *m in self.modManager.mods) {
            if ([m.name isEqualToString:@"SKSE Native Plugin Pack"]) { hasOlderPack = YES; break; }
        }
        self.pluginPackBanner.backgroundColor = [UIColor colorWithRed:0.13 green:0.16 blue:0.24 alpha:1.0];
        self.pluginPackIcon.image = [UIImage systemImageNamed:@"shippingbox.fill"];
        self.pluginPackIcon.tintColor = MO2GoldColor();
        self.pluginPackLabel.text = [NSString stringWithFormat:@"Native Plugin Pack v%@ · ConsoleUtil · FISS · Mfg · PapyrusUtil · JContainers", packVer];
        self.pluginPackLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
        UIButtonConfiguration *pcfg = self.pluginPackInstallButton.configuration;
        pcfg.title = hasOlderPack ? @"Update Pack" : @"Install Pack";
        self.pluginPackInstallButton.configuration = pcfg;
        self.pluginPackInstallButton.hidden = NO;
    }
}

- (void)installPluginPackTapped {
    __weak typeof(self) weakSelf = self;
    [self showTransferWithTitle:@"Installing SKSE Native Plugin Pack..."
                         detail:@"ConsoleUtil · FISS · MfgConsole · PapyrusUtil · JContainers"
                       progress:0.35f
                    actionTitle:@"Cancel"];
    [self.modManager installBundledSKSEPluginPackWithCompletion:^(FNVModEntry * _Nullable mod, NSError * _Nullable error) {
        FNVModOrganizerViewController *s = weakSelf;
        if (!s) return;
        [s hideTransferCard];
        if (error || !mod) {
            [s presentSimpleAlertWithTitle:@"Install Failed"
                                   message:error.localizedDescription ?: @"Could not install SKSE Native Plugin Pack."];
            return;
        }
        [s refreshAllLists];
        [s presentSimpleAlertWithTitle:[NSString stringWithFormat:@"Native Plugin Pack v%@ Installed", [FNVModManager bundledSKSEPluginPackVersion]]
                               message:@"Built-in native support enabled for:\n• ConsoleUtil v3\n• FISS v1.21 (XML presets + FISS.esp)\n• Mfg Console v1.1\n• PapyrusUtil v3.3 (StorageUtil, JsonUtil, MiscUtil, ActorUtil)\n• JContainers v3.3 (JMap, JArray, JValue, JDB, JFormDB, JString)"];
    }];
}

- (void)installSKSEScriptsTapped {
    if (self.activeWKDownload || self.activeURLDownloadTask) {
        [self presentSimpleAlertWithTitle:@"Download In Progress"
                               message:@"Wait for the current download to finish or cancel it before installing SKSE scripts."];
        return;
    }
    NSURL *skseURL = [NSURL URLWithString:@"https://skse.silverlock.org/beta/skse_1_07_03.7z"];
    self.pendingSKSEScriptsInstall = YES;
    self.pendingModName = @"SKSE 1.7.3 Scripts";
    self.pendingModVersion = @"1.7.3";
    [self showTransferWithTitle:@"Downloading SKSE 1.7.3 Scripts..."
                         detail:@"Connecting to skse.silverlock.org (HTTPS)..."
                       progress:0.0f
                    actionTitle:@"Cancel"];
    [self startURLDownloadFromMirror:skseURL nexusModID:0 nexusFileID:0];
}

- (void)updateNexusKeyButtonAppearance {
    BOOL has = [FNVNexusAPI hasAPIKey];
    UIButtonConfiguration *cfg = self.nexusKeyButton.configuration;
    cfg.baseBackgroundColor = has ? MO2GoldColor() : MO2SurfaceColor();
    cfg.baseForegroundColor = has ? UIColor.blackColor : UIColor.whiteColor;
    self.nexusKeyButton.configuration = cfg;
}

#pragma mark - Mods & Plugins Toolbar Actions

- (void)toggleModsEditTapped {
    BOOL next = !self.modsTableView.editing;
    [self.modsTableView setEditing:next animated:YES];
    UIButtonConfiguration *cfg = self.modsReorderButton.configuration;
    cfg.title = next ? @"Done" : @"Reorder";
    cfg.baseBackgroundColor = next ? MO2GoldColor() : MO2SurfaceColor();
    cfg.baseForegroundColor = next ? UIColor.blackColor : UIColor.whiteColor;
    self.modsReorderButton.configuration = cfg;
}

- (void)togglePluginsEditTapped {
    BOOL next = !self.pluginsTableView.editing;
    [self.pluginsTableView setEditing:next animated:YES];
    UIButtonConfiguration *cfg = self.pluginsReorderButton.configuration;
    cfg.title = next ? @"Done" : @"Reorder";
    cfg.baseBackgroundColor = next ? MO2GoldColor() : MO2SurfaceColor();
    cfg.baseForegroundColor = next ? UIColor.blackColor : UIColor.whiteColor;
    self.pluginsReorderButton.configuration = cfg;
}

- (void)autoSortPluginsTapped {
    [self.modManager autoSortPlugins];
    [self refreshAllLists];
}

- (void)importArchiveTapped {
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    [types addObject:UTTypeZIP];
    UTType *sevenZ = [UTType typeWithFilenameExtension:@"7z"];
    if (sevenZ) [types addObject:sevenZ];
    UTType *rar = [UTType typeWithFilenameExtension:@"rar"];
    if (rar) [types addObject:rar];
    [types addObject:UTTypeArchive];
    [types addObject:UTTypeData];

    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSString *defaultName = url.URLByDeletingPathExtension.lastPathComponent ?: @"Imported Mod";
    [self inspectAndInstallArchiveAtURL:url
                          suggestedName:defaultName
                             nexusModID:0
                            nexusFileID:0
                                version:@"1.0"
                   cleanupArchiveAfter:YES];
}

#pragma mark - TableView Data Source & Delegate (Mods & Plugins)

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)section;
    if (tableView == self.modsTableView) return (NSInteger)self.modManager.mods.count;
    return (NSInteger)self.modManager.plugins.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)section;
    if (tableView == self.modsTableView) {
        return @"Mod Priority Order (Bottom / Higher # Wins Conflicts)";
    }
    return @"Load Order (Masters .esm -> Plugins .esp)";
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    (void)tableView; (void)section;
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        ((UITableViewHeaderFooterView *)view).textLabel.textColor = MO2GoldColor();
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView == self.modsTableView) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mo2ModCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"mo2ModCell"];
            cell.backgroundColor = MO2CardColor();
            cell.textLabel.textColor = UIColor.whiteColor;
            cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
            cell.detailTextLabel.numberOfLines = 2;
        }
        FNVModEntry *m = self.modManager.mods[(NSUInteger)indexPath.row];
        NSString *conflictPart = @"";
        if (m.overwritesCount > 0 || m.overwrittenByCount > 0) {
            conflictPart = [NSString stringWithFormat:@" · +%lu / -%lu",
                            (unsigned long)m.overwritesCount,
                            (unsigned long)m.overwrittenByCount];
        }
        NSString *nexusPart = m.nexusModID > 0 ? [NSString stringWithFormat:@" · Nexus #%ld", (long)m.nexusModID] : @"";
        NSString *plugPart = m.plugins.count ? [NSString stringWithFormat:@" · %lu plugin%s", (unsigned long)m.plugins.count, m.plugins.count == 1 ? "" : "s"] : @"";
        NSString *warnPart = m.seCompatibilityWarning.length ? @" · ⚠️ Compatibility check" : @"";

        cell.textLabel.text = [NSString stringWithFormat:@"#%lu  %@", (unsigned long)(indexPath.row + 1), m.name];
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        cell.textLabel.textColor = m.enabled ? UIColor.whiteColor : [UIColor colorWithWhite:0.50 alpha:1.0];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@%@%@ · %lu files (%@)%@%@",
                                     m.version, nexusPart, plugPart, (unsigned long)m.fileCount,
                                     FormatByteCount(m.totalBytes), conflictPart, warnPart];
        cell.detailTextLabel.textColor = m.seCompatibilityWarning.length ? MO2RedColor() : [UIColor colorWithWhite:0.68 alpha:1.0];

        UISwitch *sw = [UISwitch new];
        sw.on = m.enabled;
        sw.onTintColor = MO2GoldColor();
        sw.tag = indexPath.row;
        [sw addTarget:self action:@selector(modSwitchToggled:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    } else {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mo2PlugCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"mo2PlugCell"];
            cell.backgroundColor = MO2CardColor();
            cell.textLabel.textColor = UIColor.whiteColor;
            cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
            cell.detailTextLabel.numberOfLines = 2;
        }
        FNVPluginEntry *pe = self.modManager.plugins[(NSUInteger)indexPath.row];
        NSString *slot = [NSString stringWithFormat:@"%02lX", (unsigned long)indexPath.row];
        NSString *kind = pe.isMaster ? @"ESM" : @"ESP";
        cell.textLabel.text = [NSString stringWithFormat:@"[%@]  %@  (%@)", slot, pe.filename, kind];
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14 weight:(pe.isMaster ? UIFontWeightBold : UIFontWeightMedium)];
        cell.textLabel.textColor = pe.enabled
            ? (pe.isMaster ? MO2GoldColor() : UIColor.whiteColor)
            : [UIColor colorWithWhite:0.50 alpha:1.0];

        if (pe.missingMasters.count > 0) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"⚠️ Missing/late master: %@",
                                         [pe.missingMasters componentsJoinedByString:@", "]];
            cell.detailTextLabel.textColor = MO2RedColor();
        } else {
            cell.detailTextLabel.text = pe.sourceModName ?: @"Vanilla Skyrim";
            cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
        }

        UISwitch *sw = [UISwitch new];
        sw.on = pe.enabled;
        sw.enabled = !pe.isLocked;
        sw.onTintColor = MO2GoldColor();
        sw.tag = indexPath.row;
        [sw addTarget:self action:@selector(pluginSwitchToggled:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }
}

- (void)modSwitchToggled:(UISwitch *)sender {
    if (sender.tag < 0 || (NSUInteger)sender.tag >= self.modManager.mods.count) return;
    [self.modManager setModAtIndex:(NSUInteger)sender.tag enabled:sender.on];
    [self refreshAllLists];
}

- (void)pluginSwitchToggled:(UISwitch *)sender {
    if (sender.tag < 0 || (NSUInteger)sender.tag >= self.modManager.plugins.count) return;
    [self.modManager setPluginAtIndex:(NSUInteger)sender.tag enabled:sender.on];
    [self refreshAllLists];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (tableView != self.modsTableView) return;
    if ((NSUInteger)indexPath.row >= self.modManager.mods.count) return;
    FNVModEntry *m = self.modManager.mods[(NSUInteger)indexPath.row];
    FNVModDetailViewController *detail = [[FNVModDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    detail.modManager = self.modManager;
    detail.modID = m.modID;
    __weak typeof(self) weakSelf = self;
    detail.onMutated = ^{
        [weakSelf refreshAllLists];
    };
    detail.onOpenNexus = ^(NSInteger nexusModID) {
        [weakSelf switchToTab:2];
        [weakSelf loadNexusURLString:[NSString stringWithFormat:@"https://www.nexusmods.com/skyrim/mods/%ld", (long)nexusModID]];
    };
    [self.navigationController pushViewController:detail animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView == self.pluginsTableView) {
        FNVPluginEntry *pe = self.modManager.plugins[(NSUInteger)indexPath.row];
        return ![pe.filename.lowercaseString isEqualToString:@"skyrim.esm"];
    }
    return YES;
}

- (NSIndexPath *)tableView:(UITableView *)tableView
targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath
       toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    if (tableView == self.pluginsTableView) {
        FNVPluginEntry *src = self.modManager.plugins[(NSUInteger)sourceIndexPath.row];
        FNVPluginEntry *dst = self.modManager.plugins[(NSUInteger)proposedDestinationIndexPath.row];
        if (src.isMaster != dst.isMaster || [dst.filename.lowercaseString isEqualToString:@"skyrim.esm"]) {
            return sourceIndexPath;
        }
    }
    return proposedDestinationIndexPath;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath toIndexPath:(NSIndexPath *)destinationIndexPath {
    if (tableView == self.modsTableView) {
        [self.modManager moveModFromIndex:(NSUInteger)sourceIndexPath.row toIndex:(NSUInteger)destinationIndexPath.row];
    } else {
        [self.modManager movePluginFromIndex:(NSUInteger)sourceIndexPath.row toIndex:(NSUInteger)destinationIndexPath.row];
    }
    [self refreshAllLists];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)indexPath;
    return (tableView == self.modsTableView) ? UITableViewCellEditingStyleDelete : UITableViewCellEditingStyleNone;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView == self.modsTableView && editingStyle == UITableViewCellEditingStyleDelete) {
        [self.modManager uninstallModAtIndex:(NSUInteger)indexPath.row error:NULL];
        [self refreshAllLists];
    }
}

#pragma mark - Nexus Browser Toolbar & Navigation

- (void)loadNexusURLString:(NSString *)urlStr {
    [self ensureWebViewCreated];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (url) [self.webView loadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)webBackTapped    { if (self.webView.canGoBack) [self.webView goBack]; }
- (void)webForwardTapped { if (self.webView.canGoForward) [self.webView goForward]; }
- (void)webReloadTapped  { [self.webView reload]; }
- (void)webHomeTapped    { [self loadNexusURLString:@"https://www.nexusmods.com/skyrim"]; }

- (void)webAddressTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Go to URL or Search"
                                                                   message:@"Enter a Nexus Mods URL or search keyword for Skyrim (2011):"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.webView.URL.absoluteString ?: @"https://www.nexusmods.com/skyrim";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Go" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        (void)a;
        NSString *raw = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        if (!raw.length) return;
        if ([raw containsString:@"."]) {
            if (![raw hasPrefix:@"http://"] && ![raw hasPrefix:@"https://"]) {
                raw = [@"https://" stringByAppendingString:raw];
            }
            [self loadNexusURLString:raw];
        } else {
            NSString *q = [raw stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet] ?: raw;
            [self loadNexusURLString:[NSString stringWithFormat:@"https://www.nexusmods.com/skyrim/search/?gsearch=%@&gsearchtype=mods", q]];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)nexusAPIKeyTapped {
    BOOL has = [FNVNexusAPI hasAPIKey];
    NSString *msg = has
        ? @"You sign in directly on nexusmods.com inside Safari's sandboxed WebView — SKYgame never sees or stores your Nexus password.\n\nYour optional Personal API Key (for 1-click NXM downloads) is stored only in the device-only iOS Keychain."
        : @"You sign in directly on nexusmods.com inside Apple's WKWebView — SKYgame never sees or stores your Nexus password.\n\nOptional: paste a Nexus Personal API key for 1-click NXM links (Manual Downloads always work without a key).";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Nexus Account & API Key"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = has ? @"Enter new API key to replace" : @"Paste optional Personal API key";
        tf.secureTextEntry = YES;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Sign Out & Clear Browser Data" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        (void)a;
        [FNVNexusAPI clearAPIKey];
        [self updateNexusKeyButtonAppearance];
        NSSet<NSString *> *types = WKWebsiteDataStore.allWebsiteDataTypes;
        [WKWebsiteDataStore.defaultDataStore removeDataOfTypes:types
                                                 modifiedSince:NSDate.distantPast
                                             completionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                [self loadNexusURLString:@"https://www.nexusmods.com/skyrim"];
            });
        }];
    }]];
    if (has) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Clear Saved API Key" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            (void)a;
            [FNVNexusAPI clearAPIKey];
            [self updateNexusKeyButtonAppearance];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Save API Key" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        (void)a;
        NSString *key = alert.textFields.firstObject.text ?: @"";
        if (key.length) {
            [FNVNexusAPI saveAPIKey:key];
            [self updateNexusKeyButtonAppearance];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    (void)change; (void)context;
    if (object == self.webView && [keyPath isEqualToString:@"estimatedProgress"]) {
        double p = self.webView.estimatedProgress;
        self.webLoadProgress.progress = (float)p;
        self.webLoadProgress.hidden = (p >= 1.0 || p <= 0.0);
    } else if (object == self.observedDownloadProgress &&
               ([keyPath isEqualToString:@"fractionCompleted"] || [keyPath isEqualToString:@"completedUnitCount"])) {
        if (NSThread.isMainThread) {
            [self refreshDownloadProgressUI];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshDownloadProgressUI];
            });
        }
    }
}

- (void)updateBrowserChromeForURL:(NSURL *)url {
    self.webBackButton.enabled = self.webView.canGoBack;
    self.webForwardButton.enabled = self.webView.canGoForward;
    NSString *titleText = url.host ?: @"nexusmods.com";
    if ([url.path containsString:@"/mods/"]) {
        NSString *docTitle = self.webView.title;
        if (docTitle.length) {
            NSString *clean = [[docTitle stringByReplacingOccurrencesOfString:@" at Skyrim Nexus - Mods and Community" withString:@""]
                               stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (clean.length) titleText = clean;
        }
    }
    UIButtonConfiguration *cfg = self.webHostButton.configuration;
    cfg.title = titleText.length > 36 ? [[titleText substringToIndex:35] stringByAppendingString:@"…"] : titleText;
    self.webHostButton.configuration = cfg;

    BOOL isSSE = [url.absoluteString.lowercaseString containsString:@"skyrimspecialedition"];
    self.seBannerView.hidden = !isSSE;
}

- (void)capturePageModContextFromWebView {
    NSString *urlStr = self.webView.URL.absoluteString ?: @"";
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"/mods/(\\d+)" options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:urlStr options:0 range:NSMakeRange(0, urlStr.length)];
    self.pendingNexusModID = (m && m.numberOfRanges > 1) ? [[urlStr substringWithRange:[m rangeAtIndex:1]] integerValue] : 0;

    NSString *title = self.webView.title ?: @"";
    title = [title stringByReplacingOccurrencesOfString:@" at Skyrim Nexus - Mods and Community" withString:@""];
    title = [title stringByReplacingOccurrencesOfString:@" - File" withString:@""];
    self.pendingModName = [title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    self.pendingModVersion = @"1.0";
}

#pragma mark - WKNavigationDelegate, WKUIDelegate & Archive Interception

static BOOL IsArchiveFilenameOrMIME(NSString * _Nullable filename, NSString * _Nullable mime, NSURL * _Nullable url) {
    NSArray<NSString *> *exts = @[@"zip", @"7z", @"rar"];
    if (filename.length && [exts containsObject:filename.pathExtension.lowercaseString]) return YES;
    if (url.pathExtension.length && [exts containsObject:url.pathExtension.lowercaseString]) return YES;
    NSString *m = mime.lowercaseString ?: @"";
    if ([m containsString:@"zip"] || [m containsString:@"7z"] || [m containsString:@"rar"] ||
        [m containsString:@"octet-stream"] || [m containsString:@"x-compressed"]) {
        return YES;
    }
    NSString *u = url.absoluteString.lowercaseString ?: @"";
    if ([u containsString:@"cf-files.nexusmods.com"] || [u containsString:@"supporter-files.nexus-cdn.com"] ||
        [u containsString:@"files.nexus-cdn.com"]) {
        if (![m hasPrefix:@"text/"]) return YES;
    }
    return NO;
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSURL *url = navigationAction.request.URL;
    if ([url.scheme caseInsensitiveCompare:@"nxm"] == NSOrderedSame) {
        decisionHandler(WKNavigationActionPolicyCancel);
        [self handleIncomingNXMURL:url];
        return;
    }
    if (IsArchiveFilenameOrMIME(nil, nil, url)) {
        if ([url.scheme.lowercaseString isEqualToString:@"https"]) {
            [self capturePageModContextFromWebView];
            decisionHandler(WKNavigationActionPolicyDownload);
        } else {
            decisionHandler(WKNavigationActionPolicyCancel);
            [self presentSimpleAlertWithTitle:@"Insecure Download Blocked"
                                   message:@"Only encrypted HTTPS mod downloads are permitted."];
        }
        return;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    (void)webView;
    NSHTTPURLResponse *http = [navigationResponse.response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse *)navigationResponse.response : nil;
    NSString *disp = http.allHeaderFields[@"Content-Disposition"];
    BOOL isAttach = [disp.lowercaseString containsString:@"attachment"];
    if (!navigationResponse.canShowMIMEType || isAttach ||
        IsArchiveFilenameOrMIME(navigationResponse.response.suggestedFilename, navigationResponse.response.MIMEType, navigationResponse.response.URL)) {
        [self capturePageModContextFromWebView];
        decisionHandler(WKNavigationResponsePolicyDownload);
        return;
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)navigation;
    [self updateBrowserChromeForURL:webView.URL];
}

- (void)webView:(WKWebView *)webView navigationAction:(WKNavigationAction *)navigationAction didBecomeDownload:(WKDownload *)download {
    (void)webView; (void)navigationAction;
    [self attachDownload:download];
}

- (void)webView:(WKWebView *)webView navigationResponse:(WKNavigationResponse *)navigationResponse didBecomeDownload:(WKDownload *)download {
    (void)webView; (void)navigationResponse;
    [self attachDownload:download];
}

- (nullable WKWebView *)webView:(WKWebView *)webView
 createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
            forNavigationAction:(WKNavigationAction *)navigationAction
                 windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)configuration; (void)windowFeatures;
    // Open target="_blank" links in the same browser pane.
    if (!navigationAction.targetFrame.isMainFrame && navigationAction.request.URL) {
        [webView loadRequest:navigationAction.request];
    }
    return nil;
}

#pragma mark - Downloads (WKDownload + NXM URLSession)

- (void)showTransferWithTitle:(NSString *)title detail:(NSString *)detail progress:(float)frac actionTitle:(NSString *)btnTitle {
    self.transferCard.hidden = NO;
    self.transferTitleLabel.text = title ?: @"";
    self.transferDetailLabel.text = detail ?: @"";
    self.transferProgressView.progress = MIN(1.0f, MAX(0.0f, frac));
    UIButtonConfiguration *cfg = self.transferActionButton.configuration;
    cfg.title = btnTitle ?: @"Cancel";
    cfg.baseBackgroundColor = [btnTitle isEqualToString:@"View in Mods"] ? MO2GoldColor() : MO2SurfaceColor();
    cfg.baseForegroundColor = [btnTitle isEqualToString:@"View in Mods"] ? UIColor.blackColor : UIColor.whiteColor;
    self.transferActionButton.configuration = cfg;
}

- (void)hideTransferCard {
    self.transferCard.hidden = YES;
}

- (void)stopObservingDownloadProgress {
    if (self.observedDownloadProgress) {
        [self.observedDownloadProgress removeObserver:self forKeyPath:@"fractionCompleted"];
        [self.observedDownloadProgress removeObserver:self forKeyPath:@"completedUnitCount"];
        self.observedDownloadProgress = nil;
    }
}

- (void)transferActionTapped {
    NSString *title = self.transferActionButton.configuration.title;
    if ([title isEqualToString:@"View in Mods"]) {
        [self hideTransferCard];
        [self switchToTab:0];
        return;
    }
    [self stopObservingDownloadProgress];
    if (self.activeWKDownload) {
        [self.activeWKDownload cancel:^(NSData *resumeData) { (void)resumeData; }];
        self.activeWKDownload = nil;
    }
    if (self.activeURLDownloadTask) {
        [self.activeURLDownloadTask cancel];
        self.activeURLDownloadTask = nil;
    }
    [self.downloadProgressTimer invalidate];
    self.downloadProgressTimer = nil;
    if (self.activeDownloadDestURL) {
        [NSFileManager.defaultManager removeItemAtURL:self.activeDownloadDestURL error:NULL];
        self.activeDownloadDestURL = nil;
    }
    self.activeDownloadExpectedBytes = 0;
    self.pendingSKSEScriptsInstall = NO;
    [self hideTransferCard];
}

- (void)attachDownload:(WKDownload *)download {
    if (self.activeWKDownload || self.activeURLDownloadTask) {
        [download cancel:^(NSData *d) { (void)d; }];
        return;
    }
    [self stopObservingDownloadProgress];
    self.activeDownloadExpectedBytes = 0;
    self.activeWKDownload = download;
    download.delegate = self;
    if (download.progress) {
        self.observedDownloadProgress = download.progress;
        [self.observedDownloadProgress addObserver:self forKeyPath:@"fractionCompleted" options:0 context:NULL];
        [self.observedDownloadProgress addObserver:self forKeyPath:@"completedUnitCount" options:0 context:NULL];
    }
    [self showTransferWithTitle:@"Starting Mod Download..." detail:@"Contacting Nexus CDN..." progress:0.0f actionTitle:@"Cancel"];
    [self startDownloadProgressTimer];
}

- (void)refreshDownloadProgressUI {
    if (!self.activeWKDownload && !self.activeURLDownloadTask) return;
    int64_t doneBytes = 0;
    int64_t totalBytes = 0;
    int64_t pct = 0;

    if (self.activeURLDownloadTask) {
        doneBytes = self.activeURLDownloadTask.countOfBytesReceived;
        totalBytes = self.activeURLDownloadTask.countOfBytesExpectedToReceive;
        if (totalBytes <= 0 && self.activeURLDownloadTask.response.expectedContentLength > 0) {
            totalBytes = self.activeURLDownloadTask.response.expectedContentLength;
        }
    } else if (self.activeWKDownload) {
        int64_t diskBytes = 0;
        if (self.activeDownloadDestURL) {
            struct stat st;
            if (stat(self.activeDownloadDestURL.fileSystemRepresentation, &st) == 0 && st.st_size > 0) {
                diskBytes = (int64_t)st.st_size;
            }
        }
        NSProgress *prog = self.activeWKDownload.progress;
        int64_t progDone = prog ? prog.completedUnitCount : 0;
        int64_t progTot  = prog ? prog.totalUnitCount : 0;
        double frac      = prog ? prog.fractionCompleted : 0.0;

        totalBytes = (self.activeDownloadExpectedBytes > 0)
            ? self.activeDownloadExpectedBytes
            : ((progTot > 100) ? progTot : 0);

        if (progTot > 100 && progDone > 0) {
            doneBytes = MAX(diskBytes, progDone);
        } else if (diskBytes > 0) {
            doneBytes = diskBytes;
        } else if (totalBytes > 0 && frac > 0.0 && frac <= 1.0) {
            doneBytes = (int64_t)(frac * (double)totalBytes);
        }
        if (totalBytes == 0 && doneBytes == 0 && progTot == 100 && progDone > 0) {
            pct = progDone;
        }
    }

    NSString *name = self.pendingModName.length ? self.pendingModName : @"Mod Archive";
    NSString *title = [NSString stringWithFormat:@"Downloading %@", name];
    if (totalBytes > 0) {
        float f = (float)MIN(1.0, MAX(0.0, (double)doneBytes / (double)totalBytes));
        NSString *detail = [NSString stringWithFormat:@"%@ / %@ (%d%%)",
                            FormatByteCount((uint64_t)MAX(0, doneBytes)),
                            FormatByteCount((uint64_t)totalBytes),
                            (int)llround(f * 100.0f)];
        [self showTransferWithTitle:title detail:detail progress:f actionTitle:@"Cancel"];
    } else if (doneBytes > 0) {
        [self showTransferWithTitle:title
                             detail:[NSString stringWithFormat:@"%@ downloaded...", FormatByteCount((uint64_t)doneBytes)]
                           progress:0.0f
                        actionTitle:@"Cancel"];
    } else if (pct > 0) {
        [self showTransferWithTitle:title
                             detail:[NSString stringWithFormat:@"%lld%%", pct]
                           progress:(float)MIN(1.0, MAX(0.0, (double)pct / 100.0))
                        actionTitle:@"Cancel"];
    } else {
        [self showTransferWithTitle:title
                             detail:@"Downloading from Nexus CDN..."
                           progress:0.0f
                        actionTitle:@"Cancel"];
    }
}

- (void)startDownloadProgressTimer {
    [self.downloadProgressTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.downloadProgressTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf refreshDownloadProgressUI];
    }];
}

- (void)download:(WKDownload *)download
decideDestinationUsingResponse:(NSURLResponse *)response
suggestedFilename:(NSString *)suggestedFilename
completionHandler:(void (^)(NSURL * _Nullable))completionHandler {
    (void)download;
    NSString *safeName = suggestedFilename.lastPathComponent;
    if (!safeName.length) safeName = @"mod_archive.zip";
    NSString *destPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"skygame-dl-%@-%@",
                           [NSUUID.UUID.UUIDString substringToIndex:8], safeName]];
    NSURL *destURL = [NSURL fileURLWithPath:destPath];
    self.activeDownloadDestURL = destURL;
    self.activeDownloadExpectedBytes = (response.expectedContentLength > 0) ? response.expectedContentLength : 0;
    fprintf(stderr, "[mods] download started: %s (expected=%lld)\n",
            safeName.UTF8String, self.activeDownloadExpectedBytes);
    if (!self.pendingModName.length) {
        self.pendingModName = safeName.stringByDeletingPathExtension;
    }
    [self refreshDownloadProgressUI];
    completionHandler(destURL);
}

- (void)downloadDidFinish:(WKDownload *)download {
    (void)download;
    [self stopObservingDownloadProgress];
    [self.downloadProgressTimer invalidate];
    self.downloadProgressTimer = nil;
    self.activeWKDownload = nil;
    self.activeDownloadExpectedBytes = 0;
    NSURL *fileURL = self.activeDownloadDestURL;
    self.activeDownloadDestURL = nil;
    if (!fileURL) {
        [self hideTransferCard];
        return;
    }
    NSString *name = self.pendingModName.length ? self.pendingModName : fileURL.URLByDeletingPathExtension.lastPathComponent;
    NSInteger mID = self.pendingNexusModID;
    NSInteger fID = self.pendingNexusFileID;
    NSString *ver = self.pendingModVersion ?: @"1.0";
    self.pendingModName = nil;
    self.pendingNexusModID = 0;
    self.pendingNexusFileID = 0;
    self.pendingModVersion = nil;
    [self inspectAndInstallArchiveAtURL:fileURL suggestedName:name nexusModID:mID nexusFileID:fID version:ver cleanupArchiveAfter:YES];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    (void)download; (void)resumeData;
    [self stopObservingDownloadProgress];
    [self.downloadProgressTimer invalidate];
    self.downloadProgressTimer = nil;
    self.activeWKDownload = nil;
    self.activeDownloadExpectedBytes = 0;
    if (self.activeDownloadDestURL) {
        [NSFileManager.defaultManager removeItemAtURL:self.activeDownloadDestURL error:NULL];
        self.activeDownloadDestURL = nil;
    }
    [self hideTransferCard];
    [self presentSimpleAlertWithTitle:@"Download Failed" message:error.localizedDescription ?: @"Download did not complete."];
}

- (void)handleIncomingNXMURL:(NSURL *)url {
    FNVNexusNXMLink *link = [FNVNexusAPI parseNXMURL:url];
    if (!link) return;

    if (![link.gameDomain isEqualToString:@"skyrim"]) {
        NSString *msg = [link.gameDomain isEqualToString:@"skyrimspecialedition"]
            ? @"This link is for Skyrim Special Edition. SKYgame runs Skyrim (2011, Legendary Edition)."
            : [NSString stringWithFormat:@"Unsupported game \"%@\". Please download Skyrim (2011) mods.", link.gameDomain];
        [self presentSimpleAlertWithTitle:@"Wrong Skyrim Edition" message:msg];
        return;
    }

    if (![FNVNexusAPI hasAPIKey]) {
        [self switchToTab:2];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Mod Manager Download (NXM)"
                                                                       message:@"1-click NXM links require your optional Nexus Personal API key, or you can tap Manual Download → Slow Download right on the mod page (works free without any key)."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Open Mod Files Page" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            [self loadNexusURLString:[NSString stringWithFormat:@"https://www.nexusmods.com/skyrim/mods/%ld?tab=files", (long)link.modID]];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Enter API Key" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            [self nexusAPIKeyTapped];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [self showTransferWithTitle:@"Contacting Nexus Mods..." detail:[NSString stringWithFormat:@"Mod #%ld · File #%ld", (long)link.modID, (long)link.fileID] progress:0.0f actionTitle:@"Cancel"];
    __weak typeof(self) weakSelf = self;
    [FNVNexusAPI fetchModInfoForGame:link.gameDomain modID:link.modID completion:^(FNVNexusModInfo *info, NSError *infoErr) {
        (void)infoErr;
        FNVModOrganizerViewController *s = weakSelf;
        if (!s) return;
        s.pendingModName = info.name.length ? info.name : [NSString stringWithFormat:@"Nexus Mod #%ld", (long)link.modID];
        s.pendingModVersion = info.version.length ? info.version : @"1.0";
        s.pendingNexusModID = link.modID;
        s.pendingNexusFileID = link.fileID;
    }];

    [FNVNexusAPI fetchDownloadLinksForNXM:link completion:^(NSArray<NSURL *> *mirrors, NSError *error) {
        FNVModOrganizerViewController *s = weakSelf;
        if (!s) return;
        if (error || !mirrors.count) {
            [s hideTransferCard];
            [s presentSimpleAlertWithTitle:@"Nexus API Error" message:error.localizedDescription ?: @"Could not fetch download URL."];
            return;
        }
        [s startURLDownloadFromMirror:mirrors.firstObject nexusModID:link.modID nexusFileID:link.fileID];
    }];
}

- (void)startURLDownloadFromMirror:(NSURL *)mirrorURL nexusModID:(NSInteger)modID nexusFileID:(NSInteger)fileID {
    if (self.activeWKDownload || self.activeURLDownloadTask) return;
    if (![mirrorURL.scheme.lowercaseString isEqualToString:@"https"]) {
        [self hideTransferCard];
        [self presentSimpleAlertWithTitle:@"Insecure Mirror Blocked"
                               message:@"Only encrypted HTTPS mirror URLs are permitted."];
        return;
    }
    self.pendingNexusModID = modID;
    self.pendingNexusFileID = fileID;
    __weak typeof(self) weakSelf = self;
    self.activeURLDownloadTask =
        [NSURLSession.sharedSession downloadTaskWithURL:mirrorURL
                                      completionHandler:^(NSURL *location, NSURLResponse *resp, NSError *error) {
        NSURL *copiedURL = nil;
        if (location && !error) {
            NSString *fn = resp.suggestedFilename.lastPathComponent;
            if (!fn.length) fn = mirrorURL.lastPathComponent.length ? mirrorURL.lastPathComponent : @"mod.zip";
            NSString *destPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                  [NSString stringWithFormat:@"skygame-nxm-%@-%@",
                                   [NSUUID.UUID.UUIDString substringToIndex:8], fn]];
            copiedURL = [NSURL fileURLWithPath:destPath];
            [NSFileManager.defaultManager copyItemAtURL:location toURL:copiedURL error:NULL];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVModOrganizerViewController *s = weakSelf;
            if (!s) return;
            [s stopObservingDownloadProgress];
            [s.downloadProgressTimer invalidate];
            s.downloadProgressTimer = nil;
            s.activeURLDownloadTask = nil;
            if (error || !copiedURL) {
                [s hideTransferCard];
                [s presentSimpleAlertWithTitle:@"Download Failed" message:error.localizedDescription ?: @"Failed downloading mod archive."];
                return;
            }
            NSString *name = s.pendingModName.length ? s.pendingModName : copiedURL.URLByDeletingPathExtension.lastPathComponent;
            NSString *ver = s.pendingModVersion ?: @"1.0";
            NSInteger mID = s.pendingNexusModID;
            NSInteger fID = s.pendingNexusFileID;
            BOOL isSKSE = s.pendingSKSEScriptsInstall;
            s.pendingSKSEScriptsInstall = NO;
            s.pendingModName = nil;
            s.pendingModVersion = nil;
            if (isSKSE) {
                [s runInstallSKSEScriptsAtURL:copiedURL cleanupArchiveAfter:YES];
                return;
            }
            [s inspectAndInstallArchiveAtURL:copiedURL suggestedName:name nexusModID:mID nexusFileID:fID version:ver cleanupArchiveAfter:YES];
        });
    }];
    [self.activeURLDownloadTask resume];
    [self startDownloadProgressTimer];
}

- (void)runInstallSKSEScriptsAtURL:(NSURL *)archiveURL cleanupArchiveAfter:(BOOL)cleanup {
    [self showTransferWithTitle:@"Installing SKSE 1.7.3 Scripts..."
                         detail:@"Extracting Scripts/*.pex..."
                       progress:0.0f
                    actionTitle:@"Cancel"];
    __weak typeof(self) weakSelf = self;
    [self.modManager installSKSEScriptsFromArchiveAtURL:archiveURL
                                              progress:^(NSUInteger doneFiles, NSUInteger totalFiles, uint64_t doneBytes, uint64_t totalBytes) {
        (void)doneBytes; (void)totalBytes;
        dispatch_async(dispatch_get_main_queue(), ^{
            float f = totalFiles > 0 ? (float)doneFiles / (float)totalFiles : 0.0f;
            [weakSelf showTransferWithTitle:@"Installing SKSE 1.7.3 Scripts..."
                                     detail:[NSString stringWithFormat:@"%lu / %lu .pex files", (unsigned long)doneFiles, (unsigned long)totalFiles]
                                   progress:f
                                actionTitle:@"Cancel"];
        });
    } completion:^(FNVModEntry * _Nullable mod, NSError * _Nullable error) {
        if (cleanup) [NSFileManager.defaultManager removeItemAtURL:archiveURL error:NULL];
        FNVModOrganizerViewController *s = weakSelf;
        if (!s) return;
        [s hideTransferCard];
        if (error || !mod) {
            [s presentSimpleAlertWithTitle:@"SKSE Install Failed"
                                   message:error.localizedDescription ?: @"Could not extract SKSE scripts from archive."];
            return;
        }
        s.lastInstalledModID = mod.modID;
        [s refreshAllLists];
        [s presentSimpleAlertWithTitle:@"SKSE 1.7.3 Scripts Ready"
                               message:[NSString stringWithFormat:@"Installed %lu official script files (%@) into Mod Organizer VFS. Mods requiring SKSE (such as SkyUI) can now run.", (unsigned long)mod.fileCount, FormatByteCount(mod.totalBytes)]];
    }];
}

#pragma mark - Archive Inspection, FOMOD & Installation Pipeline

- (void)inspectAndInstallArchiveAtURL:(NSURL *)archiveURL
                        suggestedName:(NSString *)name
                           nexusModID:(NSInteger)modID
                          nexusFileID:(NSInteger)fileID
                              version:(NSString *)version
                 cleanupArchiveAfter:(BOOL)cleanup {
    [self showTransferWithTitle:[NSString stringWithFormat:@"Inspecting %@...", name]
                         detail:@"Scanning archive contents..."
                       progress:0.0f
                    actionTitle:@"Cancel"];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        NSArray<FNVModArchiveEntry *> *entries = [FNVModArchive listEntriesAtURL:archiveURL error:&err];
        NSString *fomodRoot = nil;
        NSString *fomodXMLPath = entries ? [FNVFomodConfig findModuleConfigEntryInEntries:entries outRootPrefix:&fomodRoot] : nil;
        FNVFomodConfig *fomodCfg = nil;
        if (fomodXMLPath.length) {
            NSData *xml = [FNVModArchive readEntryNamed:fomodXMLPath fromArchiveAtURL:archiveURL maxBytes:(4 * 1024 * 1024) error:&err];
            if (xml) fomodCfg = [FNVFomodConfig parseModuleConfigXML:xml rootPrefix:fomodRoot error:&err];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVModOrganizerViewController *s = weakSelf;
            if (!s) {
                if (cleanup) [NSFileManager.defaultManager removeItemAtURL:archiveURL error:NULL];
                return;
            }
            [s hideTransferCard];
            if (!entries || (fomodXMLPath.length && !fomodCfg)) {
                if (cleanup) [NSFileManager.defaultManager removeItemAtURL:archiveURL error:NULL];
                [s presentSimpleAlertWithTitle:@"Invalid Archive"
                                       message:err.localizedDescription ?: @"Could not read mod archive."];
                return;
            }
            if (fomodCfg.steps.count || fomodCfg.requiredInstallFiles.count || fomodCfg.conditionalPatterns.count) {
                FNVFomodWizardViewController *wiz =
                    [[FNVFomodWizardViewController alloc] initWithConfig:fomodCfg
                                                              archiveURL:archiveURL
                                                                 entries:entries
                                                              completion:^(NSDictionary<NSString *, NSString *> *pathMap, NSString *wizName) {
                    if (!pathMap) {
                        if (cleanup) [NSFileManager.defaultManager removeItemAtURL:archiveURL error:NULL];
                        return;
                    }
                    NSString *finalName = name.length ? name : wizName;
                    [s runInstallArchiveAtURL:archiveURL
                                         name:finalName
                                   nexusModID:modID
                                  nexusFileID:fileID
                                      version:version
                                   pathMapper:^NSString * _Nullable(NSString *archivePath) {
                        return pathMap[archivePath.lowercaseString];
                    }
                          cleanupArchiveAfter:cleanup];
                }];
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:wiz];
                nav.modalPresentationStyle = UIModalPresentationFormSheet;
                [s presentViewController:nav animated:YES completion:nil];
                return;
            }

            // Simple 1-tap confirmation dialog with editable mod name
            NSUInteger regCount = 0;
            uint64_t totalSz = 0;
            for (FNVModArchiveEntry *e in entries) {
                if (!e.isDirectory) { regCount++; totalSz += e.size; }
            }
            UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Install Mod"
                                                                             message:[NSString stringWithFormat:@"%lu files (%@) ready to install into an isolated mod folder.", (unsigned long)regCount, FormatByteCount(totalSz)]
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [confirm addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                tf.text = name;
                tf.clearButtonMode = UITextFieldViewModeWhileEditing;
            }];
            [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
                (void)a;
                if (cleanup) [NSFileManager.defaultManager removeItemAtURL:archiveURL error:NULL];
            }]];
            [confirm addAction:[UIAlertAction actionWithTitle:@"Install" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                (void)a;
                NSString *chosenName = confirm.textFields.firstObject.text ?: name;
                [s runInstallArchiveAtURL:archiveURL
                                     name:chosenName
                               nexusModID:modID
                              nexusFileID:fileID
                                  version:version
                               pathMapper:nil
                      cleanupArchiveAfter:cleanup];
            }]];
            [s presentViewController:confirm animated:YES completion:nil];
        });
    });
}

- (void)runInstallArchiveAtURL:(NSURL *)archiveURL
                          name:(NSString *)name
                    nexusModID:(NSInteger)modID
                   nexusFileID:(NSInteger)fileID
                       version:(NSString *)version
                    pathMapper:(NSString * _Nullable (^ _Nullable)(NSString *))mapper
           cleanupArchiveAfter:(BOOL)cleanup {
    [self showTransferWithTitle:[NSString stringWithFormat:@"Installing %@...", name]
                         detail:@"Extracting archive..."
                       progress:0.0f
                    actionTitle:@"Cancel"];
    __weak typeof(self) weakSelf = self;
    [self.modManager installArchiveAtURL:archiveURL
                           suggestedName:name
                              nexusModID:modID
                             nexusFileID:fileID
                                 version:version
                              pathMapper:mapper
                                progress:^(NSUInteger doneFiles, NSUInteger totalFiles, uint64_t doneBytes, uint64_t totalBytes) {
        (void)doneBytes; (void)totalBytes;
        dispatch_async(dispatch_get_main_queue(), ^{
            float f = totalFiles > 0 ? (float)doneFiles / (float)totalFiles : 0.0f;
            [weakSelf showTransferWithTitle:[NSString stringWithFormat:@"Installing %@...", name]
                                     detail:[NSString stringWithFormat:@"%lu / %lu files", (unsigned long)doneFiles, (unsigned long)totalFiles]
                                   progress:f
                                actionTitle:@"Cancel"];
        });
    } completion:^(FNVModEntry *mod, NSError *error) {
        if (cleanup) [NSFileManager.defaultManager removeItemAtURL:archiveURL error:NULL];
        FNVModOrganizerViewController *s = weakSelf;
        if (!s) return;
        if (error || !mod) {
            [s hideTransferCard];
            [s presentSimpleAlertWithTitle:@"Install Failed"
                                   message:error.localizedDescription ?: @"Could not install mod."];
            return;
        }
        s.lastInstalledModID = mod.modID;
        [s refreshAllLists];
        NSString *summary = [NSString stringWithFormat:@"%lu files · %@%@",
                             (unsigned long)mod.fileCount,
                             FormatByteCount(mod.totalBytes),
                             mod.plugins.count ? [NSString stringWithFormat:@" · %@", [mod.plugins componentsJoinedByString:@", "]] : @""];
        [s showTransferWithTitle:[NSString stringWithFormat:@"Installed %@", mod.name]
                          detail:summary
                        progress:1.0f
                     actionTitle:@"View in Mods"];
        if (mod.seCompatibilityWarning.length) {
            [s presentSimpleAlertWithTitle:@"Compatibility Warning" message:mod.seCompatibilityWarning];
        }
    }];
}

- (void)presentSimpleAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
