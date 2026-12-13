#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FNVTES4PluginInfo : NSObject
@property (nonatomic, copy) NSString *filename;
@property (nonatomic) BOOL isMaster;
@property (nonatomic) BOOL isLightFlag;
@property (nonatomic) uint16_t formVersion;
@property (nonatomic) float headerVersion;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSArray<NSString *> *requiredMasters;
@end

FOUNDATION_EXPORT FNVTES4PluginInfo * _Nullable FNVParseTES4PluginAtPath(NSString *path);

@interface FNVModFileConflict : NSObject
@property (nonatomic, copy) NSString *relativePath;
@property (nonatomic, copy) NSString *winnerModID;
@property (nonatomic, copy) NSString *winnerModName;
@property (nonatomic, copy) NSArray<NSString *> *loserModIDs;
@property (nonatomic, copy) NSArray<NSString *> *loserModNames;
@end

@interface FNVModEntry : NSObject
@property (nonatomic, copy) NSString *modID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *version;
@property (nonatomic) NSInteger nexusModID;
@property (nonatomic) NSInteger nexusFileID;
@property (nonatomic, copy) NSString *folderName;
@property (nonatomic) BOOL enabled;
@property (nonatomic) NSUInteger fileCount;
@property (nonatomic) uint64_t totalBytes;
@property (nonatomic, copy) NSArray<NSString *> *plugins;
@property (nonatomic) BOOL hasSKSEDll;
@property (nonatomic, copy, nullable) NSString *seCompatibilityWarning;
@property (nonatomic) NSTimeInterval installedTimestamp;
// Transient conflict summary counts (recomputed dynamically across enabled mods)
@property (nonatomic) NSUInteger overwritesCount;
@property (nonatomic) NSUInteger overwrittenByCount;
@end

@interface FNVPluginEntry : NSObject
@property (nonatomic, copy) NSString *filename;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL isMaster;
@property (nonatomic) BOOL isOfficial;
@property (nonatomic) BOOL isLocked;
@property (nonatomic, copy, nullable) NSString *sourceModID;
@property (nonatomic, copy, nullable) NSString *sourceModName;
@property (nonatomic, copy) NSArray<NSString *> *requiredMasters;
@property (nonatomic, copy) NSArray<NSString *> *missingMasters;
@property (nonatomic) uint16_t formVersion;
@end

@interface FNVModManager : NSObject

+ (instancetype)shared;

/// Dedicated initializer for isolated unit tests.
- (instancetype)initWithGameRoot:(NSURL *)gameRoot;

@property (nonatomic, copy, readonly, nullable) NSURL *gameRoot;
@property (nonatomic, copy, readonly) NSArray<FNVModEntry *> *mods;       // ordered lowest -> highest priority
@property (nonatomic, copy, readonly) NSArray<FNVPluginEntry *> *plugins; // ordered load order (00..FF)
/// Latest configuration read or write failure. A failed edit reloads persisted state.
@property (nonatomic, readonly, nullable) NSError *configurationError;
@property (nonatomic, readonly) NSUInteger enabledModCount;
@property (nonatomic, readonly) NSUInteger enabledPluginCount;

- (void)configureWithGameRoot:(NSURL *)gameRoot;
- (void)reload;

- (NSURL *)modsStorageRoot;
- (NSURL *)modFolderURLForEntry:(FNVModEntry *)entry;

- (void)installArchiveAtURL:(NSURL *)archiveURL
              suggestedName:(NSString *)name
                 nexusModID:(NSInteger)nexusModID
                nexusFileID:(NSInteger)nexusFileID
                    version:(NSString *)version
                 pathMapper:(NSString * _Nullable (^ _Nullable)(NSString *archivePath))customMapper
                   progress:(void (^ _Nullable)(NSUInteger doneFiles,
                                                NSUInteger totalFiles,
                                                uint64_t doneBytes,
                                                uint64_t totalBytes))progress
                 completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion;

- (void)setModAtIndex:(NSUInteger)index enabled:(BOOL)enabled;
- (void)moveModFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx;
- (void)renameModAtIndex:(NSUInteger)index toName:(NSString *)newName;
- (BOOL)uninstallModAtIndex:(NSUInteger)index error:(NSError **)error;

- (void)setPluginAtIndex:(NSUInteger)index enabled:(BOOL)enabled;
- (void)movePluginFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx;
- (void)autoSortPlugins;

/// Returns conflicts where `modID` overwrites others (`overwrites`) or is overwritten by others (`overwrittenBy`).
- (void)conflictsForModID:(NSString *)modID
               overwrites:(NSArray<FNVModFileConflict *> * _Nullable * _Nullable)outOverwrites
            overwrittenBy:(NSArray<FNVModFileConflict *> * _Nullable * _Nullable)outOverwrittenBy;

/// Writes UserDocuments/LocalAppData/Skyrim/plugins.txt (+ loadorder.txt + bInvalidateOlderFiles=1 when mods enabled).
- (void)syncPluginsTxtAndIni;

/// Configures host C VFS (mod_vfs.c) with all enabled mods & plugin mtime order before launching TESV.exe.
/// Returns NO if an enabled overlay cannot be built. Do not start the guest in this case.
- (BOOL)applyToVFS;

/// Returns YES if an enabled mod (or Data/Scripts/) currently provides Scripts/SKSE.pex.
- (BOOL)hasSKSEScriptsInstalled;

/// Extracts only Data/Scripts/*.pex from an official SKSE 1.7.3 archive into "SKSE 1.7.3 Scripts".
- (void)installSKSEScriptsFromArchiveAtURL:(NSURL *)archiveURL
                                  progress:(nullable void (^)(NSUInteger doneFiles,
                                                              NSUInteger totalFiles,
                                                              uint64_t doneBytes,
                                                              uint64_t totalBytes))progress
                                completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion;

/// Lowercase basenames of SKSE DLL plugins implemented natively in SKYgame.
+ (NSSet<NSString *> *)supportedNativeSKSEDllNames;

/// Version string and bundle resource URL of the built-in SKSE Native Plugin Pack.
+ (NSString *)bundledSKSEPluginPackVersion;
+ (nullable NSURL *)bundledSKSEPluginPackURL;

/// Returns YES if an enabled "SKSE Native Plugin Pack" matching the latest bundled version is installed.
- (BOOL)hasLatestSKSEPluginPackInstalled;

/// Installs or updates the built-in SKSE Native Plugin Pack (from the app bundle or a given archive URL).
- (void)installBundledSKSEPluginPackWithCompletion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion;
- (void)installSKSEPluginPackFromArchiveAtURL:(NSURL *)archiveURL
                                   completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
