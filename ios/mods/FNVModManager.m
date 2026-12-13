#import "FNVModManager.h"
#import "FNVModArchive.h"
#import "FNVGameGraphics.h"
#include "mod_vfs.h"
#include <sys/stat.h>

static uint16_t ReadLE16(const uint8_t *p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
static uint32_t ReadLE32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

@implementation FNVTES4PluginInfo
@end

@implementation FNVModFileConflict
@end

@implementation FNVModEntry
@end

@implementation FNVPluginEntry
@end

FNVTES4PluginInfo * _Nullable FNVParseTES4PluginAtPath(NSString *path) {
    if (!path.length) return nil;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    NSData *head = [fh readDataOfLength:24];
    if (head.length < 24) {
        [fh closeFile];
        return nil;
    }
    const uint8_t *hb = (const uint8_t *)head.bytes;
    if (memcmp(hb, "TES4", 4) != 0) {
        [fh closeFile];
        return nil;
    }

    uint32_t dataSize = ReadLE32(hb + 4);
    uint32_t flags = ReadLE32(hb + 8);
    uint16_t formVersion = ReadLE16(hb + 20);

    FNVTES4PluginInfo *info = [FNVTES4PluginInfo new];
    info.filename = path.lastPathComponent;
    info.isMaster = ((flags & 0x01u) != 0) || [info.filename.lowercaseString hasSuffix:@".esm"];
    info.isLightFlag = ((flags & 0x200u) != 0) || [info.filename.lowercaseString hasSuffix:@".esl"];
    info.formVersion = formVersion;
    info.author = @"";
    info.summary = @"";

    NSMutableArray<NSString *> *masters = [NSMutableArray array];
    NSUInteger readCap = MIN((NSUInteger)dataSize, (NSUInteger)(256 * 1024));
    NSData *payload = readCap > 0 ? [fh readDataOfLength:readCap] : [NSData data];
    [fh closeFile];

    const uint8_t *pb = (const uint8_t *)payload.bytes;
    size_t plen = payload.length;
    size_t pos = 0;
    uint32_t overrideSubSize = 0;
    while (pos + 6 <= plen) {
        const uint8_t *tag = pb + pos;
        uint16_t ssz16 = ReadLE16(pb + pos + 4);
        pos += 6;
        uint32_t ssz = overrideSubSize ? overrideSubSize : ssz16;
        overrideSubSize = 0;
        if (pos + ssz > plen) break;

        if (memcmp(tag, "XXXX", 4) == 0 && ssz == 4) {
            overrideSubSize = ReadLE32(pb + pos);
        } else if (memcmp(tag, "HEDR", 4) == 0 && ssz >= 4) {
            float hv = 0.0f;
            memcpy(&hv, pb + pos, 4);
            info.headerVersion = hv;
        } else if (memcmp(tag, "CNAM", 4) == 0 && ssz > 0) {
            size_t slen = strnlen((const char *)(pb + pos), ssz);
            info.author = [[NSString alloc] initWithBytes:pb + pos length:slen encoding:NSUTF8StringEncoding]
                ?: [[NSString alloc] initWithBytes:pb + pos length:slen encoding:NSISOLatin1StringEncoding] ?: @"";
        } else if (memcmp(tag, "SNAM", 4) == 0 && ssz > 0) {
            size_t slen = strnlen((const char *)(pb + pos), ssz);
            info.summary = [[NSString alloc] initWithBytes:pb + pos length:slen encoding:NSUTF8StringEncoding]
                ?: [[NSString alloc] initWithBytes:pb + pos length:slen encoding:NSISOLatin1StringEncoding] ?: @"";
        } else if (memcmp(tag, "MAST", 4) == 0 && ssz > 0) {
            size_t slen = strnlen((const char *)(pb + pos), ssz);
            NSString *m = [[NSString alloc] initWithBytes:pb + pos length:slen encoding:NSUTF8StringEncoding]
                ?: [[NSString alloc] initWithBytes:pb + pos length:slen encoding:NSISOLatin1StringEncoding];
            if (m.length) [masters addObject:m];
        }
        pos += ssz;
    }
    info.requiredMasters = [masters copy];
    return info;
}

static uint32_t ReadBSAVersionAtPath(NSString *path) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return 0;
    NSData *d = [fh readDataOfLength:8];
    [fh closeFile];
    if (d.length < 8) return 0;
    const uint8_t *b = (const uint8_t *)d.bytes;
    if (memcmp(b, "BSA\0", 4) != 0) return 0;
    return ReadLE32(b + 4);
}

@interface FNVModManager ()
@property (nonatomic, copy, readwrite, nullable) NSURL *gameRoot;
@property (nonatomic, strong, readwrite, nullable) NSError *configurationError;
@property (nonatomic, strong) NSMutableArray<FNVModEntry *> *mutableMods;
@property (nonatomic, strong) NSMutableArray<FNVPluginEntry *> *mutablePlugins;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *savedPluginEnabledByLower;
@property (nonatomic, strong) NSArray<NSString *> *savedPluginOrderLower;
@property (nonatomic, strong) NSArray<FNVModFileConflict *> *cachedConflicts;
@end

@implementation FNVModManager

+ (instancetype)shared {
    static FNVModManager *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[FNVModManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _mutableMods = [NSMutableArray array];
        _mutablePlugins = [NSMutableArray array];
        _savedPluginEnabledByLower = @{};
        _savedPluginOrderLower = @[];
        _cachedConflicts = @[];
    }
    return self;
}

- (instancetype)initWithGameRoot:(NSURL *)gameRoot {
    self = [self init];
    if (self) {
        [self configureWithGameRoot:gameRoot];
    }
    return self;
}

- (NSArray<FNVModEntry *> *)mods { return [self.mutableMods copy]; }
- (NSArray<FNVPluginEntry *> *)plugins { return [self.mutablePlugins copy]; }

- (NSUInteger)enabledModCount {
    NSUInteger c = 0;
    for (FNVModEntry *m in self.mutableMods) if (m.enabled) c++;
    return c;
}

- (NSUInteger)enabledPluginCount {
    NSUInteger c = 0;
    for (FNVPluginEntry *p in self.mutablePlugins) if (p.enabled) c++;
    return c;
}

- (NSURL *)modsStorageRoot {
    return [self.gameRoot URLByAppendingPathComponent:@"Mods" isDirectory:YES];
}

- (NSURL *)modsDirURL {
    return [[self modsStorageRoot] URLByAppendingPathComponent:@"mods" isDirectory:YES];
}

- (NSURL *)modlistJSONURL {
    return [[self modsStorageRoot] URLByAppendingPathComponent:@"modlist.json"];
}

- (NSURL *)loadOrderJSONURL {
    return [[self modsStorageRoot] URLByAppendingPathComponent:@"loadorder.json"];
}

- (NSURL *)modFolderURLForEntry:(FNVModEntry *)entry {
    return [[self modsDirURL] URLByAppendingPathComponent:entry.folderName isDirectory:YES];
}

- (void)configureWithGameRoot:(NSURL *)gameRoot {
    if (!gameRoot) return;
    if (self.gameRoot && [self.gameRoot.path isEqualToString:gameRoot.path] && self.mutablePlugins.count > 0) {
        return;
    }
    self.gameRoot = gameRoot;
    [self reload];
}

- (void)reload {
    if (!self.gameRoot) return;
    self.configurationError = nil;
    [self loadModList];
    [self loadSavedLoadOrder];
    [self rebuildPluginListAndMissingMasters];
    [self recomputeConflicts];
}

#pragma mark - Persistence

static BOOL SafeComponent(NSString *value) {
    return [value isKindOfClass:NSString.class] && value.length &&
        ![value isEqualToString:@"."] && ![value isEqualToString:@".."] &&
        ![value containsString:@"/"] && ![value containsString:@"\\"] &&
        [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

static BOOL IsRealDirectory(NSURL *url) {
    struct stat st;
    return url && lstat(url.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

static NSError *ModError(NSString *message) {
    return [NSError errorWithDomain:@"FNVModManager" code:3 userInfo:@{NSLocalizedDescriptionKey:message}];
}

// Both files use the existing array format. Reject the entire snapshot on a
// bad path or duplicate key so a partial read never replaces a good backup.
static NSArray *DecodeConfiguration(NSData *data, BOOL isModList) {
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:NSArray.class]) return nil;
    NSMutableSet *seen = [NSMutableSet set];
    for (NSDictionary *row in json) {
        if (![row isKindOfClass:NSDictionary.class]) return nil;
        NSString *name = row[isModList ? @"folderName" : @"filename"];
        if (!SafeComponent(name) || [seen containsObject:name.lowercaseString]) return nil;
        [seen addObject:name.lowercaseString];
        if (row[@"enabled"] && ![row[@"enabled"] isKindOfClass:NSNumber.class]) return nil;
        if (isModList && row[@"plugins"]) {
            if (![row[@"plugins"] isKindOfClass:NSArray.class]) return nil;
            for (NSString *plugin in row[@"plugins"]) if (!SafeComponent(plugin)) return nil;
        }
    }
    return json;
}

- (NSArray *)readConfiguration:(NSURL *)url {
    BOOL isModList = [url isEqual:self.modlistJSONURL];
    NSURL *backup = [url URLByAppendingPathExtension:@"bak"];
    NSArray *rows = DecodeConfiguration([NSData dataWithContentsOfURL:url], isModList);
    if (rows) return rows;
    rows = DecodeConfiguration([NSData dataWithContentsOfURL:backup], isModList);
    if (rows) {
        fprintf(stderr, "[mods] Recovered %s from backup.\n", url.lastPathComponent.UTF8String);
    } else if ([NSFileManager.defaultManager fileExistsAtPath:url.path] ||
               [NSFileManager.defaultManager fileExistsAtPath:backup.path]) {
        self.configurationError = ModError([NSString stringWithFormat:
            @"Could not read %@ or its backup. Check the files in Mods.", url.lastPathComponent]);
    }
    return rows;
}

- (BOOL)saveConfiguration:(NSArray *)rows atURL:(NSURL *)url {
    NSError *error = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSData *data = [NSJSONSerialization dataWithJSONObject:rows
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&error];
    BOOL isModList = [url isEqual:self.modlistJSONURL];
    BOOL ok = data && [fm createDirectoryAtURL:self.modsStorageRoot withIntermediateDirectories:YES
                                    attributes:nil error:&error] && IsRealDirectory(self.modsStorageRoot);
    if (ok && [fm fileExistsAtPath:url.path]) {
        NSData *previous = [NSData dataWithContentsOfURL:url options:0 error:&error];
        NSArray *oldRows = DecodeConfiguration(previous, isModList);
        NSURL *backup = [url URLByAppendingPathExtension:@"bak"];
        if ([oldRows isEqualToArray:rows]) {
            self.configurationError = nil;
            return YES;
        }
        // Never rotate malformed data over a known-good copy.
        if (oldRows) ok = [previous writeToURL:backup options:NSDataWritingAtomic error:&error];
        else ok = previous && DecodeConfiguration([NSData dataWithContentsOfURL:backup], isModList);
    }
    if (ok && [data writeToURL:url options:NSDataWritingAtomic error:&error]) {
        self.configurationError = nil;
        return YES;
    }
    [self reload];
    self.configurationError = error ?: ModError([NSString stringWithFormat:
        @"Cannot safely update %@. Check the Mods folder and its backup.", url.lastPathComponent]);
    return NO;
}

- (void)loadModList {
    [self.mutableMods removeAllObjects];
    NSArray *json = [self readConfiguration:self.modlistJSONURL];
    if (!IsRealDirectory(self.modsStorageRoot) || !IsRealDirectory(self.modsDirURL)) return;
    for (NSDictionary *d in json) {
        NSString *folder = d[@"folderName"];
        FNVModEntry *m = [FNVModEntry new];
        m.modID = [d[@"modID"] isKindOfClass:NSString.class] ? d[@"modID"] : folder;
        m.name = [d[@"name"] isKindOfClass:NSString.class] ? d[@"name"] : folder;
        m.version = [d[@"version"] isKindOfClass:NSString.class] ? d[@"version"] : @"1.0";
        m.nexusModID = [d[@"nexusModID"] isKindOfClass:NSNumber.class] ? [d[@"nexusModID"] integerValue] : 0;
        m.nexusFileID = [d[@"nexusFileID"] isKindOfClass:NSNumber.class] ? [d[@"nexusFileID"] integerValue] : 0;
        m.folderName = folder;
        m.enabled = [d[@"enabled"] isKindOfClass:NSNumber.class] ? [d[@"enabled"] boolValue] : YES;
        m.fileCount = [d[@"fileCount"] isKindOfClass:NSNumber.class] ? [d[@"fileCount"] unsignedIntegerValue] : 0;
        m.totalBytes = [d[@"totalBytes"] isKindOfClass:NSNumber.class] ? [d[@"totalBytes"] unsignedLongLongValue] : 0;
        m.plugins = [d[@"plugins"] isKindOfClass:NSArray.class] ? d[@"plugins"] : @[];
        m.hasSKSEDll = [d[@"hasSKSEDll"] isKindOfClass:NSNumber.class] ? [d[@"hasSKSEDll"] boolValue] : NO;
        m.seCompatibilityWarning = [d[@"seCompatibilityWarning"] isKindOfClass:NSString.class] ? d[@"seCompatibilityWarning"] : nil;
        m.installedTimestamp = [d[@"installedTimestamp"] isKindOfClass:NSNumber.class] ? [d[@"installedTimestamp"] doubleValue] : 0;
        if (IsRealDirectory([self modFolderURLForEntry:m])) {
            [self.mutableMods addObject:m];
        }
    }
}

- (BOOL)saveModList {
    if (!self.gameRoot) return NO;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self.mutableMods.count];
    for (FNVModEntry *m in self.mutableMods) {
        NSMutableDictionary *d = [@{
            @"modID": m.modID ?: @"",
            @"name": m.name ?: @"",
            @"version": m.version ?: @"1.0",
            @"nexusModID": @(m.nexusModID),
            @"nexusFileID": @(m.nexusFileID),
            @"folderName": m.folderName ?: @"",
            @"enabled": @(m.enabled),
            @"fileCount": @(m.fileCount),
            @"totalBytes": @(m.totalBytes),
            @"plugins": m.plugins ?: @[],
            @"hasSKSEDll": @(m.hasSKSEDll),
            @"installedTimestamp": @(m.installedTimestamp),
        } mutableCopy];
        if (m.seCompatibilityWarning.length) {
            d[@"seCompatibilityWarning"] = m.seCompatibilityWarning;
        }
        [arr addObject:d];
    }
    return [self saveConfiguration:arr atURL:self.modlistJSONURL];
}

- (void)loadSavedLoadOrder {
    NSMutableDictionary *enabledMap = [NSMutableDictionary dictionary];
    NSMutableArray *order = [NSMutableArray array];
    NSArray *json = [self readConfiguration:self.loadOrderJSONURL];
    if (json) {
        for (NSDictionary *row in json) {
            NSString *low = [row[@"filename"] lowercaseString];
            [order addObject:low];
            if (row[@"enabled"]) enabledMap[low] = row[@"enabled"];
        }
    } else {
        // Seed initial state from existing plugins.txt if present
        NSURL *userDir = [self.gameRoot URLByAppendingPathComponent:@"UserDocuments" isDirectory:YES];
        NSString *pluginsTxt = [userDir.path stringByAppendingPathComponent:@"LocalAppData/Skyrim/plugins.txt"];
        NSString *txt = [NSString stringWithContentsOfFile:pluginsTxt encoding:NSISOLatin1StringEncoding error:NULL];
        if (txt.length) {
            for (NSString *raw in [txt componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (!line.length || [line hasPrefix:@"#"]) continue;
                if ([line hasPrefix:@"*"]) line = [line substringFromIndex:1];
                NSString *low = line.lowercaseString;
                [order addObject:low];
                enabledMap[low] = @YES;
            }
        }
    }
    self.savedPluginEnabledByLower = [enabledMap copy];
    self.savedPluginOrderLower = [order copy];
}

- (BOOL)saveLoadOrder {
    if (!self.gameRoot) return NO;
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self.mutablePlugins.count];
    NSMutableDictionary *enabledMap = [NSMutableDictionary dictionary];
    NSMutableArray *order = [NSMutableArray array];
    for (FNVPluginEntry *p in self.mutablePlugins) {
        [arr addObject:@{@"filename": p.filename, @"enabled": @(p.enabled)}];
        NSString *low = p.filename.lowercaseString;
        [order addObject:low];
        enabledMap[low] = @(p.enabled);
    }
    // Keep hidden slots in the JSON only. Disabled mods must not leak
    // into the active text files, VFS, or master dependency checks.
    NSMutableDictionary<NSString *, NSString *> *hidden = [NSMutableDictionary dictionary];
    for (FNVModEntry *m in self.mutableMods) {
        if (m.enabled) continue;
        for (NSString *filename in m.plugins) hidden[filename.lowercaseString] = filename;
    }
    NSUInteger slot = 0;
    for (NSString *low in self.savedPluginOrderLower) {
        if (hidden[low] && !enabledMap[low]) {
            NSUInteger idx = MIN(slot, order.count);
            NSNumber *enabled = self.savedPluginEnabledByLower[low] ?: @YES;
            [arr insertObject:@{@"filename":hidden[low], @"enabled":enabled} atIndex:idx];
            [order insertObject:low atIndex:idx];
            enabledMap[low] = enabled;
        }
        if (enabledMap[low]) slot++;
    }
    if (![self saveConfiguration:arr atURL:self.loadOrderJSONURL]) return NO;
    self.savedPluginOrderLower = [order copy];
    self.savedPluginEnabledByLower = [enabledMap copy];
    return YES;
}

#pragma mark - Plugins & Conflict Inspection

+ (NSArray<NSString *> *)officialPluginOrder {
    return @[
        @"skyrim.esm",
        @"update.esm",
        @"dawnguard.esm",
        @"hearthfires.esm",
        @"dragonborn.esm",
        @"highrestexturepack01.esp",
        @"highrestexturepack02.esp",
        @"highrestexturepack03.esp",
    ];
}

- (void)rebuildPluginListAndMissingMasters {
    NSMutableDictionary<NSString *, FNVPluginEntry *> *byLower = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *discoveredOrder = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *official = [FNVModManager officialPluginOrder];

    // 1. Vanilla Data/ plugins
    NSURL *vanillaData = [self.gameRoot URLByAppendingPathComponent:@"Data" isDirectory:YES];
    NSArray<NSString *> *vanillaItems = [fm contentsOfDirectoryAtPath:vanillaData.path error:NULL] ?: @[];
    for (NSString *item in vanillaItems) {
        NSString *low = item.lowercaseString;
        if (![low hasSuffix:@".esm"] && ![low hasSuffix:@".esp"]) continue;
        NSString *full = [vanillaData.path stringByAppendingPathComponent:item];
        FNVTES4PluginInfo *info = FNVParseTES4PluginAtPath(full);
        FNVPluginEntry *pe = [FNVPluginEntry new];
        pe.filename = item;
        pe.isMaster = info ? info.isMaster : [low hasSuffix:@".esm"];
        pe.isOfficial = [official containsObject:low];
        pe.isLocked = [low isEqualToString:@"skyrim.esm"] || [low isEqualToString:@"update.esm"];
        pe.requiredMasters = info.requiredMasters ?: @[];
        pe.formVersion = info ? info.formVersion : 0;
        NSNumber *savedEn = self.savedPluginEnabledByLower[low];
        pe.enabled = pe.isLocked ? YES : (savedEn ? savedEn.boolValue : pe.isOfficial);
        byLower[low] = pe;
        [discoveredOrder addObject:low];
    }

    // 2. Enabled mods (lowest -> highest priority; higher overwrites source info if same plugin exists)
    for (FNVModEntry *m in self.mutableMods) {
        if (!m.enabled) continue;
        NSURL *mDir = [self modFolderURLForEntry:m];
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:mDir.path error:NULL] ?: @[];
        for (NSString *item in items) {
            NSString *low = item.lowercaseString;
            if (![low hasSuffix:@".esm"] && ![low hasSuffix:@".esp"]) continue;
            NSString *full = [mDir.path stringByAppendingPathComponent:item];
            FNVTES4PluginInfo *info = FNVParseTES4PluginAtPath(full);
            FNVPluginEntry *pe = byLower[low] ?: [FNVPluginEntry new];
            if (!byLower[low]) [discoveredOrder addObject:low];
            pe.filename = item;
            pe.isMaster = info ? info.isMaster : [low hasSuffix:@".esm"];
            pe.isOfficial = [official containsObject:low];
            pe.isLocked = [low isEqualToString:@"skyrim.esm"] || [low isEqualToString:@"update.esm"];
            pe.sourceModID = m.modID;
            pe.sourceModName = m.name;
            pe.requiredMasters = info.requiredMasters ?: @[];
            pe.formVersion = info ? info.formVersion : 0;
            NSNumber *savedEn = self.savedPluginEnabledByLower[low];
            pe.enabled = pe.isLocked ? YES : (savedEn ? savedEn.boolValue : YES);
            byLower[low] = pe;
        }
    }

    // Order by saved load order first, then remaining in canonical order (official -> masters -> esp)
    NSMutableArray<FNVPluginEntry *> *sorted = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *low in self.savedPluginOrderLower) {
        FNVPluginEntry *pe = byLower[low];
        if (pe && ![seen containsObject:low]) {
            [sorted addObject:pe];
            [seen addObject:low];
        }
    }
    NSMutableArray<FNVPluginEntry *> *rem = [NSMutableArray array];
    for (NSString *low in discoveredOrder) {
        if (![seen containsObject:low] && byLower[low]) {
            [rem addObject:byLower[low]];
            [seen addObject:low];
        }
    }
    [rem sortUsingComparator:^NSComparisonResult(FNVPluginEntry *a, FNVPluginEntry *b) {
        NSUInteger ia = [official indexOfObject:a.filename.lowercaseString];
        NSUInteger ib = [official indexOfObject:b.filename.lowercaseString];
        if (ia != NSNotFound && ib != NSNotFound) return ia < ib ? NSOrderedAscending : NSOrderedDescending;
        if (ia != NSNotFound) return NSOrderedAscending;
        if (ib != NSNotFound) return NSOrderedDescending;
        if (a.isMaster != b.isMaster) return a.isMaster ? NSOrderedAscending : NSOrderedDescending;
        return [a.filename localizedCaseInsensitiveCompare:b.filename];
    }];
    [sorted addObjectsFromArray:rem];

    // Enforce masters always precede non-master plugins (keeping relative order within each group)
    NSMutableArray<FNVPluginEntry *> *mastersOnly = [NSMutableArray array];
    NSMutableArray<FNVPluginEntry *> *espsOnly = [NSMutableArray array];
    for (FNVPluginEntry *pe in sorted) {
        if (pe.isMaster) [mastersOnly addObject:pe];
        else [espsOnly addObject:pe];
    }
    // A hand-edited list or initial plugins.txt can omit the base master.
    FNVPluginEntry *base = byLower[@"skyrim.esm"];
    if (base) {
        [mastersOnly removeObjectIdenticalTo:base];
        [mastersOnly insertObject:base atIndex:0];
    }
    [self.mutablePlugins removeAllObjects];
    [self.mutablePlugins addObjectsFromArray:mastersOnly];
    [self.mutablePlugins addObjectsFromArray:espsOnly];

    [self refreshMissingMasters];
}

- (void)refreshMissingMasters {
    NSMutableSet<NSString *> *activePreceding = [NSMutableSet set];
    for (FNVPluginEntry *pe in self.mutablePlugins) {
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        for (NSString *req in pe.requiredMasters) {
            if (![activePreceding containsObject:req.lowercaseString]) {
                [missing addObject:req];
            }
        }
        pe.missingMasters = [missing copy];
        if (pe.enabled) {
            [activePreceding addObject:pe.filename.lowercaseString];
        }
    }
}

- (void)recomputeConflicts {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableDictionary<NSString *, NSMutableArray<FNVModEntry *> *> *ownersByRelLower = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *displayRelByLower = [NSMutableDictionary dictionary];

    for (FNVModEntry *m in self.mutableMods) {
        m.overwritesCount = 0;
        m.overwrittenByCount = 0;
        if (!m.enabled) continue;
        NSURL *root = [self modFolderURLForEntry:m];
        NSString *rootPath = root.URLByStandardizingPath.path;
        NSString *prefix = [rootPath hasSuffix:@"/"] ? rootPath : [rootPath stringByAppendingString:@"/"];
        NSDirectoryEnumerator *de = [fm enumeratorAtURL:root
                            includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                               options:NSDirectoryEnumerationSkipsHiddenFiles
                                          errorHandler:nil];
        for (NSURL *u in de) {
            NSNumber *isReg = nil;
            [u getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:NULL];
            if (!isReg.boolValue) continue;
            NSString *full = u.URLByStandardizingPath.path;
            if (![full hasPrefix:prefix]) continue;
            NSString *rel = [full substringFromIndex:prefix.length];
            NSString *relLow = rel.lowercaseString;
            if ([relLow hasPrefix:@"fomod/"]) continue;
            displayRelByLower[relLow] = rel;
            NSMutableArray *list = ownersByRelLower[relLow];
            if (!list) {
                list = [NSMutableArray array];
                ownersByRelLower[relLow] = list;
            }
            [list addObject:m];
        }
    }

    NSMutableArray<FNVModFileConflict *> *conflicts = [NSMutableArray array];
    for (NSString *relLow in ownersByRelLower) {
        NSArray<FNVModEntry *> *owners = ownersByRelLower[relLow];
        if (owners.count < 2) continue;
        FNVModEntry *winner = owners.lastObject; // highest priority
        NSMutableArray<NSString *> *loserIDs = [NSMutableArray array];
        NSMutableArray<NSString *> *loserNames = [NSMutableArray array];
        for (NSUInteger i = 0; i + 1 < owners.count; i++) {
            FNVModEntry *loser = owners[i];
            loser.overwrittenByCount++;
            winner.overwritesCount++;
            [loserIDs addObject:loser.modID];
            [loserNames addObject:loser.name];
        }
        FNVModFileConflict *c = [FNVModFileConflict new];
        c.relativePath = displayRelByLower[relLow] ?: relLow;
        c.winnerModID = winner.modID;
        c.winnerModName = winner.name;
        c.loserModIDs = [loserIDs copy];
        c.loserModNames = [loserNames copy];
        [conflicts addObject:c];
    }
    [conflicts sortUsingComparator:^NSComparisonResult(FNVModFileConflict *a, FNVModFileConflict *b) {
        return [a.relativePath localizedCaseInsensitiveCompare:b.relativePath];
    }];
    self.cachedConflicts = [conflicts copy];
}

- (void)conflictsForModID:(NSString *)modID
               overwrites:(NSArray<FNVModFileConflict *> * _Nullable * _Nullable)outOverwrites
            overwrittenBy:(NSArray<FNVModFileConflict *> * _Nullable * _Nullable)outOverwrittenBy {
    NSMutableArray *wins = [NSMutableArray array];
    NSMutableArray *losses = [NSMutableArray array];
    for (FNVModFileConflict *c in self.cachedConflicts) {
        if ([c.winnerModID isEqualToString:modID]) {
            [wins addObject:c];
        } else if ([c.loserModIDs containsObject:modID]) {
            [losses addObject:c];
        }
    }
    if (outOverwrites) *outOverwrites = [wins copy];
    if (outOverwrittenBy) *outOverwrittenBy = [losses copy];
}

#pragma mark - Installing & Managing Mods

static NSString *SanitizedFolderComponent(NSString *name) {
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|."];
    NSString *s = [[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (s.length > 48) s = [s substringToIndex:48];
    return s.length ? s : @"Mod";
}

// Verify a replacement in staging before it can modify the active list.
static BOOL PackageHasFiles(NSURL *folder, NSArray<NSString *> *required) {
    for (NSString *path in required) {
        struct stat st;
        NSURL *url = [folder URLByAppendingPathComponent:path];
        if (lstat(url.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) || st.st_size <= 0) return NO;
    }
    return YES;
}

static NSArray<NSString *> *NativePackFiles(void) {
    return @[
        @"FISS.esp",
        @"Scripts/ConsoleUtil.pex",
        @"Scripts/FISSFactory.pex",
        @"Scripts/MfgConsoleFunc.pex",
        @"Scripts/PapyrusUtil.pex",
        @"Scripts/StorageUtil.pex",
        @"Scripts/JsonUtil.pex",
        @"Scripts/MiscUtil.pex",
        @"Scripts/ActorUtil.pex",
        @"Scripts/JContainers.pex",
        @"Scripts/JValue.pex",
        @"Scripts/JMap.pex",
        @"Scripts/JArray.pex",
        @"Scripts/JDB.pex"
    ];
}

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
                 completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion {
    [self installArchiveAtURL:archiveURL suggestedName:name nexusModID:nexusModID nexusFileID:nexusFileID
                      version:version pathMapper:customMapper requiredFiles:@[] progress:progress completion:completion];
}

- (void)installArchiveAtURL:(NSURL *)archiveURL
              suggestedName:(NSString *)name
                 nexusModID:(NSInteger)nexusModID
                nexusFileID:(NSInteger)nexusFileID
                    version:(NSString *)version
                 pathMapper:(NSString * _Nullable (^ _Nullable)(NSString *archivePath))customMapper
              requiredFiles:(NSArray<NSString *> *)required
                   progress:(void (^ _Nullable)(NSUInteger doneFiles,
                                                NSUInteger totalFiles,
                                                uint64_t doneBytes,
                                                uint64_t totalBytes))progress
                 completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion {
    if (!self.gameRoot) {
        if (completion) {
            NSError *e = [NSError errorWithDomain:@"FNVModManager" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Game folder not configured."}];
            completion(nil, e);
        }
        return;
    }

    NSURL *modsDir = [self modsDirURL];
    NSString *cleanName = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!cleanName.length) cleanName = archiveURL.URLByDeletingPathExtension.lastPathComponent ?: @"Installed Mod";
    NSString *cleanVer = version.length ? version : @"1.0";
    NSString *uuid8 = [NSUUID.UUID.UUIDString substringToIndex:8].lowercaseString;
    NSString *folderName = [NSString stringWithFormat:@"%@-%@", SanitizedFolderComponent(cleanName), uuid8];
    NSURL *stagingDir = [modsDir URLByAppendingPathComponent:[NSString stringWithFormat:@".staging-%@", uuid8] isDirectory:YES];
    NSURL *finalDir = [modsDir URLByAppendingPathComponent:folderName isDirectory:YES];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *err = nil;
        if (![fm createDirectoryAtURL:modsDir withIntermediateDirectories:YES attributes:nil error:&err] ||
            !IsRealDirectory(modsDir.URLByDeletingLastPathComponent) || !IsRealDirectory(modsDir) ||
            ![fm createDirectoryAtURL:stagingDir withIntermediateDirectories:NO attributes:nil error:&err]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, err ?: ModError(@"Cannot create a safe staging directory in Mods."));
            });
            return;
        }
        NSArray<FNVModArchiveEntry *> *entries = [FNVModArchive listEntriesAtURL:archiveURL error:&err];
        if (!entries) {
            [fm removeItemAtURL:stagingDir error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, err);
            });
            return;
        }

        NSString *smartPrefix = customMapper ? nil : [FNVModArchive detectSmartRootPrefixForEntries:entries];
        NSString * (^effectiveMapper)(NSString *) = ^NSString * _Nullable(NSString *archivePath) {
            if (customMapper) {
                return customMapper(archivePath);
            }
            NSString *rel = archivePath;
            if (smartPrefix.length) {
                if (![archivePath.lowercaseString hasPrefix:smartPrefix.lowercaseString]) {
                    return nil;
                }
                rel = [archivePath substringFromIndex:smartPrefix.length];
            }
            NSString *low = rel.lowercaseString;
            if ([low hasPrefix:@"fomod/"] || [low isEqualToString:@"fomod"]) return nil;
            return rel;
        };

        BOOL extracted = [FNVModArchive extractArchiveAtURL:archiveURL
                                                toDirectory:stagingDir
                                                 pathMapper:effectiveMapper
                                                   progress:progress
                                                      error:&err];
        if (!extracted) {
            [fm removeItemAtURL:stagingDir error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, err);
            });
            return;
        }

        // Inspect extracted contents
        NSUInteger fileCount = 0;
        uint64_t totalBytes = 0;
        NSMutableArray<NSString *> *plugins = [NSMutableArray array];
        BOOL hasSKSEDll = NO;
        BOOL hasESL = NO;
        BOOL hasSEPlugin = NO;
        BOOL hasSEBSA = NO;

        NSString *stagingStd = stagingDir.URLByStandardizingPath.path;
        NSString *stagingPrefix = [stagingStd hasSuffix:@"/"] ? stagingStd : [stagingStd stringByAppendingString:@"/"];
        NSDirectoryEnumerator *de = [fm enumeratorAtURL:stagingDir
                            includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                               options:0
                                          errorHandler:nil];
        for (NSURL *u in de) {
            NSNumber *isReg = nil, *fsize = nil;
            [u getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:NULL];
            if (!isReg.boolValue) continue;
            [u getResourceValue:&fsize forKey:NSURLFileSizeKey error:NULL];
            fileCount++;
            totalBytes += fsize.unsignedLongLongValue;

            NSString *full = u.URLByStandardizingPath.path;
            if (![full hasPrefix:stagingPrefix]) continue;
            NSString *rel = [full substringFromIndex:stagingPrefix.length];
            NSString *relLow = rel.lowercaseString;

            if ([relLow hasPrefix:@"skse/plugins/"] && [relLow hasSuffix:@".dll"]) {
                NSString *dllBase = relLow.lastPathComponent;
                if (![[self.class supportedNativeSKSEDllNames] containsObject:dllBase]) {
                    hasSKSEDll = YES;
                }
            }
            if (![rel containsString:@"/"]) {
                if ([relLow hasSuffix:@".esl"]) {
                    hasESL = YES;
                } else if ([relLow hasSuffix:@".esm"] || [relLow hasSuffix:@".esp"]) {
                    [plugins addObject:rel];
                    FNVTES4PluginInfo *pinfo = FNVParseTES4PluginAtPath(full);
                    if (pinfo && pinfo.formVersion >= 44) {
                        hasSEPlugin = YES;
                    }
                    if (pinfo && pinfo.isLightFlag) {
                        hasESL = YES;
                    }
                } else if ([relLow hasSuffix:@".bsa"]) {
                    if (ReadBSAVersionAtPath(full) >= 105) {
                        hasSEBSA = YES;
                    }
                }
            }
        }

        if (fileCount == 0 || !PackageHasFiles(stagingDir, required)) {
            [fm removeItemAtURL:stagingDir error:NULL];
            NSError *emptyErr = [NSError errorWithDomain:@"FNVModManager"
                                                    code:2
                                                userInfo:@{NSLocalizedDescriptionKey: @"The archive is empty or missing required package files."}];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, emptyErr);
            });
            return;
        }

        if (![fm moveItemAtURL:stagingDir toURL:finalDir error:&err]) {
            [fm removeItemAtURL:stagingDir error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(nil, err);
            });
            return;
        }

        NSMutableArray<NSString *> *warnings = [NSMutableArray array];
        if (hasESL || hasSEPlugin || hasSEBSA) {
            [warnings addObject:@"Appears built for Skyrim Special Edition (SSE); SKYgame runs Skyrim LE (2011)."];
        }
        if (hasSKSEDll) {
            [warnings addObject:@"SKSE 1.7.3 runtime is built-in natively, but third-party Windows x86 SKSE DLL plugins cannot execute on iOS."];
        }

        FNVModEntry *mod = [FNVModEntry new];
        mod.modID = uuid8;
        mod.name = cleanName;
        mod.version = cleanVer;
        mod.nexusModID = nexusModID;
        mod.nexusFileID = nexusFileID;
        mod.folderName = folderName;
        mod.enabled = YES;
        mod.fileCount = fileCount;
        mod.totalBytes = totalBytes;
        mod.plugins = [plugins copy];
        mod.hasSKSEDll = hasSKSEDll;
        mod.seCompatibilityWarning = warnings.count ? [warnings componentsJoinedByString:@" "] : nil;
        mod.installedTimestamp = NSDate.date.timeIntervalSince1970;

        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.modsDirURL isEqual:modsDir]) {
                [fm removeItemAtURL:finalDir error:NULL];
                if (completion) completion(nil, ModError(@"The game folder changed during installation."));
                return;
            }
            [self.mutableMods addObject:mod];
            if (![self saveModList]) {
                [fm removeItemAtURL:finalDir error:NULL];
                if (completion) completion(nil, self.configurationError);
                return;
            }
            [self rebuildPluginListAndMissingMasters];
            [self saveLoadOrder];
            [self recomputeConflicts];
            [self syncPluginsTxtAndIni];
            if (completion) completion(mod, nil);
        });
    });
}

- (void)setModAtIndex:(NSUInteger)index enabled:(BOOL)enabled {
    if (index >= self.mutableMods.count) return;
    FNVModEntry *m = self.mutableMods[index];
    if (m.enabled == enabled) return;
    m.enabled = enabled;
    if (![self saveModList]) return;
    [self rebuildPluginListAndMissingMasters];
    [self saveLoadOrder];
    [self recomputeConflicts];
    [self syncPluginsTxtAndIni];
}

- (void)moveModFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx {
    if (fromIdx >= self.mutableMods.count || toIdx >= self.mutableMods.count || fromIdx == toIdx) return;
    FNVModEntry *item = self.mutableMods[fromIdx];
    [self.mutableMods removeObjectAtIndex:fromIdx];
    [self.mutableMods insertObject:item atIndex:toIdx];
    if (![self saveModList]) return;
    // A higher-priority mod can replace an ESP, including its master list.
    [self rebuildPluginListAndMissingMasters];
    [self saveLoadOrder];
    [self recomputeConflicts];
    [self syncPluginsTxtAndIni];
}

- (void)renameModAtIndex:(NSUInteger)index toName:(NSString *)newName {
    if (index >= self.mutableMods.count) return;
    NSString *trimmed = [newName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return;
    self.mutableMods[index].name = trimmed;
    if (![self saveModList]) return;
    [self rebuildPluginListAndMissingMasters];
    [self recomputeConflicts];
}

- (BOOL)uninstallModAtIndex:(NSUInteger)index error:(NSError **)error {
    if (index >= self.mutableMods.count) return NO;
    FNVModEntry *m = self.mutableMods[index];
    NSURL *folder = [self modFolderURLForEntry:m];
    if (!SafeComponent(m.folderName) || !IsRealDirectory(self.modsStorageRoot) ||
        !IsRealDirectory(self.modsDirURL) || !IsRealDirectory(folder)) {
        if (error) *error = ModError(@"The installed mod folder has changed. Reload the list.");
        return NO;
    }
    // Persist the removal before deleting the files. A write failure must
    // leave the installed mod available on the next launch.
    [self.mutableMods removeObjectAtIndex:index];
    if (![self saveModList]) {
        if (error) *error = self.configurationError;
        return NO;
    }
    if (![NSFileManager.defaultManager removeItemAtURL:folder error:error]) {
        [self.mutableMods insertObject:m atIndex:index];
        [self saveModList];
        return NO;
    }
    [self rebuildPluginListAndMissingMasters];
    [self saveLoadOrder];
    [self recomputeConflicts];
    [self syncPluginsTxtAndIni];
    return YES;
}

#pragma mark - Plugin Load Order Actions

- (void)setPluginAtIndex:(NSUInteger)index enabled:(BOOL)enabled {
    if (index >= self.mutablePlugins.count) return;
    FNVPluginEntry *pe = self.mutablePlugins[index];
    if (pe.isLocked && !enabled) return;
    pe.enabled = enabled;
    [self refreshMissingMasters];
    if ([self saveLoadOrder]) [self syncPluginsTxtAndIni];
}

- (void)movePluginFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx {
    if (fromIdx >= self.mutablePlugins.count || toIdx >= self.mutablePlugins.count || fromIdx == toIdx) return;
    FNVPluginEntry *moving = self.mutablePlugins[fromIdx];
    // Prevent moving Skyrim.esm off slot 0, or crossing master/non-master boundary
    if ([moving.filename.lowercaseString isEqualToString:@"skyrim.esm"]) return;
    FNVPluginEntry *target = self.mutablePlugins[toIdx];
    if (moving.isMaster != target.isMaster) return;
    if ([target.filename.lowercaseString isEqualToString:@"skyrim.esm"] && toIdx == 0) return;

    [self.mutablePlugins removeObjectAtIndex:fromIdx];
    [self.mutablePlugins insertObject:moving atIndex:toIdx];
    [self refreshMissingMasters];
    if ([self saveLoadOrder]) [self syncPluginsTxtAndIni];
}

- (void)autoSortPlugins {
    NSArray<NSString *> *official = [FNVModManager officialPluginOrder];
    NSMutableArray<FNVPluginEntry *> *masters = [NSMutableArray array];
    NSMutableArray<FNVPluginEntry *> *esps = [NSMutableArray array];
    for (FNVPluginEntry *p in self.mutablePlugins) {
        if (p.isMaster) [masters addObject:p];
        else [esps addObject:p];
    }

    // Topological sort respecting requiredMasters (tie-breaking by official order, then current relative order)
    NSArray<FNVPluginEntry *> * (^topoSort)(NSArray<FNVPluginEntry *> *) = ^NSArray<FNVPluginEntry *> *(NSArray<FNVPluginEntry *> *group) {
        NSMutableArray<FNVPluginEntry *> *remaining = [group mutableCopy];
        [remaining sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(FNVPluginEntry *a, FNVPluginEntry *b) {
            NSUInteger ia = [official indexOfObject:a.filename.lowercaseString];
            NSUInteger ib = [official indexOfObject:b.filename.lowercaseString];
            if (ia != NSNotFound && ib != NSNotFound) return ia < ib ? NSOrderedAscending : NSOrderedDescending;
            if (ia != NSNotFound) return NSOrderedAscending;
            if (ib != NSNotFound) return NSOrderedDescending;
            return NSOrderedSame;
        }];

        NSMutableSet<NSString *> *inGroup = [NSMutableSet set];
        for (FNVPluginEntry *p in remaining) [inGroup addObject:p.filename.lowercaseString];

        NSMutableArray<FNVPluginEntry *> *sorted = [NSMutableArray arrayWithCapacity:remaining.count];
        NSMutableSet<NSString *> *placed = [NSMutableSet set];
        while (remaining.count > 0) {
            NSUInteger picked = NSNotFound;
            for (NSUInteger i = 0; i < remaining.count; i++) {
                FNVPluginEntry *cand = remaining[i];
                BOOL ready = YES;
                for (NSString *req in cand.requiredMasters) {
                    NSString *rl = req.lowercaseString;
                    if ([inGroup containsObject:rl] && ![placed containsObject:rl]) {
                        ready = NO;
                        break;
                    }
                }
                if (ready) {
                    picked = i;
                    break;
                }
            }
            if (picked == NSNotFound) picked = 0; // Cycle fallback: take earliest
            FNVPluginEntry *chosen = remaining[picked];
            [sorted addObject:chosen];
            [placed addObject:chosen.filename.lowercaseString];
            [remaining removeObjectAtIndex:picked];
        }
        return sorted;
    };

    [self.mutablePlugins removeAllObjects];
    [self.mutablePlugins addObjectsFromArray:topoSort(masters)];
    [self.mutablePlugins addObjectsFromArray:topoSort(esps)];
    [self refreshMissingMasters];
    if ([self saveLoadOrder]) [self syncPluginsTxtAndIni];
}

#pragma mark - Skyrim Output Sync (plugins.txt, INI, C VFS)

- (void)syncPluginsTxtAndIni {
    if (!self.gameRoot) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *userDir = [self.gameRoot URLByAppendingPathComponent:@"UserDocuments" isDirectory:YES];
    NSString *localSkyrimDir = [userDir.path stringByAppendingPathComponent:@"LocalAppData/Skyrim"];
    [fm createDirectoryAtPath:localSkyrimDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSMutableArray<NSString *> *active = [NSMutableArray array];
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    for (FNVPluginEntry *pe in self.mutablePlugins) {
        [all addObject:pe.filename];
        if (pe.enabled) [active addObject:pe.filename];
    }

    if (active.count > 0) {
        NSString *pluginsTxt = [localSkyrimDir stringByAppendingPathComponent:@"plugins.txt"];
        NSString *body = [[active componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
        [body writeToFile:pluginsTxt atomically:YES encoding:NSISOLatin1StringEncoding error:NULL];
    }
    if (all.count > 0) {
        NSString *loadOrderTxt = [localSkyrimDir stringByAppendingPathComponent:@"loadorder.txt"];
        NSString *body = [[all componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
        [body writeToFile:loadOrderTxt atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }

    if (self.enabledModCount > 0) {
        NSString *skyrimIni = [userDir.path stringByAppendingPathComponent:@"My Games/Skyrim/Skyrim.ini"];
        if ([fm fileExistsAtPath:skyrimIni]) {
            FNVIniMergeFile(skyrimIni, @[
                [FNVIniEntry section:@"Archive" key:@"bInvalidateOlderFiles" value:@"1"]
            ], @"before-ios-mods");
        }
    }
}

- (BOOL)applyToVFS {
    mod_vfs_reset();
    if (!self.gameRoot) return NO;
    NSMutableArray<NSString *> *modPaths = [NSMutableArray array];
    for (FNVModEntry *m in self.mutableMods) {
        if (m.enabled) [modPaths addObject:[self modFolderURLForEntry:m].path];
    }
    if (!modPaths.count) return YES;
    if (!IsRealDirectory(self.modsStorageRoot) || !IsRealDirectory(self.modsDirURL)) return NO;

    const char **cDirs = calloc(modPaths.count, sizeof(char *));
    if (!cDirs) return NO;
    for (NSUInteger i = 0; i < modPaths.count; i++) {
        cDirs[i] = modPaths[i].fileSystemRepresentation;
    }
    BOOL mounted = mod_vfs_configure(self.gameRoot.fileSystemRepresentation, cDirs, modPaths.count);
    free(cDirs);
    if (!mounted) {
        fprintf(stderr, "[mods] Failed to index enabled mods. Check storage and installed folders.\n");
        return NO;
    }

    NSUInteger count = self.enabledPluginCount;
    if (count) {
        const char **cPlugins = calloc(count, sizeof(char *));
        if (!cPlugins) {
            mod_vfs_reset();
            return NO;
        }
        NSUInteger idx = 0;
        for (FNVPluginEntry *pe in self.mutablePlugins) {
            if (pe.enabled) cPlugins[idx++] = pe.filename.UTF8String;
        }
        mod_vfs_set_plugin_order(cPlugins, idx);
        free(cPlugins);
    }
    return YES;
}

static BOOL DirectoryHasSKSEScriptPex(NSURL *dataRootURL) {
    if (!dataRootURL) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSURL *> *top = [fm contentsOfDirectoryAtURL:dataRootURL
                              includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                   error:NULL];
    for (NSURL *dir in top) {
        if (![dir.lastPathComponent.lowercaseString isEqualToString:@"scripts"]) continue;
        NSArray<NSURL *> *scripts = [fm contentsOfDirectoryAtURL:dir
                                      includingPropertiesForKeys:nil
                                                         options:NSDirectoryEnumerationSkipsHiddenFiles
                                                           error:NULL];
        for (NSURL *f in scripts) {
            if ([f.lastPathComponent.lowercaseString isEqualToString:@"skse.pex"]) {
                return YES;
            }
        }
    }
    return NO;
}

- (BOOL)hasSKSEScriptsInstalled {
    for (FNVModEntry *m in self.mutableMods) {
        if (!m.enabled) continue;
        if (DirectoryHasSKSEScriptPex([self modFolderURLForEntry:m])) {
            return YES;
        }
    }
    if (self.gameRoot) {
        NSURL *dataDir = [self.gameRoot URLByAppendingPathComponent:@"Data" isDirectory:YES];
        if (DirectoryHasSKSEScriptPex(dataDir)) {
            return YES;
        }
    }
    return NO;
}

- (void)installSKSEScriptsFromArchiveAtURL:(NSURL *)archiveURL
                                  progress:(void (^)(NSUInteger doneFiles,
                                                     NSUInteger totalFiles,
                                                     uint64_t doneBytes,
                                                     uint64_t totalBytes))progress
                                completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion {
    static NSString * const kSKSEScriptsModName = @"SKSE 1.7.3 Scripts";
    [self installArchiveAtURL:archiveURL
                suggestedName:kSKSEScriptsModName
                   nexusModID:0
                  nexusFileID:0
                      version:@"1.7.3"
                   pathMapper:^NSString * _Nullable(NSString *archivePath) {
        NSString *norm = [archivePath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        while ([norm hasPrefix:@"./"] || [norm hasPrefix:@"/"]) {
            norm = [norm substringFromIndex:([norm hasPrefix:@"./"] ? 2 : 1)];
        }
        NSString *low = norm.lowercaseString;
        if (![low hasSuffix:@".pex"] || [norm containsString:@".."]) return nil;
        NSString *tail = nil;
        NSRange dsRange = [low rangeOfString:@"data/scripts/"];
        if (dsRange.location != NSNotFound) {
            tail = [norm substringFromIndex:NSMaxRange(dsRange)];
        } else if ([low hasPrefix:@"scripts/"]) {
            tail = [norm substringFromIndex:8];
        }
        if (!tail.length) return nil;
        // Keep a flat Scripts/<name>.pex layout matching SKSE 1.7.3's Data/Scripts/ directory.
        return [@"Scripts/" stringByAppendingString:tail];
    }
                requiredFiles:@[@"Scripts/SKSE.pex"]
                     progress:progress
                   completion:^(FNVModEntry * _Nullable mod, NSError * _Nullable error) {
        if (!mod || error) {
            if (completion) completion(mod, error);
            return;
        }
        // Replace any earlier "SKSE 1.7.3 Scripts" entry and keep it at base priority index 0.
        for (NSInteger i = (NSInteger)self.mutableMods.count - 1; i >= 0; i--) {
            FNVModEntry *existing = self.mutableMods[(NSUInteger)i];
            if (![existing.modID isEqualToString:mod.modID] &&
                [existing.name isEqualToString:kSKSEScriptsModName]) {
                [self uninstallModAtIndex:(NSUInteger)i error:NULL];
            }
        }
        NSUInteger newIdx = [self.mutableMods indexOfObjectIdenticalTo:mod];
        if (newIdx != NSNotFound && newIdx != 0) {
            [self moveModFromIndex:newIdx toIndex:0];
        }
        if (completion) completion(mod, nil);
    }];
}

+ (NSSet<NSString *> *)supportedNativeSKSEDllNames {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithObjects:
                 @"consoleutil.dll", @"fiss.dll", @"mfgconsolefunc.dll",
                 @"papyrusutil.dll", @"storageutil.dll", @"jcontainers.dll",
                 nil];
    });
    return names;
}

+ (NSString *)bundledSKSEPluginPackVersion {
    return @"2.0";
}

+ (nullable NSURL *)bundledSKSEPluginPackURL {
    return [NSBundle.mainBundle URLForResource:@"SKSEPluginPack" withExtension:@"zip"];
}

- (BOOL)hasLatestSKSEPluginPackInstalled {
    NSString *wantVer = [self.class bundledSKSEPluginPackVersion];
    for (FNVModEntry *m in self.mutableMods) {
        if (!m.enabled) continue;
        if (![m.name isEqualToString:@"SKSE Native Plugin Pack"]) continue;
        if (![m.version isEqualToString:wantVer]) continue;
        NSURL *dir = [self modFolderURLForEntry:m];
        if (PackageHasFiles(dir, NativePackFiles())) return YES;
    }
    return NO;
}

- (void)installBundledSKSEPluginPackWithCompletion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion {
    NSURL *packURL = [self.class bundledSKSEPluginPackURL];
    if (!packURL) {
        NSError *err = [NSError errorWithDomain:@"FNVModManager"
                                           code:404
                                       userInfo:@{NSLocalizedDescriptionKey: @"SKSEPluginPack.zip is missing from the app bundle."}];
        if (completion) completion(nil, err);
        return;
    }
    [self installSKSEPluginPackFromArchiveAtURL:packURL completion:completion];
}

- (void)installSKSEPluginPackFromArchiveAtURL:(NSURL *)archiveURL
                                   completion:(void (^)(FNVModEntry * _Nullable mod, NSError * _Nullable error))completion {
    static NSString * const kPackModName = @"SKSE Native Plugin Pack";
    if (!archiveURL) {
        NSError *err = [NSError errorWithDomain:@"FNVModManager"
                                           code:404
                                       userInfo:@{NSLocalizedDescriptionKey: @"Invalid SKSE Plugin Pack archive URL."}];
        if (completion) completion(nil, err);
        return;
    }
    NSString *packVer = [self.class bundledSKSEPluginPackVersion];
    [self installArchiveAtURL:archiveURL
                suggestedName:kPackModName
                   nexusModID:0
                  nexusFileID:0
                      version:packVer
                   pathMapper:^NSString * _Nullable(NSString *archivePath) {
        NSString *norm = [archivePath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        while ([norm hasPrefix:@"./"] || [norm hasPrefix:@"/"]) {
            norm = [norm substringFromIndex:([norm hasPrefix:@"./"] ? 2 : 1)];
        }
        if (!norm.length || [norm containsString:@".."]) return nil;
        return norm;
    }
                requiredFiles:NativePackFiles()
                     progress:nil
                   completion:^(FNVModEntry * _Nullable mod, NSError * _Nullable error) {
        if (!mod || error) {
            if (completion) completion(mod, error);
            return;
        }
        for (NSInteger i = (NSInteger)self.mutableMods.count - 1; i >= 0; i--) {
            FNVModEntry *existing = self.mutableMods[(NSUInteger)i];
            if (![existing.modID isEqualToString:mod.modID] &&
                [existing.name isEqualToString:kPackModName]) {
                [self uninstallModAtIndex:(NSUInteger)i error:NULL];
            }
        }
        // Keep SKSE Native Plugin Pack right after SKSE 1.7.3 Scripts (or at 0 if absent).
        NSUInteger targetIdx = 0;
        if (self.mutableMods.count > 0 && [self.mutableMods[0].name isEqualToString:@"SKSE 1.7.3 Scripts"]) {
            targetIdx = 1;
        }
        NSUInteger newIdx = [self.mutableMods indexOfObjectIdenticalTo:mod];
        if (newIdx != NSNotFound && targetIdx < self.mutableMods.count && newIdx != targetIdx) {
            [self moveModFromIndex:newIdx toIndex:targetIdx];
        }
        // Ensure FISS.esp is enabled in the load order.
        for (NSUInteger pi = 0; pi < self.mutablePlugins.count; pi++) {
            FNVPluginEntry *pe = self.mutablePlugins[pi];
            if ([pe.filename.lowercaseString isEqualToString:@"fiss.esp"] && !pe.enabled) {
                [self setPluginAtIndex:pi enabled:YES];
                break;
            }
        }
        if (completion) completion(mod, nil);
    }];
}

@end
