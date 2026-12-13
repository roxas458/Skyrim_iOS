#import "FNVModArchive.h"
#include <sys/stat.h>
#include <sys/types.h>

// Minimal C ABI declarations for iOS/macOS system libarchive (-larchive).
struct archive;
struct archive_entry;

extern struct archive *archive_read_new(void);
extern int archive_read_support_filter_all(struct archive *);
extern int archive_read_support_format_all(struct archive *);
extern int archive_read_open_filename(struct archive *, const char *filename, size_t block_size);
extern int archive_read_next_header(struct archive *, struct archive_entry **);
extern int archive_read_data_skip(struct archive *);
extern int archive_read_data_block(struct archive *, const void **buff, size_t *size, int64_t *offset);
extern int archive_read_close(struct archive *);
extern int archive_read_free(struct archive *);
extern const char *archive_error_string(struct archive *);
extern const char *archive_entry_pathname(struct archive_entry *);
extern const char *archive_entry_pathname_utf8(struct archive_entry *);
extern mode_t archive_entry_filetype(struct archive_entry *);
extern int64_t archive_entry_size(struct archive_entry *);
extern int archive_entry_size_is_set(struct archive_entry *);

enum {
    FNV_ARCHIVE_EOF = 1,
    FNV_ARCHIVE_OK = 0,
    FNV_ARCHIVE_WARN = -20,
};

static NSError *ArchiveError(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:@"FNVModArchive"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"Archive error."}];
}

@implementation FNVModArchiveEntry
@end

@implementation FNVModArchive

+ (nullable NSString *)normalizedSafeRelativePath:(NSString *)rawPath {
    if (!rawPath.length || [rawPath rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    NSString *s = [rawPath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    while ([s hasPrefix:@"./"]) s = [s substringFromIndex:2];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    if (!s.length) return nil;

    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"/"];
    NSMutableArray<NSString *> *clean = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *part in parts) {
        if (!part.length || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."] || [part containsString:@":"]) {
            return nil; // Path traversal or drive specifier rejected
        }
        [clean addObject:part];
    }
    return clean.count ? [clean componentsJoinedByString:@"/"] : nil;
}

static NSString *ArchiveEntryRawPath(struct archive_entry *entry) {
    const char *utf8 = archive_entry_pathname_utf8(entry);
    const char *raw = utf8 ? utf8 : archive_entry_pathname(entry);
    if (!raw) return @"";
    NSString *s = [NSString stringWithUTF8String:raw];
    if (!s) s = [NSString stringWithCString:raw encoding:NSISOLatin1StringEncoding];
    return s ?: @"";
}

+ (struct archive *)openArchiveForReadingAtURL:(NSURL *)url error:(NSError **)error {
    if (!url.isFileURL || ![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
        if (error) *error = ArchiveError(1, @"Archive file does not exist.");
        return NULL;
    }
    struct archive *a = archive_read_new();
    if (!a) {
        if (error) *error = ArchiveError(2, @"Failed to allocate archive reader.");
        return NULL;
    }
    archive_read_support_filter_all(a);
    archive_read_support_format_all(a);
    if (archive_read_open_filename(a, url.fileSystemRepresentation, 65536) != FNV_ARCHIVE_OK) {
        const char *es = archive_error_string(a);
        NSString *msg = es ? [NSString stringWithUTF8String:es] : @"Could not open archive.";
        archive_read_free(a);
        if (error) *error = ArchiveError(3, msg);
        return NULL;
    }
    return a;
}

+ (nullable NSArray<FNVModArchiveEntry *> *)listEntriesAtURL:(NSURL *)archiveURL error:(NSError **)error {
    struct archive *a = [self openArchiveForReadingAtURL:archiveURL error:error];
    if (!a) return nil;

    NSMutableArray<FNVModArchiveEntry *> *entries = [NSMutableArray array];
    struct archive_entry *entry = NULL;
    int r = FNV_ARCHIVE_OK;
    while ((r = archive_read_next_header(a, &entry)) == FNV_ARCHIVE_OK || r == FNV_ARCHIVE_WARN) {
        NSString *raw = ArchiveEntryRawPath(entry);
        NSString *safe = [self normalizedSafeRelativePath:raw];
        mode_t ftype = archive_entry_filetype(entry);
        BOOL isDir = S_ISDIR(ftype) || [raw hasSuffix:@"/"] || [raw hasSuffix:@"\\"];
        BOOL isReg = S_ISREG(ftype) || (ftype == 0 && !isDir);
        if (safe.length && (isDir || isReg)) {
            FNVModArchiveEntry *item = [FNVModArchiveEntry new];
            item.path = safe;
            int64_t sz = archive_entry_size(entry);
            item.size = sz > 0 ? (uint64_t)sz : 0;
            item.isDirectory = isDir;
            [entries addObject:item];
        }
        archive_read_data_skip(a);
    }

    if (r != FNV_ARCHIVE_EOF) {
        const char *es = archive_error_string(a);
        NSString *msg = es ? [NSString stringWithUTF8String:es] : @"Archive read error.";
        archive_read_close(a);
        archive_read_free(a);
        if (error) *error = ArchiveError(4, msg);
        return nil;
    }

    archive_read_close(a);
    archive_read_free(a);
    return entries;
}

+ (nullable NSData *)readEntryNamed:(NSString *)entryPath
                   fromArchiveAtURL:(NSURL *)archiveURL
                           maxBytes:(NSUInteger)maxBytes
                              error:(NSError **)error {
    NSString *target = [self normalizedSafeRelativePath:entryPath];
    if (!target.length) {
        if (error) *error = ArchiveError(5, @"Invalid archive entry path.");
        return nil;
    }
    struct archive *a = [self openArchiveForReadingAtURL:archiveURL error:error];
    if (!a) return nil;

    NSMutableData *result = nil;
    struct archive_entry *entry = NULL;
    int r = FNV_ARCHIVE_OK;
    while ((r = archive_read_next_header(a, &entry)) == FNV_ARCHIVE_OK || r == FNV_ARCHIVE_WARN) {
        NSString *raw = ArchiveEntryRawPath(entry);
        NSString *safe = [self normalizedSafeRelativePath:raw];
        if (safe && [safe caseInsensitiveCompare:target] == NSOrderedSame) {
            mode_t ftype = archive_entry_filetype(entry);
            if (!S_ISREG(ftype) && ftype != 0) break;
            int64_t sz = archive_entry_size(entry);
            if (maxBytes > 0 && sz > (int64_t)maxBytes) {
                archive_read_close(a);
                archive_read_free(a);
                if (error) *error = ArchiveError(6, @"Archive entry exceeds maximum size limit.");
                return nil;
            }
            BOOL knownSize = archive_entry_size_is_set(entry) && sz >= 0;
            result = [NSMutableData dataWithCapacity:(sz > 0 ? MIN((NSUInteger)sz, (NSUInteger)65536) : 4096)];
            const void *buff = NULL;
            size_t bsize = 0;
            int64_t off = 0;
            while ((r = archive_read_data_block(a, &buff, &bsize, &off)) == FNV_ARCHIVE_OK) {
                if (off < 0 || (uint64_t)off != result.length || (bsize && !buff)) break;
                if (maxBytes > 0 && bsize > maxBytes - result.length) {
                    result = nil;
                    if (error) *error = ArchiveError(6, @"Archive entry exceeds maximum size limit.");
                    break;
                }
                if (bsize > 0 && buff) {
                    [result appendBytes:buff length:bsize];
                }
            }
            if (result && (r != FNV_ARCHIVE_EOF || (knownSize && result.length != (uint64_t)sz))) {
                const char *es = archive_error_string(a);
                result = nil;
                if (error) *error = ArchiveError(7, es ? [NSString stringWithUTF8String:es] : @"Corrupt archive entry.");
            }
            break;
        }
        archive_read_data_skip(a);
    }

    archive_read_close(a);
    archive_read_free(a);
    if (!result && error && !*error) {
        *error = ArchiveError(8, [NSString stringWithFormat:@"Entry not found in archive: %@", target]);
    }
    return result;
}

+ (BOOL)extractArchiveAtURL:(NSURL *)archiveURL
                toDirectory:(NSURL *)destDir
                 pathMapper:(NSString * _Nullable (^ _Nullable)(NSString *archivePath))mapper
                   progress:(void (^ _Nullable)(NSUInteger doneFiles,
                                                NSUInteger totalFiles,
                                                uint64_t doneBytes,
                                                uint64_t totalBytes))progress
                      error:(NSError **)error {
    NSArray<FNVModArchiveEntry *> *entries = [self listEntriesAtURL:archiveURL error:error];
    if (!entries) return NO;

    NSUInteger totalFiles = 0;
    uint64_t totalBytes = 0;
    for (FNVModArchiveEntry *e in entries) {
        if (e.isDirectory) continue;
        NSString *mapped = mapper ? mapper(e.path) : e.path;
        NSString *safeDest = mapped.length ? [self normalizedSafeRelativePath:mapped] : nil;
        if (safeDest.length) {
            totalFiles++;
            totalBytes += e.size;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtURL:destDir withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }

    struct archive *a = [self openArchiveForReadingAtURL:archiveURL error:error];
    if (!a) return NO;

    NSUInteger doneFiles = 0;
    uint64_t doneBytes = 0;
    struct archive_entry *entry = NULL;
    int r = FNV_ARCHIVE_OK;
    BOOL ok = YES;
    NSString *destRootStd = destDir.URLByStandardizingPath.path;

    while ((r = archive_read_next_header(a, &entry)) == FNV_ARCHIVE_OK || r == FNV_ARCHIVE_WARN) {
        NSString *raw = ArchiveEntryRawPath(entry);
        mode_t ftype = archive_entry_filetype(entry);
        BOOL isDir = S_ISDIR(ftype) || [raw hasSuffix:@"/"] || [raw hasSuffix:@"\\"];

        // Strictly reject symlinks/special files or path traversal attempts in the archive itself.
        if (!isDir && ftype != 0 && !S_ISREG(ftype)) {
            ok = NO;
            if (error) *error = ArchiveError(9, @"Archive contains unsupported special file or symlink.");
            break;
        }

        NSString *safeIn = [self normalizedSafeRelativePath:raw];
        if (!safeIn) {
            if ([raw containsString:@".."]) {
                ok = NO;
                if (error) *error = ArchiveError(10, @"Unsafe path traversal inside archive.");
                break;
            }
            archive_read_data_skip(a);
            continue;
        }

        if (isDir) {
            archive_read_data_skip(a);
            continue;
        }

        NSString *mapped = mapper ? mapper(safeIn) : safeIn;
        if (!mapped.length) {
            archive_read_data_skip(a);
            continue;
        }
        NSString *safeDest = [self normalizedSafeRelativePath:mapped];
        if (!safeDest.length) {
            ok = NO;
            if (error) *error = ArchiveError(10, @"Unsafe destination path.");
            break;
        }

        NSURL *targetURL = [destDir URLByAppendingPathComponent:safeDest isDirectory:NO].URLByStandardizingPath;
        if (![targetURL.path hasPrefix:[destRootStd stringByAppendingString:@"/"]]) {
            ok = NO;
            if (error) *error = ArchiveError(10, @"Destination path escaped target directory.");
            break;
        }

        if (![fm createDirectoryAtURL:targetURL.URLByDeletingLastPathComponent
          withIntermediateDirectories:YES
                           attributes:nil
                                error:error]) {
            ok = NO;
            break;
        }

        FILE *fp = fopen(targetURL.fileSystemRepresentation, "wb");
        if (!fp) {
            ok = NO;
            if (error) *error = ArchiveError(11, [NSString stringWithFormat:@"Failed to create file %@", safeDest]);
            break;
        }

        const void *buff = NULL;
        size_t bsize = 0;
        int64_t off = 0;
        int dr = FNV_ARCHIVE_OK;
        uint64_t fileWritten = 0;
        // libarchive reports a CRC mismatch as a data warning. Never mark
        // such files (or buffered writes that fail at close) as installed.
        int64_t expected = archive_entry_size(entry);
        BOOL knownSize = archive_entry_size_is_set(entry) && expected >= 0;
        while ((dr = archive_read_data_block(a, &buff, &bsize, &off)) == FNV_ARCHIVE_OK) {
            if (off < 0 || (uint64_t)off < fileWritten || (bsize && !buff)) break;
            if ((uint64_t)off > fileWritten) {
                uint64_t gap = (uint64_t)off - fileWritten;
                if (fseeko(fp, off, SEEK_SET) != 0) {
                    dr = -30;
                    break;
                }
                fileWritten += gap;
            }
            if (bsize > 0 && buff) {
                if (fwrite(buff, 1, bsize, fp) != bsize) {
                    dr = -30;
                    break;
                }
                fileWritten += bsize;
                doneBytes += bsize;
            }
        }
        int closeStatus = fclose(fp);
        if (dr != FNV_ARCHIVE_EOF || closeStatus != 0 || (knownSize && fileWritten != (uint64_t)expected)) {
            ok = NO;
            const char *es = archive_error_string(a);
            if (error) *error = ArchiveError(12, es ? [NSString stringWithUTF8String:es] : @"Archive extraction failed.");
            break;
        }

        doneFiles++;
        if (progress) {
            progress(doneFiles, totalFiles, doneBytes, totalBytes);
        }
    }

    if (ok && r != FNV_ARCHIVE_EOF) {
        ok = NO;
        const char *es = archive_error_string(a);
        if (error) *error = ArchiveError(12, es ? [NSString stringWithUTF8String:es] : @"Archive stream truncated.");
    }

    archive_read_close(a);
    archive_read_free(a);
    return ok;
}

static BOOL IsSkyrimContentComponent(NSString *compLower, BOOL isSingleFileAtComponent) {
    NSSet<NSString *> *knownDirs = [NSSet setWithArray:@[
        @"meshes", @"textures", @"scripts", @"sound", @"music", @"interface",
        @"strings", @"seq", @"grass", @"lodsettings", @"shadersfx", @"video",
        @"skse", @"mcm", @"facegen", @"calientetools", @"nemesis_engine", @"docs"
    ]];
    if (!isSingleFileAtComponent) {
        return [knownDirs containsObject:compLower];
    }
    return [compLower hasSuffix:@".esm"] || [compLower hasSuffix:@".esp"] ||
           [compLower hasSuffix:@".esl"] || [compLower hasSuffix:@".bsa"] ||
           [compLower hasSuffix:@".bsl"];
}

+ (NSString *)detectSmartRootPrefixForEntries:(NSArray<FNVModArchiveEntry *> *)entries {
    // 1. Prefer an explicit "Data/" directory at depth 0 or depth 1.
    for (FNVModArchiveEntry *e in entries) {
        NSArray<NSString *> *parts = [e.path componentsSeparatedByString:@"/"];
        for (NSUInteger i = 0; i < MIN(parts.count, (NSUInteger)3); i++) {
            NSString *seg = parts[i].lowercaseString;
            if ([seg isEqualToString:@"fomod"]) break;
            if ([seg isEqualToString:@"data"]) {
                // Only treat as Data root if there is actually something inside Data/
                if (parts.count > i + 1 || e.isDirectory) {
                    NSArray<NSString *> *prefixParts = [parts subarrayWithRange:NSMakeRange(0, i + 1)];
                    return [[prefixParts componentsJoinedByString:@"/"] stringByAppendingString:@"/"];
                }
            }
        }
    }

    // 2. Check if depth-0 contains Skyrim assets/folders directly -> prefix is "".
    for (FNVModArchiveEntry *e in entries) {
        if (e.isDirectory) continue;
        NSArray<NSString *> *parts = [e.path componentsSeparatedByString:@"/"];
        if (parts.count == 0) continue;
        NSString *first = parts[0].lowercaseString;
        if ([first isEqualToString:@"fomod"]) continue;
        BOOL isFile = (parts.count == 1);
        if (IsSkyrimContentComponent(first, isFile)) {
            return @"";
        }
    }

    // 3. Check if all content lives inside one top-level wrapper folder holding Skyrim assets at depth 1.
    NSMutableSet<NSString *> *topFolders = [NSMutableSet set];
    for (FNVModArchiveEntry *e in entries) {
        if (e.isDirectory) continue;
        NSArray<NSString *> *parts = [e.path componentsSeparatedByString:@"/"];
        if (parts.count >= 2) {
            NSString *first = parts[0];
            if ([first.lowercaseString isEqualToString:@"fomod"]) continue;
            [topFolders addObject:first];
        }
    }
    if (topFolders.count == 1) {
        NSString *wrapper = topFolders.anyObject;
        for (FNVModArchiveEntry *e in entries) {
            if (e.isDirectory) continue;
            NSArray<NSString *> *parts = [e.path componentsSeparatedByString:@"/"];
            if (parts.count >= 2 && [parts[0] isEqualToString:wrapper]) {
                BOOL isFile = (parts.count == 2);
                if (IsSkyrimContentComponent(parts[1].lowercaseString, isFile)) {
                    return [wrapper stringByAppendingString:@"/"];
                }
            }
        }
    }

    return @"";
}

@end
