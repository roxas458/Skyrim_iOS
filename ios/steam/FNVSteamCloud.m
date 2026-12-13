#import "FNVSteamCloud.h"
#import "FNVSteamAuthStore.h"
#import "FNVSteamClient.h"
#import "FNVSteamChunk.h"
#import "FNVProtobuf.h"
#import "../FNVSettings.h"
#import "../FNVSaveManagerViewController.h"
#import "../FNVSaveStore.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>

static NSString *const kCloudErrorDomain = @"dev.fnvshim.steam.cloud";
static NSString *const kCloudLastSummaryKey = @"fnv.steamCloud.lastSummary";
static NSString *const kDefaultUploadPrefix = @"%WinMyDocuments%My Games/Skyrim/Saves/";

@implementation FNVSteamCloudFile
@end

@implementation FNVSteamCloudConflictItem
@end

@implementation FNVSteamCloudLocalFile
@end

@implementation FNVSteamCloudSyncPlan
@end

@implementation FNVSteamCloudSyncReport
@end

static NSError *CloudErr(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:kCloudErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"Steam Cloud sync failed"}];
}

static NSString *BaseFilename(NSString *path) {
    if (!path.length) return @"";
    NSString *norm = [path stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    NSRange pct = [norm rangeOfString:@"%" options:NSBackwardsSearch];
    if (pct.location != NSNotFound && [norm rangeOfString:@"/" options:NSBackwardsSearch].location == NSNotFound) {
        norm = [norm substringFromIndex:pct.location + 1];
    }
    return norm.lastPathComponent ?: @"";
}

static BOOL IsEssFile(NSString *name) {
    return name.length && [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == strlen(name.UTF8String) &&
           fnv_save_name(name.UTF8String);
}

static BOOL IsAutoOrQuickSave(NSString *basename) {
    NSString *lower = basename.lowercaseString;
    return [lower hasPrefix:@"autosave"] || [lower hasPrefix:@"quicksave"];
}

NSString *FNVSteamCloudJoinPath(NSString * _Nullable prefix, NSString *fileName) {
    NSString *f = fileName ?: @"";
    if (!prefix.length) return f;
    unichar last = [prefix characterAtIndex:prefix.length - 1];
    BOOL prefixEndsSep = (last == '/' || last == '\\' || last == '%');
    unichar first = f.length ? [f characterAtIndex:0] : 0;
    BOOL fileStartsSep = (first == '/' || first == '\\');
    if (prefixEndsSep && fileStartsSep) {
        return [prefix stringByAppendingString:[f substringFromIndex:1]];
    }
    if (prefixEndsSep || fileStartsSep) {
        return [prefix stringByAppendingString:f];
    }
    return [NSString stringWithFormat:@"%@/%@", prefix, f];
}

static NSString *DirectoryPrefixForCloudPath(NSString *cloudPath) {
    if (!cloudPath.length) return kDefaultUploadPrefix;
    NSRange slash = [cloudPath rangeOfString:@"/" options:NSBackwardsSearch];
    NSRange bslash = [cloudPath rangeOfString:@"\\" options:NSBackwardsSearch];
    NSUInteger sepEnd = 0;
    if (slash.location != NSNotFound) sepEnd = MAX(sepEnd, slash.location + 1);
    if (bslash.location != NSNotFound) sepEnd = MAX(sepEnd, bslash.location + 1);
    if (sepEnd > 0) return [cloudPath substringToIndex:sepEnd];
    NSRange pct = [cloudPath rangeOfString:@"%" options:NSBackwardsSearch];
    if (pct.location != NSNotFound) return [cloudPath substringToIndex:pct.location + 1];
    return kDefaultUploadPrefix;
}

NSArray<FNVSteamCloudFile *> *FNVSteamCloudSelectFilesToDownload(NSArray<FNVSteamCloudFile *> *remoteFiles,
                                                                 NSInteger limit) {
    // Keep only persisted .ess saves and deduplicate by case-insensitive basename (newest wins).
    NSMutableDictionary<NSString *, FNVSteamCloudFile *> *byName = [NSMutableDictionary dictionary];
    for (FNVSteamCloudFile *f in remoteFiles) {
        if (f.persistState != 0) continue;
        NSString *base = f.basename.length ? f.basename : BaseFilename(f.cloudPath);
        if (!IsEssFile(base)) continue;
        NSString *key = base.lowercaseString;
        FNVSteamCloudFile *existing = byName[key];
        if (!existing || f.timestamp > existing.timestamp) {
            byName[key] = f;
        }
    }

    NSComparisonResult (^byNewest)(FNVSteamCloudFile *, FNVSteamCloudFile *) =
        ^NSComparisonResult(FNVSteamCloudFile *a, FNVSteamCloudFile *b) {
            if (a.timestamp > b.timestamp) return NSOrderedAscending;
            if (a.timestamp < b.timestamp) return NSOrderedDescending;
            return [a.basename localizedCaseInsensitiveCompare:b.basename];
        };

    NSArray<FNVSteamCloudFile *> *all = [byName.allValues sortedArrayUsingComparator:byNewest];
    if (limit <= 0) {
        return all;
    }

    NSMutableArray<FNVSteamCloudFile *> *autos = [NSMutableArray array];
    NSMutableArray<FNVSteamCloudFile *> *manuals = [NSMutableArray array];
    for (FNVSteamCloudFile *f in all) {
        NSString *base = f.basename.length ? f.basename : BaseFilename(f.cloudPath);
        if (IsAutoOrQuickSave(base)) {
            [autos addObject:f];
        } else {
            [manuals addObject:f];
        }
    }

    NSMutableArray<FNVSteamCloudFile *> *selected = [NSMutableArray array];
    NSUInteger autoCap = MIN(autos.count, (NSUInteger)4);
    for (NSUInteger i = 0; i < autoCap; i++) [selected addObject:autos[i]];
    NSUInteger manualCap = MIN(manuals.count, (NSUInteger)limit);
    for (NSUInteger i = 0; i < manualCap; i++) [selected addObject:manuals[i]];

    [selected sortUsingComparator:byNewest];
    return selected;
}

typedef struct {
    NSString * __unsafe_unretained fileName;
    NSData * __unsafe_unretained sha1;
    uint64_t timestamp;
    uint32_t rawFileSize;
    uint32_t persistState;
    uint32_t prefixIndex;
    BOOL hasPrefixIndex;
} ParsedAppFileRaw;

NSArray<FNVSteamCloudFile *> *FNVSteamCloudParseChangelistResponse(NSData *protoData,
                                                                   NSString * _Nullable * _Nullable outUploadPrefix) {
    if (!protoData.length) {
        if (outUploadPrefix) *outUploadPrefix = kDefaultUploadPrefix;
        return @[];
    }

    NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *rawEntries = [NSMutableArray array];

    FNVPBReader r;
    fnv_pb_reader_init(&r, protoData.bytes, protoData.length);
    FNVPBField f;
    while (fnv_pb_next(&r, &f)) {
        if (f.field == 4 && f.wire_type == FNV_PB_WIRE_BYTES) {
            NSString *p = [[NSString alloc] initWithBytes:f.bytes length:f.bytes_len encoding:NSUTF8StringEncoding];
            if (!p) return nil;
            [prefixes addObject:p];
        } else if (f.field == 2 && f.wire_type == FNV_PB_WIRE_BYTES) {
            NSString *fname = nil;
            NSData *sha = nil;
            uint64_t ts = 0;
            uint32_t rawSz = 0;
            uint32_t pstate = 0;
            uint32_t pidx = 0;
            BOOL hasPidx = NO;

            FNVPBReader fr;
            fnv_pb_reader_init(&fr, f.bytes, f.bytes_len);
            FNVPBField ff;
            while (fnv_pb_next(&fr, &ff)) {
                switch (ff.field) {
                case 1:
                    if (ff.wire_type == FNV_PB_WIRE_BYTES) {
                        fname = [[NSString alloc] initWithBytes:ff.bytes length:ff.bytes_len encoding:NSUTF8StringEncoding];
                    }
                    break;
                case 2:
                    if (ff.wire_type == FNV_PB_WIRE_BYTES) {
                        sha = [NSData dataWithBytes:ff.bytes length:ff.bytes_len];
                    }
                    break;
                case 3:
                    if (ff.wire_type == FNV_PB_WIRE_VARINT) ts = ff.varint;
                    break;
                case 4:
                    if (ff.wire_type == FNV_PB_WIRE_VARINT) rawSz = (uint32_t)ff.varint;
                    break;
                case 5:
                    if (ff.wire_type == FNV_PB_WIRE_VARINT) pstate = (uint32_t)ff.varint;
                    break;
                case 7:
                    if (ff.wire_type == FNV_PB_WIRE_VARINT) {
                        pidx = (uint32_t)ff.varint;
                        hasPidx = YES;
                    }
                    break;
                default:
                    break;
                }
            }
            if (fr.error || !fname.length) return nil;
            [rawEntries addObject:@{
                @"name": fname,
                @"sha": sha ?: [NSData data],
                @"ts": @(ts),
                @"sz": @(rawSz),
                @"state": @(pstate),
                @"hasPidx": @(hasPidx),
                @"pidx": @(pidx),
            }];
        }
    }

    if (r.error) return nil; // A partial inventory must never be treated as an empty cloud.
    NSMutableArray<FNVSteamCloudFile *> *out = [NSMutableArray arrayWithCapacity:rawEntries.count];
    NSString *inferredPrefix = nil;
    for (NSDictionary *d in rawEntries) {
        NSString *name = d[@"name"];
        BOOL hasPidx = [d[@"hasPidx"] boolValue];
        uint32_t pidx = [d[@"pidx"] unsignedIntValue];
        NSString *prefix = (hasPidx && pidx < prefixes.count) ? prefixes[pidx] : nil;

        FNVSteamCloudFile *cf = [FNVSteamCloudFile new];
        cf.cloudPath = FNVSteamCloudJoinPath(prefix, name);
        cf.basename = BaseFilename(cf.cloudPath);
        NSData *sha = d[@"sha"];
        cf.sha1 = sha.length ? sha : nil;
        cf.timestamp = [d[@"ts"] unsignedLongLongValue];
        cf.rawFileSize = [d[@"sz"] unsignedIntValue];
        cf.persistState = [d[@"state"] unsignedIntValue];
        [out addObject:cf];

        if (!inferredPrefix && cf.persistState == 0 && IsEssFile(cf.basename)) {
            inferredPrefix = DirectoryPrefixForCloudPath(cf.cloudPath);
        }
    }

    if (outUploadPrefix) {
        *outUploadPrefix = inferredPrefix.length ? inferredPrefix : kDefaultUploadPrefix;
    }
    return out;
}

static NSData *ComputeFileSHA1(NSURL *url) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    if (!stream) return nil;
    [stream open];
    CC_SHA1_CTX ctx;
    CC_SHA1_Init(&ctx);
    uint8_t buf[65536];
    NSInteger n = 0;
    while ((n = [stream read:buf maxLength:sizeof(buf)]) > 0) {
        CC_SHA1_Update(&ctx, buf, (CC_LONG)n);
    }
    [stream close];
    if (n < 0) return nil;
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(digest, &ctx);
    return [NSData dataWithBytes:digest length:CC_SHA1_DIGEST_LENGTH];
}

static NSData *ComputeDataSHA1(NSData *data) {
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:CC_SHA1_DIGEST_LENGTH];
}

static NSString * _Nullable SHA1HexString(NSData * _Nullable sha1) {
    if (sha1.length != CC_SHA1_DIGEST_LENGTH) return nil;
    const uint8_t *b = (const uint8_t *)sha1.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (size_t i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", b[i]];
    }
    return hex;
}

FNVSteamCloudSyncPlan *FNVSteamCloudBuildSyncPlan(NSArray<FNVSteamCloudLocalFile *> *localFiles,
                                                  NSArray<FNVSteamCloudFile *> *selectedRemoteFiles,
                                                  NSArray<FNVSteamCloudFile *> *allRemoteFiles,
                                                  NSString *uploadPrefix,
                                                  NSDictionary<NSString *, NSString *> * _Nullable syncedBaselineSHA1Hex) {
    NSMutableDictionary<NSString *, FNVSteamCloudLocalFile *> *localByName = [NSMutableDictionary dictionary];
    for (FNVSteamCloudLocalFile *lf in localFiles) {
        if (lf.basename.length) localByName[lf.basename.lowercaseString] = lf;
    }

    NSMutableDictionary<NSString *, FNVSteamCloudFile *> *remoteByName = [NSMutableDictionary dictionary];
    for (FNVSteamCloudFile *rf in allRemoteFiles) {
        if (rf.persistState != 0) continue;
        NSString *base = rf.basename.length ? rf.basename : BaseFilename(rf.cloudPath);
        if (!IsEssFile(base)) continue;
        NSString *key = base.lowercaseString;
        FNVSteamCloudFile *existing = remoteByName[key];
        if (!existing || rf.timestamp > existing.timestamp) remoteByName[key] = rf;
    }

    NSMutableArray<FNVSteamCloudFile *> *downloads = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *uploads = [NSMutableArray array];
    NSMutableArray<FNVSteamCloudConflictItem *> *conflicts = [NSMutableArray array];
    NSMutableSet<NSString *> *conflictedKeys = [NSMutableSet set];
    NSMutableSet<NSString *> *queuedDownloadKeys = [NSMutableSet set];

    // Pass 1: inspect selected cloud saves against local copies and sync baseline.
    for (FNVSteamCloudFile *cf in selectedRemoteFiles) {
        NSString *base = cf.basename.length ? cf.basename : BaseFilename(cf.cloudPath);
        NSString *key = base.lowercaseString;
        FNVSteamCloudLocalFile *lf = localByName[key];
        if (!lf) {
            [downloads addObject:cf];
            [queuedDownloadKeys addObject:key];
            continue;
        }
        NSString *localHex = SHA1HexString(lf.sha1);
        NSString *remoteHex = SHA1HexString(cf.sha1);
        if (localHex && remoteHex && [localHex isEqualToString:remoteHex]) {
            continue;
        }
        NSString *baseHex = syncedBaselineSHA1Hex[key];
        if (baseHex.length == 40 && localHex && [localHex isEqualToString:baseHex]) {
            [downloads addObject:cf];
            [queuedDownloadKeys addObject:key];
        } else if (baseHex.length == 40 && remoteHex && [remoteHex isEqualToString:baseHex]) {
            // Only local changed since last sync -> pass 2 will upload it cleanly.
        } else {
            FNVSteamCloudConflictItem *ci = [FNVSteamCloudConflictItem new];
            ci.basename = lf.basename;
            ci.cloudPath = cf.cloudPath;
            ci.localTimestamp = lf.timestamp;
            ci.cloudTimestamp = cf.timestamp;
            ci.localSize = lf.fileSize;
            ci.cloudSize = cf.rawFileSize;
            [conflicts addObject:ci];
            [conflictedKeys addObject:key];
        }
    }

    // Pass 2: inspect all local saves against cloud saves and sync baseline.
    for (FNVSteamCloudLocalFile *lf in localFiles) {
        NSString *key = lf.basename.lowercaseString;
        if ([conflictedKeys containsObject:key]) continue;
        FNVSteamCloudFile *remote = remoteByName[key];
        if (!remote || remote.persistState != 0) {
            NSString *cloudPath = FNVSteamCloudJoinPath(uploadPrefix, lf.basename);
            if (cloudPath.length) {
                [uploads addObject:@{@"local": lf, @"cloudPath": cloudPath}];
            }
            continue;
        }
        NSString *localHex = SHA1HexString(lf.sha1);
        NSString *remoteHex = SHA1HexString(remote.sha1);
        if (localHex && remoteHex && [localHex isEqualToString:remoteHex]) {
            continue;
        }
        NSString *baseHex = syncedBaselineSHA1Hex[key];
        if (baseHex.length == 40 && remoteHex && [remoteHex isEqualToString:baseHex]) {
            if (remote.cloudPath.length) {
                [uploads addObject:@{@"local": lf, @"cloudPath": remote.cloudPath}];
            }
        } else if (baseHex.length == 40 && localHex && [localHex isEqualToString:baseHex]) {
            // Only cloud changed since last sync; update local if not already queued.
            if (![queuedDownloadKeys containsObject:key]) {
                [downloads addObject:remote];
                [queuedDownloadKeys addObject:key];
            }
        } else {
            FNVSteamCloudConflictItem *ci = [FNVSteamCloudConflictItem new];
            ci.basename = lf.basename;
            ci.cloudPath = remote.cloudPath;
            ci.localTimestamp = lf.timestamp;
            ci.cloudTimestamp = remote.timestamp;
            ci.localSize = lf.fileSize;
            ci.cloudSize = remote.rawFileSize;
            [conflicts addObject:ci];
            [conflictedKeys addObject:key];
        }
    }

    FNVSteamCloudSyncPlan *plan = [FNVSteamCloudSyncPlan new];
    plan.downloads = downloads;
    plan.uploads = uploads;
    plan.conflicts = conflicts;
    return plan;
}

static NSString *HTTPMethodName(int32_t code) {
    switch (code) {
    case 1: return @"GET";
    case 2: return @"HEAD";
    case 3: return @"POST";
    case 4: return @"PUT";
    case 5: return @"DELETE";
    case 6: return @"OPTIONS";
    case 7: return @"PATCH";
    default: return @"PUT";
    }
}

@interface FNVCloudHTTPHeader : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *value;
@end

@implementation FNVCloudHTTPHeader
@end

@interface FNVCloudUploadBlock : NSObject
@property (nonatomic, copy) NSString *urlHost;
@property (nonatomic, copy) NSString *urlPath;
@property (nonatomic) BOOL useHTTPS;
@property (nonatomic) int32_t httpMethod;
@property (nonatomic, copy) NSArray<FNVCloudHTTPHeader *> *headers;
@property (nonatomic) uint64_t blockOffset;
@property (nonatomic) uint32_t blockLength;
@property (nonatomic, strong, nullable) NSData *explicitBodyData;
@end

@implementation FNVCloudUploadBlock
@end

@interface FNVSteamCloud ()
@property (nonatomic, strong, nullable) NSURL *localSavesDirectory;
@property (nonatomic, strong, nullable) NSURL *userDocumentsDirectory;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSURLSession *httpSession;
@property (atomic) BOOL syncing;
@end

@implementation FNVSteamCloud

+ (instancetype)shared {
    static FNVSteamCloud *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [FNVSteamCloud new];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("dev.fnvshim.steam.cloud", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.timeoutIntervalForRequest = 30.0;
        cfg.timeoutIntervalForResource = 120.0;
        _httpSession = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)configureWithGameRoot:(NSURL *)gameRoot {
    if (!gameRoot) return;
    NSURL *userDocs = [gameRoot URLByAppendingPathComponent:@"UserDocuments" isDirectory:YES];
    NSURL *saves = [userDocs URLByAppendingPathComponent:@"My Games/Skyrim/Saves" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:saves withIntermediateDirectories:YES attributes:nil error:NULL];
    self.userDocumentsDirectory = userDocs;
    self.localSavesDirectory = saves;
}

- (NSURL * _Nullable)baselineStateURL {
    return [self.userDocumentsDirectory URLByAppendingPathComponent:@"steam_cloud_state.json"];
}

- (NSMutableDictionary<NSString *, NSString *> *)loadBaselineForAccount:(NSString *)accountName {
    NSURL *url = [self baselineStateURL];
    if (!url) return [NSMutableDictionary dictionary];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data.length) return [NSMutableDictionary dictionary];
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) return [NSMutableDictionary dictionary];
    NSString *acct = [obj[@"account"] isKindOfClass:NSString.class] ? obj[@"account"] : @"";
    if (accountName.length && acct.length && ![acct isEqualToString:accountName]) {
        return [NSMutableDictionary dictionary];
    }
    NSDictionary *files = [obj[@"files"] isKindOfClass:NSDictionary.class] ? obj[@"files"] : nil;
    NSMutableDictionary *valid = [NSMutableDictionary dictionary];
    for (NSString *key in files) {
        id hash = files[key];
        if ([hash isKindOfClass:NSString.class] && [hash length] == 40) valid[key] = hash;
    }
    return valid;
}

- (void)saveBaseline:(NSDictionary<NSString *, NSString *> *)files forAccount:(NSString *)accountName {
    NSURL *url = [self baselineStateURL];
    if (!url) return;
    NSDictionary *payload = @{
        @"account": accountName ?: @"",
        @"files": files ?: @{},
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:NULL];
    if (data) [data writeToURL:url atomically:YES];
}

- (BOOL)isSignedIn {
    return [FNVSteamAuthStore hasSavedAuth];
}

- (NSString * _Nullable)signedInAccountName {
    return [FNVSteamAuthStore loadAuth].accountName;
}

- (NSString *)lastSyncSummary {
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:kCloudLastSummaryKey];
    return s.length ? s : @"Not synced yet";
}

- (void)signOut {
    [FNVSteamAuthStore clearAuth];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kCloudLastSummaryKey];
    NSURL *url = [self baselineStateURL];
    if (url) [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
}

#pragma mark - Blocking Helpers on Serial Cloud Queue

- (NSData * _Nullable)callClient:(FNVSteamClient *)client
                          method:(NSString *)method
                            body:(NSData *)body
                         timeout:(NSTimeInterval)timeout
                           error:(NSError **)error {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int32_t outER = 0;
    __block NSData *outData = nil;
    __block NSError *outErr = nil;
    [client callServiceMethod:method body:body timeout:timeout
                   completion:^(int32_t eresult, NSData *responseBody, NSError *err) {
        outER = eresult;
        outData = responseBody;
        outErr = err;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (outErr) {
        if (error) *error = outErr;
        return nil;
    }
    if (outER != 0 && outER != 1) {
        if (error) *error = CloudErr(outER, [NSString stringWithFormat:@"%@ failed (EResult %d)", method, outER]);
        return nil;
    }
    return outData;
}

- (NSData * _Nullable)httpRequestMethod:(NSString *)method
                                   host:(NSString *)host
                                   path:(NSString *)path
                                  https:(BOOL)useHTTPS
                                headers:(NSArray<FNVCloudHTTPHeader *> *)headers
                                   body:(NSData * _Nullable)body
                                  error:(NSError **)error {
    if (!host.length || !path.length) {
        if (error) *error = CloudErr(20, @"Missing Steam Cloud storage URL");
        return nil;
    }
    NSString *normPath = [path hasPrefix:@"/"] ? path : [@"/" stringByAppendingString:path];
    NSString *scheme = useHTTPS ? @"https" : @"http";
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@://%@%@", scheme, host, normPath]];
    if (!url) {
        if (error) *error = CloudErr(21, @"Invalid Steam Cloud storage URL");
        return nil;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = method.length ? method : @"GET";
    for (FNVCloudHTTPHeader *h in headers) {
        if (!h.name.length) continue;
        if ([h.name.lowercaseString isEqualToString:@"content-length"]) continue;
        if ([h.name.lowercaseString isEqualToString:@"host"] &&
            [h.value.lowercaseString isEqualToString:url.host.lowercaseString]) {
            continue;
        }
        [req setValue:h.value forHTTPHeaderField:h.name];
    }
    if (body) req.HTTPBody = body;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *outData = nil;
    __block NSError *outErr = nil;
    NSURLSessionDataTask *task = [self.httpSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            if (err) {
                outErr = err;
            } else {
                NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                if (http.statusCode < 200 || http.statusCode >= 300) {
                    outErr = CloudErr(http.statusCode,
                                      [NSString stringWithFormat:@"Cloud HTTP %ld (%@)",
                                       (long)http.statusCode, host]);
                } else {
                    outData = data ?: [NSData data];
                }
            }
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (error) *error = outErr;
    return outData;
}

- (NSData * _Nullable)fetchEncryptionKeyWithClient:(FNVSteamClient *)client
                                             cache:(NSData * __strong *)cachedKey
                                             error:(NSError **)error {
    if (*cachedKey && (*cachedKey).length == 32) return *cachedKey;
    NSData *rsp = [self callClient:client method:@"Cloud.GetClientEncryptionKey#1" body:[NSData data] timeout:15.0 error:error];
    if (!rsp) return nil;
    NSData *key = nil;
    FNVPBReader r;
    fnv_pb_reader_init(&r, rsp.bytes, rsp.length);
    FNVPBField f;
    while (fnv_pb_next(&r, &f)) {
        if (f.field == 1 && f.wire_type == FNV_PB_WIRE_BYTES) {
            key = [NSData dataWithBytes:f.bytes length:f.bytes_len];
        }
    }
    if (key.length != 32) {
        if (error) *error = CloudErr(22, @"Invalid Steam Cloud client encryption key");
        return nil;
    }
    *cachedKey = key;
    return key;
}

// A conflict dialog or network request can outlive the local revision it
// compared. Recheck that exact revision under the same lock as Save Manager.
// Never hold this lock over a network request or user interaction.
- (BOOL)installDownload:(NSData *)payload
                forFile:(FNVSteamCloudFile *)file
                 inRoot:(NSURL *)folder
                planned:(FNVSteamCloudLocalFile *)planned
                  error:(NSError **)error {
    if (!IsEssFile(file.basename) ||
        (planned && (!IsEssFile(planned.basename) || [planned.basename caseInsensitiveCompare:file.basename])) ||
        !fnv_save_data(payload.bytes, payload.length) ||
        (file.rawFileSize && file.rawFileSize != payload.length) ||
        file.sha1.length != CC_SHA1_DIGEST_LENGTH || ![file.sha1 isEqualToData:ComputeDataSHA1(payload)]) {
        if (error) *error = CloudErr(23, @"Invalid save, size or Steam Cloud checksum");
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *dst = [folder URLByAppendingPathComponent:planned.basename ?: file.basename];
    NSURL *tmp = [folder URLByAppendingPathComponent:[NSString stringWithFormat:@".cloud-%@.tmp", NSUUID.UUID.UUIDString]];
    if (![payload writeToURL:tmp options:NSDataWritingWithoutOverwriting error:error]) return NO;
    if (file.timestamp) {
        NSDate *mtime = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)file.timestamp];
        [fm setAttributes:@{NSFileModificationDate:mtime} ofItemAtPath:tmp.path error:NULL];
    }
    NSError *issue = nil;
    @synchronized (self) {
        struct stat st;
        BOOL exists = !lstat(dst.fileSystemRepresentation, &st);
        int statError = errno;
        if (self.gameRunning) {
            issue = CloudErr(36, @"Save downloads deferred until the next launcher sync.");
        } else if (exists != (planned != nil) || (!exists && statError != ENOENT) ||
                   (exists && (!S_ISREG(st.st_mode) || ![planned.sha1 isEqualToData:ComputeFileSHA1(dst)]))) {
            issue = CloudErr(37, @"A local save changed during sync. Please sync again.");
        } else if (exists && !FNVBackupCloudSave(dst, &issue)) {
            if (!issue) issue = CloudErr(38, @"Could not back up the local save.");
        }
        // Steam transfers ESS only. Keep the old companions in the backup,
        // never attach their plugin state to a different Cloud revision.
        NSMutableDictionary<NSURL *, NSURL *> *moved = [NSMutableDictionary dictionary];
        if (!issue) {
            for (NSURL *side in FNVSaveCompanions(dst)) {
                if (lstat(side.fileSystemRepresentation, &st) && errno == ENOENT) continue;
                if (!exists) {
                    issue = CloudErr(39, @"An orphaned save companion needs review in Files.");
                    break;
                }
                NSURL *hold = [folder URLByAppendingPathComponent:[NSString stringWithFormat:@".cloud-%@.tmp", NSUUID.UUID.UUIDString]];
                if (![fm moveItemAtURL:side toURL:hold error:&issue]) break;
                moved[side] = hold;
            }
        }
        if (!issue) {
            int rc = exists ? rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation)
                            : link(tmp.fileSystemRepresentation, dst.fileSystemRepresentation);
            if (rc) issue = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        }
        for (NSURL *side in moved) {
            if (issue) [fm moveItemAtURL:moved[side] toURL:side error:NULL];
            else [fm removeItemAtURL:moved[side] error:NULL];
        }
    }
    [fm removeItemAtURL:tmp error:NULL];
    if (error) *error = issue;
    return issue == nil;
}

- (BOOL)downloadCloudFile:(FNVSteamCloudFile *)cf
                   client:(FNVSteamClient *)client
              localDirURL:(NSURL *)localDir
                  planned:(FNVSteamCloudLocalFile *)planned
             encKeyCache:(NSData * __strong *)encKeyCache
                    error:(NSError **)error {
    FNVPBEncoder enc;
    fnv_pb_init(&enc);
    fnv_pb_write_varint(&enc, 1, kFNVSkyrim2011AppID);
    fnv_pb_write_string(&enc, 2, cf.cloudPath.UTF8String);
    fnv_pb_write_varint(&enc, 3, 1); // realm
    NSData *reqBody = [NSData dataWithBytes:enc.buf length:enc.len];
    fnv_pb_free(&enc);

    NSData *rsp = [self callClient:client method:@"Cloud.ClientFileDownload#1" body:reqBody timeout:25.0 error:error];
    if (!rsp) return NO;

    uint32_t rawSize = cf.rawFileSize;
    NSData *expectedSHA = cf.sha1;
    uint64_t ts = cf.timestamp;
    BOOL explicitDelete = NO;
    NSString *urlHost = nil;
    NSString *urlPath = nil;
    BOOL useHTTPS = YES;
    BOOL encrypted = NO;
    NSMutableArray<FNVCloudHTTPHeader *> *headers = [NSMutableArray array];

    FNVPBReader r;
    fnv_pb_reader_init(&r, rsp.bytes, rsp.length);
    FNVPBField f;
    while (fnv_pb_next(&r, &f)) {
        switch (f.field) {
        case 3: if (f.wire_type == FNV_PB_WIRE_VARINT) rawSize = (uint32_t)f.varint; break;
        case 4: if (f.wire_type == FNV_PB_WIRE_BYTES) expectedSHA = [NSData dataWithBytes:f.bytes length:f.bytes_len]; break;
        case 5: if (f.wire_type == FNV_PB_WIRE_VARINT) ts = f.varint; break;
        case 6: if (f.wire_type == FNV_PB_WIRE_VARINT) explicitDelete = (f.varint != 0); break;
        case 7: if (f.wire_type == FNV_PB_WIRE_BYTES) urlHost = [[NSString alloc] initWithBytes:f.bytes length:f.bytes_len encoding:NSUTF8StringEncoding]; break;
        case 8: if (f.wire_type == FNV_PB_WIRE_BYTES) urlPath = [[NSString alloc] initWithBytes:f.bytes length:f.bytes_len encoding:NSUTF8StringEncoding]; break;
        case 9: if (f.wire_type == FNV_PB_WIRE_VARINT) useHTTPS = (f.varint != 0); break;
        case 11: if (f.wire_type == FNV_PB_WIRE_VARINT) encrypted = (f.varint != 0); break;
        case 10:
            if (f.wire_type == FNV_PB_WIRE_BYTES) {
                FNVCloudHTTPHeader *h = [FNVCloudHTTPHeader new];
                FNVPBReader hr;
                fnv_pb_reader_init(&hr, f.bytes, f.bytes_len);
                FNVPBField hf;
                while (fnv_pb_next(&hr, &hf)) {
                    if (hf.field == 1 && hf.wire_type == FNV_PB_WIRE_BYTES)
                        h.name = [[NSString alloc] initWithBytes:hf.bytes length:hf.bytes_len encoding:NSUTF8StringEncoding];
                    else if (hf.field == 2 && hf.wire_type == FNV_PB_WIRE_BYTES)
                        h.value = [[NSString alloc] initWithBytes:hf.bytes length:hf.bytes_len encoding:NSUTF8StringEncoding];
                }
                if (h.name.length) [headers addObject:h];
            }
            break;
        default:
            break;
        }
    }

    if (r.error || explicitDelete || (cf.sha1 && ![cf.sha1 isEqualToData:expectedSHA]) ||
        (cf.rawFileSize && cf.rawFileSize != rawSize)) {
        if (error) *error = CloudErr(40, @"Steam Cloud changed during sync. Please sync again.");
        return NO;
    }
    NSData *payload = [self httpRequestMethod:@"GET" host:urlHost path:urlPath https:useHTTPS headers:headers body:nil error:error];
    if (!payload) return NO;

    if (encrypted) {
        NSData *key = [self fetchEncryptionKeyWithClient:client cache:encKeyCache error:error];
        if (!key) return NO;
        payload = FNVSteamDecryptData(payload, key, error);
        if (!payload) return NO;
    }

    if (payload.length >= 2) {
        const uint8_t *b = (const uint8_t *)payload.bytes;
        if (payload.length >= 4 && b[0] == 'P' && b[1] == 'K' && b[2] == 0x03 && b[3] == 0x04) {
            payload = FNVSteamDecompressPayload(payload, rawSize, error);
            if (!payload) return NO;
        } else if (payload.length >= 3 && b[0] == 'V' && b[1] == 'Z' && b[2] == 'a') {
            payload = FNVSteamDecompressPayload(payload, rawSize, error);
            if (!payload) return NO;
        } else if (b[0] == 0x1F && b[1] == 0x8B) {
            payload = FNVSteamGunzip(payload, rawSize, error);
            if (!payload) return NO;
        }
    }

    cf.sha1 = expectedSHA;
    cf.rawFileSize = rawSize;
    cf.timestamp = ts;
    return [self installDownload:payload forFile:cf inRoot:localDir planned:planned error:error];
}

- (BOOL)uploadLocalFile:(FNVSteamCloudLocalFile *)local
                 cloudPath:(NSString *)cloudPath
                   batchID:(uint64_t)batchID
                    client:(FNVSteamClient *)client
                     error:(NSError **)error {
    NSURL *localURL = local.fileURL;
    if (!fnv_save_file(localURL.fileSystemRepresentation)) {
        if (error) *error = CloudErr(41, @"Unable to read a complete Skyrim 2011 save.");
        return NO;
    }
    NSData *raw = [NSData dataWithContentsOfURL:localURL options:0 error:error];
    if (!raw) return NO;
    NSData *sha1 = ComputeDataSHA1(raw);
    if (raw.length > UINT32_MAX || ![sha1 isEqualToData:local.sha1] || !fnv_save_data(raw.bytes, raw.length)) {
        if (error) *error = CloudErr(42, @"The local save changed during upload. Please sync again.");
        return NO;
    }
    NSDate *mtime = nil;
    [localURL getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:NULL];
    uint64_t ts = mtime ? (uint64_t)MAX(1.0, mtime.timeIntervalSince1970) : (uint64_t)[[NSDate date] timeIntervalSince1970];

    FNVPBEncoder enc;
    fnv_pb_init(&enc);
    fnv_pb_write_varint(&enc, 1, kFNVSkyrim2011AppID);
    fnv_pb_write_varint(&enc, 2, (uint32_t)raw.length);
    fnv_pb_write_varint(&enc, 3, (uint32_t)raw.length);
    fnv_pb_write_bytes(&enc, 4, sha1.bytes, sha1.length);
    fnv_pb_write_varint(&enc, 5, ts);
    fnv_pb_write_string(&enc, 6, cloudPath.UTF8String);
    fnv_pb_write_varint(&enc, 7, 0xFFFFFFFFu); // platforms_to_sync = all
    fnv_pb_write_varint(&enc, 9, client.currentCellID);
    fnv_pb_write_bool(&enc, 10, false); // can_encrypt
    fnv_pb_write_bool(&enc, 11, false); // is_shared_file
    fnv_pb_write_varint(&enc, 13, batchID);
    NSData *beginBody = [NSData dataWithBytes:enc.buf length:enc.len];
    fnv_pb_free(&enc);

    NSData *rsp = [self callClient:client method:@"Cloud.ClientBeginFileUpload#1" body:beginBody timeout:25.0 error:error];
    if (!rsp) return NO;

    BOOL encryptFile = NO;
    NSMutableArray<FNVCloudUploadBlock *> *blocks = [NSMutableArray array];
    FNVPBReader r;
    fnv_pb_reader_init(&r, rsp.bytes, rsp.length);
    FNVPBField f;
    while (fnv_pb_next(&r, &f)) {
        if (f.field == 1 && f.wire_type == FNV_PB_WIRE_VARINT) {
            encryptFile = (f.varint != 0);
        } else if (f.field == 2 && f.wire_type == FNV_PB_WIRE_BYTES) {
            FNVCloudUploadBlock *blk = [FNVCloudUploadBlock new];
            blk.useHTTPS = YES;
            blk.httpMethod = 4; // PUT
            NSMutableArray<FNVCloudHTTPHeader *> *hdrs = [NSMutableArray array];
            FNVPBReader br;
            fnv_pb_reader_init(&br, f.bytes, f.bytes_len);
            FNVPBField bf;
            while (fnv_pb_next(&br, &bf)) {
                switch (bf.field) {
                case 1: if (bf.wire_type == FNV_PB_WIRE_BYTES) blk.urlHost = [[NSString alloc] initWithBytes:bf.bytes length:bf.bytes_len encoding:NSUTF8StringEncoding]; break;
                case 2: if (bf.wire_type == FNV_PB_WIRE_BYTES) blk.urlPath = [[NSString alloc] initWithBytes:bf.bytes length:bf.bytes_len encoding:NSUTF8StringEncoding]; break;
                case 3: if (bf.wire_type == FNV_PB_WIRE_VARINT) blk.useHTTPS = (bf.varint != 0); break;
                case 4: if (bf.wire_type == FNV_PB_WIRE_VARINT) blk.httpMethod = (int32_t)bf.varint; break;
                case 6: if (bf.wire_type == FNV_PB_WIRE_VARINT) blk.blockOffset = bf.varint; break;
                case 7: if (bf.wire_type == FNV_PB_WIRE_VARINT) blk.blockLength = (uint32_t)bf.varint; break;
                case 8: if (bf.wire_type == FNV_PB_WIRE_BYTES) blk.explicitBodyData = [NSData dataWithBytes:bf.bytes length:bf.bytes_len]; break;
                case 5:
                    if (bf.wire_type == FNV_PB_WIRE_BYTES) {
                        FNVCloudHTTPHeader *h = [FNVCloudHTTPHeader new];
                        FNVPBReader hr;
                        fnv_pb_reader_init(&hr, bf.bytes, bf.bytes_len);
                        FNVPBField hf;
                        while (fnv_pb_next(&hr, &hf)) {
                            if (hf.field == 1 && hf.wire_type == FNV_PB_WIRE_BYTES)
                                h.name = [[NSString alloc] initWithBytes:hf.bytes length:hf.bytes_len encoding:NSUTF8StringEncoding];
                            else if (hf.field == 2 && hf.wire_type == FNV_PB_WIRE_BYTES)
                                h.value = [[NSString alloc] initWithBytes:hf.bytes length:hf.bytes_len encoding:NSUTF8StringEncoding];
                        }
                        if (h.name.length) [hdrs addObject:h];
                    }
                    break;
                default:
                    break;
                }
            }
            blk.headers = hdrs;
            [blocks addObject:blk];
        }
    }

    BOOL transferOK = YES;
    NSError *transferErr = nil;
    if (encryptFile) {
        transferOK = NO;
        transferErr = CloudErr(30, @"Steam requested encrypted upload which is disabled");
    } else {
        for (FNVCloudUploadBlock *blk in blocks) {
            @autoreleasepool {
                NSData *blkBody = blk.explicitBodyData;
                if (!blkBody && blk.blockLength > 0) {
                    if (blk.blockOffset > raw.length || blk.blockLength > raw.length - blk.blockOffset) {
                        transferOK = NO;
                        transferErr = CloudErr(31, @"Upload block range out of bounds");
                        break;
                    }
                    blkBody = [raw subdataWithRange:NSMakeRange((NSUInteger)blk.blockOffset, (NSUInteger)blk.blockLength)];
                }
                NSError *httpErr = nil;
                if (![self httpRequestMethod:HTTPMethodName(blk.httpMethod)
                                        host:blk.urlHost
                                        path:blk.urlPath
                                       https:blk.useHTTPS
                                     headers:blk.headers
                                        body:blkBody
                                       error:&httpErr]) {
                    transferOK = NO;
                    transferErr = httpErr;
                    break;
                }
            }
        }
    }

    FNVPBEncoder commitEnc;
    fnv_pb_init(&commitEnc);
    fnv_pb_write_bool(&commitEnc, 1, transferOK ? true : false);
    fnv_pb_write_varint(&commitEnc, 2, kFNVSkyrim2011AppID);
    fnv_pb_write_bytes(&commitEnc, 3, sha1.bytes, sha1.length);
    fnv_pb_write_string(&commitEnc, 4, cloudPath.UTF8String);
    NSData *commitBody = [NSData dataWithBytes:commitEnc.buf length:commitEnc.len];
    fnv_pb_free(&commitEnc);

    NSError *commitErr = nil;
    NSData *commit = [self callClient:client method:@"Cloud.ClientCommitFileUpload#1"
                                body:commitBody timeout:20.0 error:&commitErr];

    if (!transferOK) {
        if (error) *error = transferErr;
        return NO;
    }
    if (!commit) {
        if (error) *error = commitErr ?: CloudErr(48, @"No upload receipt received.");
        return NO;
    }
    FNVPBReader receipt;
    fnv_pb_reader_init(&receipt, commit.bytes, commit.length);
    FNVPBField field;
    while (fnv_pb_next(&receipt, &field)) {
        if (field.field == 1 && field.wire_type == FNV_PB_WIRE_VARINT && !field.varint) {
            if (error) *error = CloudErr(49, @"Steam declined to store the uploaded file.");
            return NO;
        }
    }
    if (receipt.error) {
        if (error) *error = CloudErr(50, @"Incomplete upload receipt.");
        return NO;
    }
    return YES;
}

#pragma mark - Sync Orchestration

- (BOOL)connectClient:(FNVSteamClient *)client auth:(FNVSteamAuthResult *)auth error:(NSError **)error {
    dispatch_semaphore_t connSem = dispatch_semaphore_create(0);
    __block NSError *connErr = nil;
    [client connectWithAuth:auth completion:^(NSError *err) {
        connErr = err;
        dispatch_semaphore_signal(connSem);
    }];
    dispatch_semaphore_wait(connSem, DISPATCH_TIME_FOREVER);
    if (error) *error = connErr;
    return connErr == nil;
}

- (void)syncNowWithCompletion:(void (^ _Nullable)(FNVSteamCloudSyncReport *))completion {
    [self syncWithAllowPrompt:YES completion:completion];
}

- (void)syncWithAllowPrompt:(BOOL)allowPrompt completion:(void (^ _Nullable)(FNVSteamCloudSyncReport *))completion {
    FNVSteamAuthResult *auth = [FNVSteamAuthStore loadAuth];
    NSURL *localDir = self.localSavesDirectory;
    NSInteger syncLimit = FNVSettings.shared.steamCloudSyncCount;
    FNVSteamCloudConflictHandler conflictHandler = [self.conflictHandler copy];

    dispatch_async(self.queue, ^{
        @autoreleasepool {
            FNVSteamCloudSyncReport *report = [FNVSteamCloudSyncReport new];
            if (!auth || !localDir) {
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(report); });
                return;
            }
            if (self.syncing) {
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(report); });
                return;
            }
            self.syncing = YES;

            NSFileManager *fm = NSFileManager.defaultManager;
            [fm createDirectoryAtURL:localDir withIntermediateDirectories:YES attributes:nil error:NULL];
            NSMutableDictionary<NSString *, NSString *> *baseline = [self loadBaselineForAccount:auth.accountName ?: @""];

            FNVSteamClient *client = [FNVSteamClient new];
            NSError *connErr = nil;
            if (![self connectClient:client auth:auth error:&connErr]) {
                report.error = connErr;
            } else {
                FNVPBEncoder clReq;
                fnv_pb_init(&clReq);
                fnv_pb_write_varint(&clReq, 1, kFNVSkyrim2011AppID);
                fnv_pb_write_varint(&clReq, 2, 0); // synced_change_number
                NSData *clReqData = [NSData dataWithBytes:clReq.buf length:clReq.len];
                fnv_pb_free(&clReq);

                NSError *stepErr = nil;
                NSData *clRsp = [self callClient:client method:@"Cloud.GetAppFileChangelist#1" body:clReqData timeout:25.0 error:&stepErr];
                if (!clRsp) {
                    report.error = stepErr;
                } else {
                    NSString *uploadPrefix = nil;
                    NSArray<FNVSteamCloudFile *> *remoteAll = FNVSteamCloudParseChangelistResponse(clRsp, &uploadPrefix);

                    if (!remoteAll) report.error = CloudErr(43, @"Steam Cloud returned an incomplete file list.");
                    NSMutableDictionary<NSString *, FNVSteamCloudFile *> *remoteByName = [NSMutableDictionary dictionary];
                    NSUInteger essTotal = 0;
                    for (FNVSteamCloudFile *f in remoteAll) {
                        if (f.persistState == 0 && IsEssFile(f.basename)) {
                            essTotal++;
                            NSString *k = f.basename.lowercaseString;
                            FNVSteamCloudFile *ex = remoteByName[k];
                            if (!ex || f.timestamp > ex.timestamp) remoteByName[k] = f;
                        }
                    }
                    report.remoteEssCount = essTotal;

                    NSArray<FNVSteamCloudFile *> *toConsider = FNVSteamCloudSelectFilesToDownload(remoteAll, syncLimit);
                    report.selectedCount = toConsider.count;

                    // Scan local saves and compute SHA-1, mtime, and size before modifying anything.
                    NSArray<NSURL *> *localItems = [fm contentsOfDirectoryAtURL:localDir
                                                     includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLFileSizeKey]
                                                                        options:NSDirectoryEnumerationSkipsSubdirectoryDescendants
                                                                          error:&stepErr];
                    if (!localItems) report.error = stepErr ?: CloudErr(44, @"Cannot inspect local saves.");
                    NSMutableArray<FNVSteamCloudLocalFile *> *localFiles = [NSMutableArray array];
                    NSMutableDictionary<NSString *, FNVSteamCloudLocalFile *> *localByName = [NSMutableDictionary dictionary];
                    for (NSURL *u in localItems) {
                        if (!IsEssFile(u.lastPathComponent)) continue;
                        struct stat st;
                        if (lstat(u.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) ||
                            localByName[u.lastPathComponent.lowercaseString]) {
                            report.error = CloudErr(45, @"Duplicate or non-regular local save. Check the Saves folder.");
                            break;
                        }
                        FNVSteamCloudLocalFile *lf = [FNVSteamCloudLocalFile new];
                        lf.basename = u.lastPathComponent;
                        lf.fileURL = u;
                        lf.sha1 = ComputeFileSHA1(u);
                        if (!lf.sha1) {
                            report.error = CloudErr(46, @"Cannot read the local save. Please sync again.");
                            break;
                        }
                        NSDate *lDate = nil;
                        [u getResourceValue:&lDate forKey:NSURLContentModificationDateKey error:NULL];
                        lf.timestamp = lDate ? (uint64_t)MAX(0.0, lDate.timeIntervalSince1970) : 0;
                        NSNumber *lSize = nil;
                        [u getResourceValue:&lSize forKey:NSURLFileSizeKey error:NULL];
                        lf.fileSize = lSize ? lSize.unsignedLongLongValue : 0;
                        [localFiles addObject:lf];
                        localByName[lf.basename.lowercaseString] = lf;
                    }

                    FNVSteamCloudSyncPlan *plan = FNVSteamCloudBuildSyncPlan(localFiles, toConsider, remoteAll, uploadPrefix, baseline);
                    NSMutableArray<FNVSteamCloudFile *> *finalDownloads = [plan.downloads mutableCopy];
                    NSMutableArray<NSDictionary *> *finalUploads = [plan.uploads mutableCopy];

                    BOOL proceed = !report.error;
                    if (proceed && plan.conflicts.count > 0) {
                        report.hadConflict = YES;
                        if (!allowPrompt || !conflictHandler) {
                            proceed = NO;
                            report.skippedByUser = YES;
                        } else {
                            // Disconnect before showing UI so the socket never stalls/times out while the user decides.
                            [client disconnect];
                            client = nil;
                            dispatch_semaphore_t choiceSem = dispatch_semaphore_create(0);
                            __block FNVSteamCloudConflictResolution resolution = FNVSteamCloudConflictSkip;
                            dispatch_async(dispatch_get_main_queue(), ^{
                                __block BOOL resolved = NO;
                                conflictHandler(plan.conflicts, ^(FNVSteamCloudConflictResolution res) {
                                    if (resolved) return;
                                    resolved = YES;
                                    resolution = res;
                                    dispatch_semaphore_signal(choiceSem);
                                });
                            });
                            dispatch_semaphore_wait(choiceSem, DISPATCH_TIME_FOREVER);

                            if (resolution == FNVSteamCloudConflictSkip) {
                                proceed = NO;
                                report.skippedByUser = YES;
                            } else if (resolution == FNVSteamCloudConflictKeepDevice) {
                                for (FNVSteamCloudConflictItem *ci in plan.conflicts) {
                                    FNVSteamCloudLocalFile *lf = localByName[ci.basename.lowercaseString];
                                    if (lf && ci.cloudPath.length) {
                                        [finalUploads addObject:@{@"local": lf, @"cloudPath": ci.cloudPath}];
                                    }
                                }
                            } else if (resolution == FNVSteamCloudConflictUseCloud) {
                                for (FNVSteamCloudConflictItem *ci in plan.conflicts) {
                                    FNVSteamCloudFile *rf = remoteByName[ci.basename.lowercaseString];
                                    if (rf) [finalDownloads addObject:rf];
                                }
                            }
                        }
                    }

                    if (proceed) {
                        if (!client && (finalDownloads.count > 0 || finalUploads.count > 0)) {
                            client = [FNVSteamClient new];
                            NSError *reconnErr = nil;
                            if (![self connectClient:client auth:auth error:&reconnErr]) {
                                report.error = reconnErr;
                                proceed = NO;
                            }
                        }
                    }

                    if (proceed) {
                        // Record matching unchanged saves in the baseline so future one-sided edits sync cleanly.
                        for (FNVSteamCloudLocalFile *lf in localFiles) {
                            NSString *key = lf.basename.lowercaseString;
                            FNVSteamCloudFile *rf = remoteByName[key];
                            NSString *lHex = SHA1HexString(lf.sha1);
                            NSString *rHex = SHA1HexString(rf.sha1);
                            if (lHex && rHex && [lHex isEqualToString:rHex]) {
                                baseline[key] = lHex;
                            }
                        }

                        // 1. Download selected / user-confirmed cloud saves.
                        NSData *encKeyCache = nil;
                        for (FNVSteamCloudFile *cf in finalDownloads) {
                            @autoreleasepool {
                                if (self.gameRunning) {
                                    if (!report.error) report.error = CloudErr(36, @"Save downloads deferred until the next launcher sync.");
                                    break;
                                }
                                NSError *dlErr = nil;
                                if ([self downloadCloudFile:cf client:client localDirURL:localDir
                                                   planned:localByName[cf.basename.lowercaseString]
                                               encKeyCache:&encKeyCache error:&dlErr]) {
                                    report.downloadedCount++;
                                    NSString *hex = SHA1HexString(cf.sha1);
                                    if (hex) baseline[cf.basename.lowercaseString] = hex;
                                } else if (!report.error) {
                                    report.error = dlErr;
                                }
                            }
                        }

                        // 2. Upload local / user-confirmed device saves.
                        if (finalUploads.count > 0) {
                            FNVPBEncoder batchEnc;
                            fnv_pb_init(&batchEnc);
                            fnv_pb_write_varint(&batchEnc, 1, kFNVSkyrim2011AppID);
                            fnv_pb_write_string(&batchEnc, 2, "iPad");
                            for (NSDictionary *item in finalUploads) {
                                fnv_pb_write_string(&batchEnc, 3, ((NSString *)item[@"cloudPath"]).UTF8String);
                            }
                            fnv_pb_write_varint(&batchEnc, 5, 1);
                            NSData *batchBody = [NSData dataWithBytes:batchEnc.buf length:batchEnc.len];
                            fnv_pb_free(&batchEnc);

                            NSError *batchErr = nil;
                            NSData *batchRsp = [self callClient:client method:@"Cloud.BeginAppUploadBatch#1" body:batchBody timeout:20.0 error:&batchErr];
                            uint64_t batchID = 0;
                            if (batchRsp) {
                                FNVPBReader br;
                                fnv_pb_reader_init(&br, batchRsp.bytes, batchRsp.length);
                                FNVPBField bf;
                                while (fnv_pb_next(&br, &bf)) {
                                    if (bf.field == 1 && bf.wire_type == FNV_PB_WIRE_VARINT) batchID = bf.varint;
                                }
                            }
                            if (!batchRsp || batchID == 0) {
                                if (!report.error) report.error = batchErr ?: CloudErr(35, @"BeginAppUploadBatch failed");
                            } else {
                                BOOL allOK = YES;
                                NSMutableDictionary *pendingHashes = [NSMutableDictionary dictionary];
                                for (NSDictionary *item in finalUploads) {
                                    @autoreleasepool {
                                        FNVSteamCloudLocalFile *lf = item[@"local"];
                                        NSError *upErr = nil;
                                        if ([self uploadLocalFile:lf
                                                           cloudPath:item[@"cloudPath"]
                                                             batchID:batchID
                                                              client:client
                                                               error:&upErr]) {
                                            NSString *hex = SHA1HexString(lf.sha1);
                                            if (hex) pendingHashes[lf.basename.lowercaseString] = hex;
                                        } else {
                                            allOK = NO;
                                            if (!report.error) report.error = upErr;
                                        }
                                    }
                                }
                                FNVPBEncoder doneEnc;
                                fnv_pb_init(&doneEnc);
                                fnv_pb_write_varint(&doneEnc, 1, kFNVSkyrim2011AppID);
                                fnv_pb_write_varint(&doneEnc, 2, batchID);
                                fnv_pb_write_varint(&doneEnc, 3, allOK ? 1 : 2);
                                NSData *doneBody = [NSData dataWithBytes:doneEnc.buf length:doneEnc.len];
                                fnv_pb_free(&doneEnc);
                                NSData *receipt = [self callClient:client method:@"Cloud.CompleteAppUploadBatchBlocking#1"
                                                              body:doneBody timeout:20.0 error:&batchErr];
                                if (allOK && receipt) {
                                    [baseline addEntriesFromDictionary:pendingHashes];
                                    report.uploadedCount += pendingHashes.count;
                                } else if (!report.error) {
                                    report.error = batchErr ?: CloudErr(47, @"Steam did not confirm the save upload batch.");
                                }
                            }
                        }

                        [self saveBaseline:baseline forAccount:auth.accountName ?: @""];
                    }
                }
            }

            if (client) [client disconnect];

            NSString *summary;
            if (report.error) {
                summary = [NSString stringWithFormat:@"Issue: %@", report.error.localizedDescription];
            } else if (report.hadConflict && report.skippedByUser) {
                summary = allowPrompt
                    ? @"Sync skipped — local and cloud saves left unchanged"
                    : @"Save conflict — open Settings to choose device or cloud saves";
            } else {
                summary = [NSString stringWithFormat:@"%lu downloaded, %lu uploaded (%lu in cloud, %lu selected)",
                           (unsigned long)report.downloadedCount,
                           (unsigned long)report.uploadedCount,
                           (unsigned long)report.remoteEssCount,
                           (unsigned long)report.selectedCount];
            }
            [[NSUserDefaults standardUserDefaults] setObject:summary forKey:kCloudLastSummaryKey];
            fprintf(stderr, "[steam-cloud] %s\n", summary.UTF8String);

            self.syncing = NO;
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(report);
                });
            }
        }
    });
}

- (void)syncWithBackgroundTask {
    if (!self.isSignedIn || !self.localSavesDirectory) return;
    __block UIBackgroundTaskIdentifier bgID = UIBackgroundTaskInvalid;
    UIApplication *app = UIApplication.sharedApplication;
    bgID = [app beginBackgroundTaskWithName:@"FNVSteamCloudSync" expirationHandler:^{
        if (bgID != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:bgID];
            bgID = UIBackgroundTaskInvalid;
        }
    }];
    [self syncWithAllowPrompt:NO completion:^(FNVSteamCloudSyncReport *report) {
        (void)report;
        if (bgID != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:bgID];
            bgID = UIBackgroundTaskInvalid;
        }
    }];
}

@end
