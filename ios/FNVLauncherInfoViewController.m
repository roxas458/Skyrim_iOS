#import "FNVLauncherInfoViewController.h"
#import "FNVLauncherViewController.h"
#import "FNVGameFileCheck.h"
#import "FNVSettings.h"
#include <stdio.h>

static NSString *BuildInfo(NSString *key) {
    id value = [NSBundle.mainBundle objectForInfoDictionaryKey:key];
    return [value isKindOfClass:NSString.class] && [value length] ? value : @"unknown";
}

static NSString *CheckFile(NSURL *url) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:NULL];
    if (!attrs) return @"Missing or unavailable";
    if (![attrs.fileType isEqual:NSFileTypeRegular]) return @"Expected a regular file";
    FILE *f = fopen(url.fileSystemRepresentation, "rb");
    if (!f) return @"Could not open";
    uint8_t header[36];
    size_t readSize = fread(header, 1, sizeof header, f);
    fclose(f);
    BOOL ok = [url.pathExtension.lowercaseString isEqualToString:@"esm"]
        ? fnv_le_master_header(header, readSize, attrs.fileSize)
        : fnv_le_archive_header(header, readSize, attrs.fileSize);
    NSString *size = [NSByteCountFormatter stringFromByteCount:attrs.fileSize countStyle:NSByteCountFormatterCountStyleFile];
    return [NSString stringWithFormat:@"%@ · %@", ok ? @"LE header checked" : @"Check format or recopy", size];
}

@interface FNVLauncherInfoViewController ()
@property (nonatomic) FNVLauncherPage page;
@property (nonatomic, copy) NSURL *root;
@property (nonatomic, copy) NSString *hashValue;
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *rows;
@property (nonatomic, copy) NSString *diagnostics;
@end

@implementation FNVLauncherInfoViewController
- (instancetype)initWithPage:(FNVLauncherPage)page root:(NSURL *)root expectedHash:(NSString *)hash {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _page = page;
        _root = [root copy];
        _hashValue = [hash copy];
        self.title = @[@"Game Files", @"Support", @"About"][page];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePage)];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 68;
    NSString *version = [NSString stringWithFormat:@"%@ · build %@",
                         BuildInfo(@"FNVDevelopmentVersion"), BuildInfo(@"CFBundleVersion")];
    NSString *commit = BuildInfo(@"FNVBuildSourceCommit");
    if (self.page == FNVLauncherPageFiles) {
        self.rows = @[@[@"Checking files…", @"Reading local headers and checking the executable."]];
        [self inspectFiles];
    } else if (self.page == FNVLauncherPageAbout) {
        self.rows = @[
            @[@"Skyrim_iOS", version],
            @[@"Source revision", commit],
            @[@"Project", @"Independent iOS and iPadOS host maintained by roxas458. Requires your own Skyrim (2011) installation. Unofficial and unaffiliated with Bethesda or Valve."],
            @[@"Original iOS project", @"Arefaris · skyrim-ios", @"https://github.com/Arefaris/skyrim-ios"],
            @[@"Host license", @"MIT · © 2026 thetheoryofR", @"https://github.com/roxas458/Skyrim_iOS/blob/main/upstream/LICENSE"],
            @[@"Source and contributors", @"View the project and its history on GitHub.", @"https://github.com/roxas458/Skyrim_iOS"]
        ];
    } else {
        FNVSettings *settings = FNVSettings.shared;
        self.diagnostics = [NSString stringWithFormat:
            @"Skyrim_iOS %@\nRevision %@\n%@ · %@ %@\nRender scale %ld%% · target %ld FPS · AA %ld · upscaler %ld",
            version, commit, UIDevice.currentDevice.model, UIDevice.currentDevice.systemName,
            UIDevice.currentDevice.systemVersion, (long)settings.renderScalePct,
            (long)settings.fpsLimit, (long)settings.antiAliasing, (long)settings.upscaler];
        self.rows = @[
            @[@"Copy setup details", self.diagnostics, @"copy"],
            @[@"Troubleshooting", @"Check Game Files first. Back up saves before changing mods. For a reproducible issue, note the steps and keep Documents/fnv.log before the next launch. Remove private details before sharing."],
            @[@"Installation guide", @"Open the project guide on GitHub.", @"https://github.com/roxas458/Skyrim_iOS/blob/main/docs/INSTALL.md"],
            @[@"Issue tracker", @"Search known issues or file a report. Nothing is sent automatically.", @"https://github.com/roxas458/Skyrim_iOS/issues"]
        ];
    }
}

- (void)inspectFiles {
    NSURL *root = self.root;
    NSString *expected = self.hashValue;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *detail = nil;
        FNVLauncherGameState state = FNVLauncherInspectGameRoot(root, expected, &detail);
        if (state == FNVLauncherGameStateReady)
            detail = expected.length ? @"TESV.exe SHA-256 matches this build." : @"No executable hash bundled. Version unverified.";
        NSMutableArray *rows = [NSMutableArray arrayWithObjects:
            @[@"Documents/Skyrim", detail ?: @"Could not inspect this installation."],
            @[@"Recheck Folder", @"Return to the launcher and repeat its startup checks.", @"recheck"],
            @[@"Data folder", @"Checks headers and declared sizes of standard files. Payloads, loose replacements and mod overlays are outside this check."], nil];
        NSURL *data = [root URLByAppendingPathComponent:@"Data" isDirectory:YES];
        for (NSString *name in @[@"Skyrim.esm", @"Update.esm", @"Skyrim - Animations.bsa",
                                  @"Skyrim - Interface.bsa", @"Skyrim - Meshes.bsa", @"Skyrim - Misc.bsa",
                                  @"Skyrim - Shaders.bsa", @"Skyrim - Sounds.bsa", @"Skyrim - Textures.bsa",
                                  @"Skyrim - Voices.bsa", @"Skyrim - VoicesExtra.bsa"]) {
            [rows addObject:@[name, CheckFile([data URLByAppendingPathComponent:name])]];
        }
        for (NSString *dlc in @[@"Dawnguard", @"HearthFires", @"Dragonborn"]) {
            NSURL *esm = [data URLByAppendingPathComponent:[dlc stringByAppendingPathExtension:@"esm"]];
            NSURL *bsa = [data URLByAppendingPathComponent:[dlc stringByAppendingPathExtension:@"bsa"]];
            if ([NSFileManager.defaultManager fileExistsAtPath:esm.path] ||
                [NSFileManager.defaultManager fileExistsAtPath:bsa.path]) {
                [rows addObject:@[esm.lastPathComponent, CheckFile(esm)]];
                [rows addObject:@[bsa.lastPathComponent, CheckFile(bsa)]];
            } else {
                [rows addObject:@[dlc, @"Optional DLC · not installed"]];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVLauncherInfoViewController *page = weakSelf;
            if (!page) return;
            page.rows = rows;
            [page.tableView reloadData];
        });
    });
}

- (void)closePage {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"info"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"info"];
    NSArray<NSString *> *row = self.rows[indexPath.row];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = row[0];
    content.secondaryText = row[1];
    content.textProperties.numberOfLines = 0;
    content.secondaryTextProperties.numberOfLines = 0;
    if (row.count > 2) content.textProperties.color = self.view.tintColor;
    cell.contentConfiguration = content;
    cell.accessoryType = row.count > 2 ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    cell.selectionStyle = row.count > 2 ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<NSString *> *row = self.rows[indexPath.row];
    if (row.count < 3) return;
    if ([row[2] isEqualToString:@"recheck"]) {
        [self dismissViewControllerAnimated:YES completion:self.onRecheck];
    } else if ([row[2] isEqualToString:@"copy"]) {
        UIPasteboard.generalPasteboard.string = self.diagnostics;
        self.rows = @[@[@"Setup details copied", self.diagnostics, @"copy"],
                      self.rows[1], self.rows[2], self.rows[3]];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
    } else {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:row[2]] options:@{} completionHandler:nil];
    }
}
@end
