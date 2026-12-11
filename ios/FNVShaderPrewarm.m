#import "FNVShaderPrewarm.h"
#import <Metal/Metal.h>
#import <CommonCrypto/CommonDigest.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zlib.h>
#include "sm2msl.h"
#include "prewarm_policy.h"

static NSString *const kPrewarmErrorDomain = @"dev.fnvshim.shader.prewarm";
static const NSInteger kPrewarmSchemaVersion = 1;

static inline uint32_t Rd32LE(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static NSData *ComputeSHA1(NSData *blob) {
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(blob.bytes, (CC_LONG)blob.length, digest);
    return [NSData dataWithBytes:digest length:CC_SHA1_DIGEST_LENGTH];
}

static NSString * _Nullable FindChildCI(NSString *dir, NSString *target) {
    NSArray<NSString *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    for (NSString *name in items) {
        if ([name caseInsensitiveCompare:target] == NSOrderedSame) {
            return [dir stringByAppendingPathComponent:name];
        }
    }
    return nil;
}

static void CollectShaderFiles(NSURL * _Nullable gameRoot,
                               NSArray<NSURL *> * _Nullable * _Nullable outBSAs,
                               NSArray<NSURL *> * _Nullable * _Nullable outFXPs,
                               NSString * _Nullable * _Nullable outFingerprint) {
    NSMutableArray<NSURL *> *bsas = [NSMutableArray array];
    NSMutableArray<NSURL *> *fxps = [NSMutableArray array];
    NSMutableArray<NSString *> *fpParts = [NSMutableArray array];

    NSString *rootPath = gameRoot.path;
    NSString *dataPath = rootPath.length ? FindChildCI(rootPath, @"Data") : nil;
    NSFileManager *fm = NSFileManager.defaultManager;

    if (dataPath.length) {
        NSArray<NSString *> *dataItems = [[fm contentsOfDirectoryAtPath:dataPath error:NULL]
                                          sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        for (NSString *name in dataItems) {
            if ([name hasPrefix:@"."]) continue;
            NSString *lower = name.lowercaseString;
            if (![lower hasSuffix:@".bsa"] || ![lower containsString:@"shader"]) continue;
            NSString *full = [dataPath stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:NULL];
            if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
            uint64_t sz = [attrs[NSFileSize] unsignedLongLongValue];
            [bsas addObject:[NSURL fileURLWithPath:full]];
            [fpParts addObject:[NSString stringWithFormat:@"bsa:%@:%llu", lower, sz]];
        }

        NSString *shadersDir = FindChildCI(dataPath, @"shadersfx");
        if (shadersDir.length) {
            NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:shadersDir];
            NSMutableArray<NSString *> *relPaths = [NSMutableArray array];
            for (NSString *rel in en) {
                if ([rel.lowercaseString hasSuffix:@".fxp"]) [relPaths addObject:rel];
            }
            [relPaths sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
            for (NSString *rel in relPaths) {
                NSString *full = [shadersDir stringByAppendingPathComponent:rel];
                NSDictionary *attrs = [fm attributesOfItemAtPath:full error:NULL];
                if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
                uint64_t sz = [attrs[NSFileSize] unsignedLongLongValue];
                [fxps addObject:[NSURL fileURLWithPath:full]];
                [fpParts addObject:[NSString stringWithFormat:@"fxp:%@:%llu", rel.lowercaseString, sz]];
            }
        }
    }

    if (outBSAs) *outBSAs = bsas;
    if (outFXPs) *outFXPs = fxps;
    if (outFingerprint) *outFingerprint = [fpParts componentsJoinedByString:@"|"];
}

static NSURL *MarkerURL(void) {
    const char *overridePath = getenv("FNV_SHADER_PREWARM_MARKER");
    if (overridePath && *overridePath) {
        return [NSURL fileURLWithPath:[NSString stringWithUTF8String:overridePath]];
    }
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"fnv_shader_prewarm.json"];
}

NSArray<NSData *> *FNVShaderPrewarmExtractShadersFromFXP(NSData *fxpData) {
    NSMutableArray<NSData *> *out = [NSMutableArray array];
    const size_t n = fxpData.length;
    if (n < 16) return out;
    const uint8_t *b = (const uint8_t *)fxpData.bytes;

    size_t i = 0;
    while (i + 16 <= n) {
        BOOL isVS = (memcmp(b + i, "BSVS", 4) == 0);
        BOOL isPS = (!isVS && memcmp(b + i, "BSPS", 4) == 0);
        if (isVS || isPS) {
            uint32_t slen = Rd32LE(b + i + 8);
            if (slen >= 8 && (slen & 3u) == 0 && i + 12u + (size_t)slen <= n) {
                uint32_t ver = Rd32LE(b + i + 12);
                uint32_t endTok = Rd32LE(b + i + 12 + slen - 4);
                BOOL verOK = isVS ? ((ver & 0xFFFF0000u) == 0xFFFE0000u)
                                  : ((ver & 0xFFFF0000u) == 0xFFFF0000u);
                if (verOK && endTok == 0x0000FFFFu) {
                    [out addObject:[NSData dataWithBytes:b + i + 12 length:slen]];
                    i += 12u + (size_t)slen;
                    continue;
                }
            }
        }
        i++;
    }
    return out;
}

static void AppendUniqueShaders(NSData *fxpData,
                                BOOL isLighting,
                                NSMutableSet<NSData *> *seenSHA1,
                                NSMutableArray<NSData *> *coreOut,
                                NSMutableArray<NSData *> *lightingOut) {
    for (NSData *blob in FNVShaderPrewarmExtractShadersFromFXP(fxpData)) {
        NSData *sha = ComputeSHA1(blob);
        if ([seenSHA1 containsObject:sha]) continue;
        [seenSHA1 addObject:sha];
        if (isLighting) [lightingOut addObject:blob];
        else [coreOut addObject:blob];
    }
}

static void ScanBSAShaders(NSURL *bsaURL,
                           NSMutableSet<NSData *> *seenSHA1,
                           NSMutableArray<NSData *> *coreOut,
                           NSMutableArray<NSData *> *lightingOut) {
    NSData *data = [NSData dataWithContentsOfURL:bsaURL options:NSDataReadingMappedIfSafe error:NULL];
    if (data.length < 36) return;
    const uint8_t *b = (const uint8_t *)data.bytes;
    const size_t len = data.length;

    if (memcmp(b, "BSA\0", 4) != 0) return;
    uint32_t ver = Rd32LE(b + 4);
    uint32_t off = Rd32LE(b + 8);
    uint32_t flags = Rd32LE(b + 12);
    uint32_t folderCount = Rd32LE(b + 16);
    uint32_t fileCount = Rd32LE(b + 20);
    if ((ver != 103 && ver != 104) || off < 36 || (size_t)off > len) return;
    if ((uint64_t)folderCount * 16ULL > len - off) return;

    size_t pos = off;
    uint32_t *folderFileCounts = calloc(folderCount ? folderCount : 1, sizeof(uint32_t));
    if (!folderFileCounts) return;
    for (uint32_t fi = 0; fi < folderCount; fi++) {
        folderFileCounts[fi] = Rd32LE(b + pos + 8);
        pos += 16;
    }

    typedef struct {
        BOOL isLighting;
        BOOL compressed;
        uint32_t rawSize;
        uint32_t dataOff;
    } BSAFileEntry;

    BSAFileEntry *entries = calloc(fileCount ? fileCount : 1, sizeof(BSAFileEntry));
    if (!entries) {
        free(folderFileCounts);
        return;
    }

    BOOL defCompressed = (flags & 0x4u) != 0;
    BOOL embedNames = (flags & 0x100u) != 0;
    uint32_t idx = 0;

    for (uint32_t fi = 0; fi < folderCount; fi++) {
        if (pos >= len) break;
        uint8_t flen = b[pos++];
        if (pos + flen > len) break;
        size_t strLen = (flen > 0 && b[pos + flen - 1] == 0) ? (flen - 1) : flen;
        NSString *folderName = [[NSString alloc] initWithBytes:b + pos length:strLen encoding:NSISOLatin1StringEncoding] ?: @"";
        BOOL isLighting = [folderName.lowercaseString containsString:@"lighting"];
        pos += flen;

        uint32_t cnt = folderFileCounts[fi];
        for (uint32_t j = 0; j < cnt; j++) {
            if (pos + 16 > len || idx >= fileCount) break;
            uint32_t szRaw = Rd32LE(b + pos + 8);
            uint32_t doff = Rd32LE(b + pos + 12);
            pos += 16;
            entries[idx].isLighting = isLighting;
            entries[idx].compressed = defCompressed ^ ((szRaw & (1u << 30)) != 0);
            entries[idx].rawSize = szRaw & 0x3FFFFFFFu;
            entries[idx].dataOff = doff;
            idx++;
        }
    }
    free(folderFileCounts);

    for (uint32_t i = 0; i < idx && pos < len; i++) {
        const uint8_t *end = memchr(b + pos, 0, len - pos);
        if (!end) break;
        size_t nlen = (size_t)(end - (b + pos));
        NSString *fname = [[NSString alloc] initWithBytes:b + pos length:nlen encoding:NSISOLatin1StringEncoding] ?: @"";
        pos += nlen + 1;

        if (![fname.lowercaseString hasSuffix:@".fxp"]) continue;
        BSAFileEntry ent = entries[i];
        size_t p = ent.dataOff;
        uint32_t sz = ent.rawSize;
        if (p > len || sz > len - p) continue;

        if (embedNames) {
            if (sz < 1) continue;
            uint8_t el = b[p];
            if ((uint32_t)(1u + el) > sz) continue;
            p += 1u + el;
            sz -= 1u + el;
        }

        @autoreleasepool {
            NSData *fxpData = nil;
            if (ent.compressed) {
                if (sz < 4) continue;
                uint32_t origSz = Rd32LE(b + p);
                if (origSz == 0 || origSz > 64u * 1024u * 1024u) continue;
                NSMutableData *unpacked = [NSMutableData dataWithLength:origSz];
                uLongf destLen = origSz;
                if (uncompress((Bytef *)unpacked.mutableBytes, &destLen, b + p + 4, sz - 4) == Z_OK) {
                    unpacked.length = destLen;
                    fxpData = unpacked;
                }
            } else {
                fxpData = [NSData dataWithBytesNoCopy:(void *)(b + p) length:sz freeWhenDone:NO];
            }
            if (fxpData.length >= 16) {
                AppendUniqueShaders(fxpData, ent.isLighting, seenSHA1, coreOut, lightingOut);
            }
        }
    }

    free(entries);
}

BOOL FNVShaderPrewarmHasShaderData(NSURL * _Nullable gameRoot) {
    if (!gameRoot) return NO;
    NSArray<NSURL *> *bsas = nil;
    NSArray<NSURL *> *fxps = nil;
    CollectShaderFiles(gameRoot, &bsas, &fxps, nil);
    return (bsas.count > 0 || fxps.count > 0);
}

BOOL FNVShaderPrewarmIsReady(NSURL * _Nullable gameRoot) {
    if (!gameRoot) return NO;
    NSString *fp = nil;
    CollectShaderFiles(gameRoot, nil, nil, &fp);
    if (!fp.length) return NO;

    NSData *data = [NSData dataWithContentsOfURL:MarkerURL()];
    if (!data.length) return NO;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:NSDictionary.class]) return NO;
    if ([obj[@"schema"] integerValue] != kPrewarmSchemaVersion) return NO;
    if (![obj[@"completed"] boolValue]) return NO;
    NSString *osVer = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"";
    if (![obj[@"osVersion"] isKindOfClass:NSString.class] || ![obj[@"osVersion"] isEqualToString:osVer]) return NO;
    if (![obj[@"fingerprint"] isKindOfClass:NSString.class] || ![obj[@"fingerprint"] isEqualToString:fp]) return NO;
    return YES;
}

BOOL FNVShaderPrewarmNeedsRun(NSURL * _Nullable gameRoot) {
    const char *off = getenv("FNV_NO_SHADER_PREWARM");
    if (off && strcmp(off, "1") == 0) return NO;
    if (!MTLCreateSystemDefaultDevice()) return NO;
    if (!FNVShaderPrewarmHasShaderData(gameRoot)) return NO;
    return !FNVShaderPrewarmIsReady(gameRoot);
}

BOOL FNVShaderPrewarmRun(NSURL *gameRoot,
                         volatile int * _Nullable cancelFlag,
                         FNVShaderPrewarmProgress _Nullable progress,
                         NSError **error) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
        if (error) {
            *error = [NSError errorWithDomain:kPrewarmErrorDomain code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"Metal device unavailable"}];
        }
        return NO;
    }

    NSArray<NSURL *> *bsas = nil;
    NSArray<NSURL *> *fxps = nil;
    NSString *fp = nil;
    CollectShaderFiles(gameRoot, &bsas, &fxps, &fp);
    if (bsas.count == 0 && fxps.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:kPrewarmErrorDomain code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"No Skyrim shader archives found"}];
        }
        return NO;
    }

    if (progress) progress(0, 0, 0, @"Scanning shader archives...");

    NSMutableSet<NSData *> *seenSHA1 = [NSMutableSet set];
    NSMutableArray<NSData *> *coreShaders = [NSMutableArray array];
    NSMutableArray<NSData *> *lightingShaders = [NSMutableArray array];

    for (NSURL *u in bsas) {
        if (cancelFlag && __atomic_load_n(cancelFlag, __ATOMIC_RELAXED)) return NO;
        ScanBSAShaders(u, seenSHA1, coreShaders, lightingShaders);
    }
    for (NSURL *u in fxps) {
        if (cancelFlag && __atomic_load_n(cancelFlag, __ATOMIC_RELAXED)) return NO;
        NSData *d = [NSData dataWithContentsOfURL:u options:NSDataReadingMappedIfSafe error:NULL];
        if (d.length >= 16) {
            BOOL isLighting = [u.path.lowercaseString containsString:@"lighting"];
            AppendUniqueShaders(d, isLighting, seenSHA1, coreShaders, lightingShaders);
        }
    }

    NSMutableArray<NSData *> *ordered = [NSMutableArray arrayWithCapacity:coreShaders.count + lightingShaders.count];
    [ordered addObjectsFromArray:coreShaders];
    [ordered addObjectsFromArray:lightingShaders];

    NSUInteger total = ordered.count;
    if (total == 0) {
        if (error) {
            *error = [NSError errorWithDomain:kPrewarmErrorDomain code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"No valid DX9 shaders found"}];
        }
        return NO;
    }

    MTLCompileOptions *copts = [MTLCompileOptions new];
    if (@available(macOS 15.0, iOS 18.0, *)) {
        copts.mathMode = MTLMathModeSafe;
    }

    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    NSProcessInfo *process = NSProcessInfo.processInfo;
    unsigned workers = skyrim_prewarm_workers((unsigned)process.activeProcessorCount,
                                               (int)process.thermalState,
                                               process.lowPowerModeEnabled);
    dispatch_semaphore_t sem = dispatch_semaphore_create(workers);
    fprintf(stderr, "[metal] launcher shader workers=%u\n", workers);
    dispatch_group_t grp = dispatch_group_create();
    __block uint32_t doneCnt = 0;
    __block uint32_t compiledCnt = 0;
    NSArray<NSData *> *shadersSnapshot = [ordered copy];

    if (progress) progress(0, total, 0, @"Precompiling shaders for smooth gameplay...");

    for (NSUInteger i = 0; i < total; i++) {
        if (cancelFlag && __atomic_load_n(cancelFlag, __ATOMIC_RELAXED)) break;
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (cancelFlag && __atomic_load_n(cancelFlag, __ATOMIC_RELAXED)) {
            dispatch_semaphore_signal(sem);
            break;
        }
        NSData *blob = shadersSnapshot[i];
        dispatch_group_async(grp, q, ^{
            @autoreleasepool {
                if (!(cancelFlag && __atomic_load_n(cancelFlag, __ATOMIC_RELAXED))) {
                    SMInfo info;
                    char errBuf[256];
                    const uint32_t *tok = (const uint32_t *)blob.bytes;
                    size_t ntok = blob.length / 4u;
                    if (sm_reflect(tok, ntok, &info, errBuf, sizeof(errBuf))) {
                        info.depth_mask_in = 0;
                        char *msl = sm_translate(tok, ntok, &info, NULL, 0, errBuf, sizeof(errBuf));
                        if (msl) {
                            NSString *src = [NSString stringWithUTF8String:msl];
                            free(msl);
                            if (src.length) {
                                id<MTLLibrary> lib = [dev newLibraryWithSource:src options:copts error:nil];
                                if (lib) __atomic_fetch_add(&compiledCnt, 1u, __ATOMIC_RELAXED);
                            }
                        }
                    }
                    uint32_t d = __atomic_add_fetch(&doneCnt, 1u, __ATOMIC_RELAXED);
                    uint32_t c = __atomic_load_n(&compiledCnt, __ATOMIC_RELAXED);
                    if (progress && (d == 1 || d == total || (d & 15u) == 0)) {
                        progress((NSUInteger)d, total, (NSUInteger)c, @"Precompiling shaders...");
                    }
                }
            }
            dispatch_semaphore_signal(sem);
        });
    }

    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    if (cancelFlag && __atomic_load_n(cancelFlag, __ATOMIC_RELAXED)) {
        if (error) {
            *error = [NSError errorWithDomain:kPrewarmErrorDomain code:4
                                     userInfo:@{NSLocalizedDescriptionKey: @"Shader precompilation skipped"}];
        }
        return NO;
    }

    double secs = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e9;
    uint32_t finalCompiled = __atomic_load_n(&compiledCnt, __ATOMIC_RELAXED);
    fprintf(stderr, "[metal] precompiled %u/%lu Skyrim shaders in %.1f s\n",
            finalCompiled, (unsigned long)total, secs);

    NSURL *markerURL = MarkerURL();
    [NSFileManager.defaultManager createDirectoryAtURL:markerURL.URLByDeletingLastPathComponent
                           withIntermediateDirectories:YES attributes:nil error:NULL];
    NSDictionary *marker = @{
        @"schema": @(kPrewarmSchemaVersion),
        @"completed": @YES,
        @"osVersion": NSProcessInfo.processInfo.operatingSystemVersionString ?: @"",
        @"fingerprint": fp ?: @"",
        @"totalShaders": @(total),
        @"compiledShaders": @(finalCompiled),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:marker options:NSJSONWritingPrettyPrinted error:NULL];
    if (json) [json writeToURL:markerURL atomically:YES];
    return YES;
}
