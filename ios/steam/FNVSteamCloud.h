#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FNVSteamCloudFile : NSObject
@property (nonatomic, copy) NSString *cloudPath;
@property (nonatomic, copy) NSString *basename;
@property (nonatomic, strong, nullable) NSData *sha1; // 20 bytes
@property (nonatomic) uint64_t timestamp;
@property (nonatomic) uint32_t rawFileSize;
@property (nonatomic) uint32_t persistState; // 0 = persisted, 1 = forgotten, 2 = deleted
@end

typedef NS_ENUM(NSInteger, FNVSteamCloudConflictResolution) {
    FNVSteamCloudConflictKeepDevice = 0, // Upload local copies over cloud copies
    FNVSteamCloudConflictUseCloud   = 1, // Download cloud copies over local copies
    FNVSteamCloudConflictSkip       = 2, // Do not sync at all; keep both unchanged
};

@interface FNVSteamCloudConflictItem : NSObject
@property (nonatomic, copy) NSString *basename;
@property (nonatomic, copy) NSString *cloudPath;
@property (nonatomic) uint64_t localTimestamp;
@property (nonatomic) uint64_t cloudTimestamp;
@property (nonatomic) uint64_t localSize;
@property (nonatomic) uint32_t cloudSize;
@end

@interface FNVSteamCloudLocalFile : NSObject
@property (nonatomic, copy) NSString *basename;
@property (nonatomic, strong) NSURL *fileURL;
@property (nonatomic, strong, nullable) NSData *sha1; // 20 bytes
@property (nonatomic) uint64_t timestamp;
@property (nonatomic) uint64_t fileSize;
@end

@interface FNVSteamCloudSyncPlan : NSObject
@property (nonatomic, copy) NSArray<FNVSteamCloudFile *> *downloads;
@property (nonatomic, copy) NSArray<NSDictionary *> *uploads; // @{@"local": FNVSteamCloudLocalFile, @"cloudPath": NSString}
@property (nonatomic, copy) NSArray<FNVSteamCloudConflictItem *> *conflicts;
@end

typedef void (^FNVSteamCloudConflictHandler)(NSArray<FNVSteamCloudConflictItem *> *conflicts,
                                             void (^decision)(FNVSteamCloudConflictResolution resolution));

@interface FNVSteamCloudSyncReport : NSObject
@property (nonatomic) NSUInteger downloadedCount;
@property (nonatomic) NSUInteger uploadedCount;
@property (nonatomic) NSUInteger remoteEssCount;
@property (nonatomic) NSUInteger selectedCount;
@property (nonatomic) BOOL hadConflict;
@property (nonatomic) BOOL skippedByUser;
@property (nonatomic, strong, nullable) NSError *error;
@end

// Joins a Steam Cloud path_prefixes entry and relative filename cleanly.
NSString *FNVSteamCloudJoinPath(NSString * _Nullable prefix, NSString *fileName);

// Selects persisted .ess files to download:
// - If `limit <= 0`: all persisted .ess files sorted newest first.
// - If `limit > 0`: up to 4 newest autosave/quicksave .ess files plus the `limit` newest
//   non-autosave .ess files, sorted newest first.
NSArray<FNVSteamCloudFile *> *FNVSteamCloudSelectFilesToDownload(NSArray<FNVSteamCloudFile *> *remoteFiles,
                                                                 NSInteger limit);

// Computes clean downloads, clean uploads, and 3-way save conflicts without modifying files.
FNVSteamCloudSyncPlan *FNVSteamCloudBuildSyncPlan(NSArray<FNVSteamCloudLocalFile *> *localFiles,
                                                  NSArray<FNVSteamCloudFile *> *selectedRemoteFiles,
                                                  NSArray<FNVSteamCloudFile *> *allRemoteFiles,
                                                  NSString *uploadPrefix,
                                                  NSDictionary<NSString *, NSString *> * _Nullable syncedBaselineSHA1Hex);

// Parses CCloud_GetAppFileChangelist_Response protobuf bytes and infers the upload prefix.
NSArray<FNVSteamCloudFile *> * _Nullable FNVSteamCloudParseChangelistResponse(NSData *protoData,
                                                                   NSString * _Nullable * _Nullable outUploadPrefix);

@interface FNVSteamCloud : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly, nullable) NSURL *localSavesDirectory;
// The host sets this before startup. Background sync may upload, but never
// replace saves while the guest has access to them.
@property (atomic) BOOL gameRunning;
@property (nonatomic, readonly) BOOL isSignedIn;
@property (nonatomic, readonly, nullable) NSString *signedInAccountName;
@property (nonatomic, readonly) NSString *lastSyncSummary;
@property (nonatomic, copy, nullable) FNVSteamCloudConflictHandler conflictHandler;

- (void)configureWithGameRoot:(NSURL *)gameRoot;
- (void)syncNowWithCompletion:(void (^ _Nullable)(FNVSteamCloudSyncReport *report))completion;
- (void)syncWithBackgroundTask;
- (void)signOut;

@end

NS_ASSUME_NONNULL_END
