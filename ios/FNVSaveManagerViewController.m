#import "FNVSaveManagerViewController.h"
#import "FNVSaveStore.h"
#import "steam/FNVSteamCloud.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

static NSURL *SaveFolder(NSURL *root) {
    return [root URLByAppendingPathComponent:@"UserDocuments/My Games/Skyrim/Saves" isDirectory:YES];
}

static NSURL *BackupFolder(NSURL *saves) {
    return [saves.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Save Backups" isDirectory:YES];
}

static NSError *SaveError(NSString *reason) {
    return [NSError errorWithDomain:@"dev.fnvshim.saves" code:1 userInfo:@{NSLocalizedDescriptionKey:reason}];
}

static BOOL IsSave(NSURL *url) {
    NSString *name = url.lastPathComponent;
    return url.isFileURL && name.length && [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == strlen(name.UTF8String) &&
           fnv_save_name(name.UTF8String);
}

// Ordering is significant for CopySave. Keep native PC sidecars for round trips
// even though this host uses the JSON file for its own plugin state.
NSArray<NSURL *> *FNVSaveCompanions(NSURL *save) {
    NSURL *stem = save.URLByDeletingPathExtension;
    return @[[stem URLByAppendingPathExtension:@"skse"], [stem URLByAppendingPathExtension:@"skse_plugins.json"]];
}

static NSArray<NSURL *> *SaveSet(NSURL *save) {
    NSMutableArray *result = [NSMutableArray arrayWithObject:save];
    for (NSURL *url in FNVSaveCompanions(save)) {
        struct stat st;
        // A symlink or an unreadable sidecar must cause a copy error instead
        // of silently losing plugin state.
        if (!lstat(url.fileSystemRepresentation, &st) || errno != ENOENT) [result addObject:url];
    }
    return result;
}

static NSArray<NSURL *> *Contents(NSURL *dir, NSError **error) {
    struct stat s;
    if (lstat(dir.fileSystemRepresentation, &s)) {
        if (errno == ENOENT) return @[];
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        return nil;
    }
    if (!S_ISDIR(s.st_mode)) {
        *error = SaveError(@"The save folder must be a local directory.");
        return nil;
    }
    return [NSFileManager.defaultManager contentsOfDirectoryAtURL:dir
        includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLFileSizeKey]
        options:0 error:error];
}

static void SortByDate(NSMutableArray<NSURL *> *saves) {
    [saves sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *ma = nil, *mb = nil;
        [a getResourceValue:&ma forKey:NSURLContentModificationDateKey error:NULL];
        [b getResourceValue:&mb forKey:NSURLContentModificationDateKey error:NULL];
        if (!ma || !mb) return ma ? NSOrderedAscending : (mb ? NSOrderedDescending : NSOrderedSame);
        return [mb compare:ma];
    }];
}

static NSArray<NSURL *> *ListSaves(NSURL *dir, NSError **error) {
    NSMutableArray *saves = [NSMutableArray array];
    for (NSURL *url in Contents(dir, error)) {
        struct stat s;
        if (IsSave(url) && !lstat(url.fileSystemRepresentation, &s) && S_ISREG(s.st_mode)) [saves addObject:url];
    }
    SortByDate(saves);
    return saves;
}

// A document picker can place each selected file in a different directory.
// Match only the explicitly chosen sidecars, never arbitrary neighboring files.
static NSURL *CopySave(NSArray<NSURL *> *urls, NSURL *folder, BOOL allowRename, NSError **error) {
    NSURL *ess = nil, *skse = nil, *json = nil;
    for (NSURL *url in urls) {
        if (IsSave(url) && !ess) ess = url;
    }
    if (!ess) {
        *error = SaveError(@"Select one Skyrim 2011 .ess save.");
        return nil;
    }
    NSArray<NSURL *> *companions = FNVSaveCompanions(ess);
    for (NSURL *url in urls) {
        if (url == ess) continue;
        NSString *name = url.lastPathComponent.lowercaseString;
        if (url.isFileURL && !skse && [name isEqual:companions[0].lastPathComponent.lowercaseString]) skse = url;
        else if (url.isFileURL && !json && [name isEqual:companions[1].lastPathComponent.lowercaseString]) json = url;
        else {
            *error = SaveError(@"Choose one .ess file and only its matching .skse and .skse_plugins.json companions.");
            return nil;
        }
    }
    if (allowRename && json) {
        struct stat st;
        if (lstat(json.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) {
            *error = SaveError(@"The JSON companion must be a regular file.");
            return nil;
        }
        NSData *bytes = [NSData dataWithContentsOfURL:json options:NSDataReadingMappedIfSafe error:error];
        if (!bytes) return nil;
        id document = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:error];
        if (![document isKindOfClass:NSDictionary.class]) {
            if (!*error) *error = SaveError(@"A plugin companion must contain a JSON object.");
            return nil;
        }
    }
    if (![NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:error])
        return nil;
    NSMutableSet *occupied = [NSMutableSet set];
    if (allowRename) {
        for (NSURL *url in Contents(folder, error)) [occupied addObject:url.lastPathComponent.lowercaseString];
        if (*error) return nil;
    }
    NSString *stem = ess.lastPathComponent.stringByDeletingPathExtension;
    for (NSUInteger i = 0; i <= occupied.count + 1; ++i) {
        NSString *name = i ? [NSString stringWithFormat:@"%@ (%lu).ess", stem, (unsigned long)i] : ess.lastPathComponent;
        NSURL *dst = [folder URLByAppendingPathComponent:name];
        NSArray<NSURL *> *sidecars = FNVSaveCompanions(dst);
        if ([occupied containsObject:name.lowercaseString] ||
            [occupied containsObject:sidecars[0].lastPathComponent.lowercaseString] ||
            [occupied containsObject:sidecars[1].lastPathComponent.lowercaseString]) continue;
        int rc = fnv_save_copy(folder.fileSystemRepresentation, name.UTF8String, ess.fileSystemRepresentation,
                               skse.fileSystemRepresentation, json.fileSystemRepresentation);
        if (!rc) return dst;
        if (allowRename && rc == EEXIST) continue;
        *error = rc == EINVAL ? SaveError(@"The save is incomplete, incompatible with Skyrim 2011, or has an invalid companion.")
                              : [NSError errorWithDomain:NSPOSIXErrorDomain code:rc userInfo:nil];
        return nil;
    }
    *error = SaveError(@"Could not reserve a free save name.");
    return nil;
}

static BOOL IsSnapshot(NSURL *url, NSString *kind) {
    NSString *prefix = [kind stringByAppendingString:@"-"];
    NSString *name = url.lastPathComponent;
    return [name hasPrefix:prefix] && [[NSUUID alloc] initWithUUIDString:[name substringFromIndex:prefix.length]] != nil;
}

static NSURL *Snapshot(NSURL *save, NSString *kind, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *backups = BackupFolder(save.URLByDeletingLastPathComponent);
    NSArray<NSURL *> *old = Contents(backups, error);
    if (*error) return nil;
    NSString *name = [NSString stringWithFormat:@"%@-%@", kind, NSUUID.UUID.UUIDString];
    NSURL *folder = [backups URLByAppendingPathComponent:name isDirectory:YES];
    NSURL *result = CopySave(SaveSet(save), folder, NO, error);
    if (!result) {
        [fm removeItemAtURL:folder error:NULL];
        return nil;
    }
    // Rotate only our own automatic snapshots after the replacement is safely
    // published. Never remove a manual backup or any unexpected user files.
    if (![kind isEqual:@"Manual"]) {
        for (NSURL *dir in old) {
            if (!IsSnapshot(dir, kind)) continue;
            NSError *readError = nil;
            NSArray<NSURL *> *previous = ListSaves(dir, &readError);
            if (readError || previous.count != 1) continue;
            NSURL *file = previous.firstObject;
            if ([kind isEqual:@"Cloud"] && [file.lastPathComponent caseInsensitiveCompare:save.lastPathComponent]) continue;
            for (NSURL *url in SaveSet(file)) unlink(url.fileSystemRepresentation);
            rmdir(dir.fileSystemRepresentation);
        }
    }
    return result;
}

NSURL *FNVBackupCloudSave(NSURL *save, NSError **error) {
    return Snapshot(save, @"Cloud", error);
}

void FNVBackupLatestSave(NSURL *gameRoot) {
    @synchronized (FNVSteamCloud.shared) {
        NSError *error = nil;
        for (NSURL *save in ListSaves(SaveFolder(gameRoot), &error)) {
            if (!fnv_save_file(save.fileSystemRepresentation)) continue;
            Snapshot(save, @"Launch", &error);
            break;
        }
        if (error) fprintf(stderr, "[saves] pre-launch backup failed: %s\n", error.localizedDescription.UTF8String);
    }
}

@interface FNVSaveManagerViewController () <UIDocumentPickerDelegate>
@property(nonatomic, strong) NSURL *saves;
@property(nonatomic, copy) NSArray<NSArray<NSURL *> *> *rows;
@property(nonatomic, strong) NSURL *exportFolder;
@end

@implementation FNVSaveManagerViewController

- (instancetype)initWithGameRoot:(NSURL *)gameRoot {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _saves = SaveFolder(gameRoot);
        _rows = @[@[], @[]];
        self.title = @"Save Manager";
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
            target:self action:@selector(closeManager)];
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Import"
            style:UIBarButtonItemStylePlain target:self action:@selector(importSave)];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(refresh) forControlEvents:UIControlEventValueChanged];
    [self refresh];
}

- (void)closeManager {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)refresh {
    [self performOperation:nil];
}

- (void)message:(NSString *)title detail:(NSString *)detail {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:detail preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performOperation:(NSString * (^)(NSError **))operation {
    self.navigationController.modalInPresentation = YES;
    self.navigationController.view.userInteractionEnabled = NO;
    [self.refreshControl beginRefreshing];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSString *message = nil;
        NSMutableArray *backups = [NSMutableArray array];
        NSArray *local = nil;
        @synchronized (FNVSteamCloud.shared) {
            if (operation) message = operation(&error);
            if (!error) local = ListSaves(self.saves, &error);
            if (!error) {
                for (NSURL *folder in Contents(BackupFolder(self.saves), &error)) {
                    if (!IsSnapshot(folder, @"Manual") && !IsSnapshot(folder, @"Launch") && !IsSnapshot(folder, @"Cloud")) continue;
                    [backups addObjectsFromArray:ListSaves(folder, &error)];
                    if (error) break;
                }
            }
        }
        SortByDate(backups);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.refreshControl endRefreshing];
            self.navigationController.view.userInteractionEnabled = YES;
            self.navigationController.modalInPresentation = NO;
            if (!error) {
                self.rows = @[local, backups];
                [self.tableView reloadData];
            }
            if (error) {
                [self finishExport];
                [self message:@"Save Manager" detail:error.localizedDescription];
            }
            else if (self.exportFolder) [self presentExport];
            else if (message) [self message:@"Save Manager" detail:message];
        });
    });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return self.rows.count; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.rows[section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section ? @"Backups" : @"On this device";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section) return @"Restoring creates a separate copy. The latest launch backup and one previous version per Cloud slot rotate automatically. Manual backups stay on this device. Export to keep a copy outside the app.";
    return @"Tap a save to export or back it up. Import one .ess at a time and select any matching .skse and .skse_plugins.json files together. Steam Cloud syncs only .ess files.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"save"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"save"];
    NSURL *url = self.rows[indexPath.section][indexPath.row];
    NSDate *date = nil;
    NSNumber *size = nil;
    [url getResourceValue:&date forKey:NSURLContentModificationDateKey error:NULL];
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    NSString *kind = indexPath.section ? [[url.URLByDeletingLastPathComponent.lastPathComponent componentsSeparatedByString:@"-"].firstObject stringByAppendingString:@" · "] : @"";
    NSString *time = date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle] : @"";
    cell.textLabel.text = url.lastPathComponent;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@ · %@", kind, time,
        [NSByteCountFormatter stringFromByteCount:size.longLongValue countStyle:NSByteCountFormatterCountStyleFile]];
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSURL *file = self.rows[indexPath.section][indexPath.row];
    BOOL backup = indexPath.section != 0;
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:file.lastPathComponent message:nil preferredStyle:UIAlertControllerStyleAlert];
    [menu addAction:[UIAlertAction actionWithTitle:backup ? @"Restore Copy" : @"Back Up" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self performOperation:^NSString *(NSError **error) {
            NSURL *result = backup ? CopySave(SaveSet(file), self.saves, YES, error) : Snapshot(file, @"Manual", error);
            return backup ? [@"Restored " stringByAppendingString:result.lastPathComponent ?: @""] : @"Backup created.";
        }];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Export" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self performOperation:^NSString *(NSError **error) {
            NSURL *dir = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            if (CopySave(SaveSet(file), dir, NO, error)) self.exportFolder = dir;
            else [NSFileManager.defaultManager removeItemAtURL:dir error:NULL];
            return nil;
        }];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)importSave {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)presentExport {
    NSError *error = nil;
    NSArray *urls = Contents(self.exportFolder, &error);
    if (!urls.count) {
        [self finishExport];
        [self message:@"Export failed" detail:error.localizedDescription ?: @"No saved files available."];
        return;
    }
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:urls asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)finishExport {
    if (self.exportFolder) [NSFileManager.defaultManager removeItemAtURL:self.exportFolder error:NULL];
    self.exportFolder = nil;
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [self finishExport];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (self.exportFolder) {
        [self finishExport];
        return;
    }
    [self performOperation:^NSString *(NSError **error) {
        NSURL *imported = CopySave(urls, self.saves, YES, error);
        return imported ? [@"Imported " stringByAppendingString:imported.lastPathComponent] : nil;
    }];
}
@end
