#import "game_data.h"
#import <CommonCrypto/CommonDigest.h>
#include <stdint.h>
#include <string.h>

static NSFileManager *fm(void) { return NSFileManager.defaultManager; }
static NSError *problem(NSString *message) {
    return [NSError errorWithDomain:@"SkyrimIOS.GameData" code:1
                            userInfo:@{NSLocalizedDescriptionKey:message}];
}
static BOOL fail(NSError **error, NSString *message) {
    if (error) *error = problem(message);
    return NO;
}
static NSURL *support(void) {
    return [[fm() URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
            URLByAppendingPathComponent:@"SkyrimIOS" isDirectory:YES];
}
static NSURL *backup(void) { return [support() URLByAppendingPathComponent:@"Game.previous" isDirectory:YES]; }
static BOOL exists(NSURL *u) { return [fm() fileExistsAtPath:u.path]; }

/* Case-insensitive lookup; reject ambiguous entries and symlinks. */
static NSURL *child(NSURL *root, NSString *name, NSError **error) {
    NSArray<NSURL *> *items = [fm() contentsOfDirectoryAtURL:root
                                includingPropertiesForKeys:@[NSURLIsSymbolicLinkKey]
                                options:0 error:error];
    if (!items) return nil;
    NSURL *match = nil;
    for (NSURL *u in items) {
        if ([u.lastPathComponent caseInsensitiveCompare:name] != NSOrderedSame) continue;
        NSNumber *link = nil;
        if (![u getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:error]) return nil;
        if (link.boolValue || match) {
            fail(error, [NSString stringWithFormat:@"Ambiguous or linked item: %@",name]);
            return nil;
        }
        match = u;
    }
    if (!match) fail(error,[NSString stringWithFormat:@"Missing %@", name]);
    return match;
}
static NSData *prefix(NSURL *url, NSUInteger count) {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if (!h) return nil;
    NSData *d = [h readDataUpToLength:count error:nil];
    [h closeAndReturnError:nil];
    return d;
}
static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1]<<8); }
static uint32_t le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24);
}
static BOOL pe32(NSURL *u) {
    NSData *d = prefix(u, 65536);
    if (d.length < 64) return NO;
    const uint8_t *p = d.bytes;
    uint32_t off = le32(p+60);
    return p[0]=='M' && p[1]=='Z' && off <= d.length-26 &&
        le32(p+off)==0x4550 && le16(p+off+4)==0x14c && le16(p+off+24)==0x10b;
}
static BOOL magic(NSURL *u, const char *m) {
    NSData *d = prefix(u, 4);
    return d.length == 4 && !memcmp(d.bytes,m,4);
}
static NSString *sha1Prefix(NSURL *u) {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingFromURL:u error:nil];
    if (!h) return @"unavailable";
    CC_SHA1_CTX ctx; CC_SHA1_Init(&ctx);
    BOOL ok = YES;
    for (;;) {
        NSData *d = [h readDataUpToLength:65536 error:nil];
        if (!d) { ok=NO; break; }
        if (!d.length) break;
        CC_SHA1_Update(&ctx,d.bytes,(CC_LONG)d.length);
    }
    [h closeAndReturnError:nil];
    if (!ok) return @"unavailable";
    unsigned char hash[CC_SHA1_DIGEST_LENGTH]; CC_SHA1_Final(hash,&ctx);
    return [NSString stringWithFormat:@"%02x%02x%02x%02x",hash[0],hash[1],hash[2],hash[3]];
}
static NSArray<NSString *> *required(void) {
    return @[@"TESV.exe",@"d3dx9_42.dll",@"binkw32.dll",@"X3DAudio1_7.dll"];
}
static NSURL *module(NSURL *root, NSString *name, NSError **error) {
    NSURL *u = child(root,name,nil);
    if (!u && ![name isEqualToString:@"TESV.exe"]) {
        NSURL *redist = child(root,@"redist",nil);
        if (redist) u=child(redist,name,nil);
    }
    if (!u) fail(error,[NSString stringWithFormat:@"Missing or ambiguous %@",name]);
    return u;
}
static BOOL validate(NSURL *root, NSError **error) {
    for (NSString *name in required()) {
        NSURL *u = module(root,name,error);
        if (!u) return NO;
        if (!pe32(u)) return fail(error,[NSString stringWithFormat:@"%@ is not a supported x86 PE32 file",name]);
    }
    NSURL *data=child(root,@"Data",error);
    if (!data) return NO;
    NSURL *esm=child(data,@"Skyrim.esm",error);
    if (!esm || !magic(esm,"TES4")) return fail(error,@"Missing or invalid Data/Skyrim.esm");
    NSArray<NSString *> *archives=@[@"Skyrim - Misc.bsa",@"Skyrim - Meshes.bsa",@"Skyrim - Textures.bsa"];
    for (NSString *name in archives) {
        NSURL *u=child(data,name,error);
        if (!u || !magic(u,"BSA\0")) return fail(error,[NSString stringWithFormat:@"Missing or invalid %@",name]);
    }
    return YES;
}
/* Copy only regular files/directories. No symlinks, special files, or
 * case-colliding names. Destination is a fresh, private staging tree. */
static BOOL copyTree(NSURL *src, NSURL *dst, NSUInteger depth, NSError **error) {
    if (depth>64) return fail(error,@"Game folder nesting is too deep");
    NSDictionary *v=[src resourceValuesForKeys:@[NSURLIsSymbolicLinkKey,NSURLIsDirectoryKey,NSURLIsRegularFileKey] error:error];
    if (!v) return NO;
    if ([v[NSURLIsSymbolicLinkKey] boolValue]) return fail(error,@"Symbolic links are not supported");
    if ([v[NSURLIsRegularFileKey] boolValue]) return [fm() copyItemAtURL:src toURL:dst error:error];
    if (![v[NSURLIsDirectoryKey] boolValue]) return fail(error,@"Unsupported file type in Data");
    if (![fm() createDirectoryAtURL:dst withIntermediateDirectories:NO attributes:nil error:error]) return NO;
    NSArray<NSURL *> *items=[fm() contentsOfDirectoryAtURL:src includingPropertiesForKeys:nil options:0 error:error];
    if (!items) return NO;
    NSMutableSet *names=[NSMutableSet set];
    for (NSURL *u in items) {
        NSString *name=u.lastPathComponent;
        NSString *key=name.lowercaseString;
        if ([names containsObject:key]) return fail(error,@"Case-colliding names in game data");
        [names addObject:key];
        if (!copyTree(u,[dst URLByAppendingPathComponent:name],depth+1,error)) return NO;
    }
    return YES;
}

@implementation SkyrimGameData
+ (NSURL *)gameURL { return [support() URLByAppendingPathComponent:@"Game" isDirectory:YES]; }
+ (NSURL *)saveURL {
    NSURL *doc=[fm() URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    return [doc URLByAppendingPathComponent:@"SkyrimPort" isDirectory:YES];
}
+ (BOOL)prepareDirectories:(NSError **)error {
    if (![fm() createDirectoryAtURL:support() withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    if (exists(backup())) {
        if (!exists(self.gameURL)) {
            if (![fm() moveItemAtURL:backup() toURL:self.gameURL error:error]) return NO;
        } else if (![fm() removeItemAtURL:backup() error:error]) return NO;
    }
    NSURL *saves=[self.saveURL URLByAppendingPathComponent:@"Documents/My Games/Skyrim/Saves" isDirectory:YES];
    return [fm() createDirectoryAtURL:saves withIntermediateDirectories:YES attributes:nil error:error];
}
+ (BOOL)validateImportedGame:(NSError **)error { return validate(self.gameURL,error); }
+ (NSString *)status {
    NSError *error=nil;
    if (!validate(self.gameURL,&error)) return [NSString stringWithFormat:@"Game data: %@",error.localizedDescription ?: @"not imported"];
    NSURL *data=child(self.gameURL,@"Data",nil);
    NSUInteger esm=0,esp=0,bsa=0;
    for (NSURL *u in [fm() contentsOfDirectoryAtURL:data includingPropertiesForKeys:nil options:0 error:nil]) {
        NSString *ext=u.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"esm"]) ++esm;
        else if ([ext isEqualToString:@"esp"]) ++esp;
        else if ([ext isEqualToString:@"bsa"]) ++bsa;
    }
    NSString *hash=sha1Prefix(child(self.gameURL,@"TESV.exe",nil));
    NSString *version=@"unverified version; requires matching build fingerprint";
    return [NSString stringWithFormat:@"Imported: ESM %lu | ESP %lu | BSA %lu\nTESV SHA-1 prefix %@ (%@)",
            (unsigned long)esm,(unsigned long)esp,(unsigned long)bsa,hash,version];
}
+ (BOOL)importFolder:(NSURL *)source error:(NSError **)error {
    if (![self prepareDirectories:error]) return NO;
    NSString *src=source.URLByResolvingSymlinksInPath.path;
    NSString *owned=support().URLByResolvingSymlinksInPath.path;
    if ([src isEqualToString:owned] || [src hasPrefix:[owned stringByAppendingString:@"/"]] ||
        [owned hasPrefix:[src stringByAppendingString:@"/"]]) return fail(error,@"Select an external Skyrim installation folder");
    if (!validate(source,error)) return NO;
    NSURL *stage=[support() URLByAppendingPathComponent:[@"Import-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
    if (![fm() createDirectoryAtURL:stage withIntermediateDirectories:NO attributes:nil error:error]) return NO;
    BOOL ok=YES;
    for (NSString *name in required()) {
        NSURL *u=module(source,name,error);
        if (!u || !copyTree(u,[stage URLByAppendingPathComponent:name],0,error)) { ok=NO; break; }
    }
    if (ok) {
        NSURL *data=child(source,@"Data",error);
        ok=data && copyTree(data,[stage URLByAppendingPathComponent:@"Data"],0,error);
    }
    /* Optional original configuration and user-provided compatible inputs.
       No patching, generation or modification of executable files. */
    for (NSString *name in @[@"low.ini",@"medium.ini",@"high.ini",@"ultra.ini",@"VeryHigh.ini",@"Skyrim_default.ini",@"TESV_unpacked.exe",@"TESV.exe.unpacked.exe"]) {
        if (!ok) break;
        NSURL *u=child(source,name,nil);
        if (u) ok=copyTree(u,[stage URLByAppendingPathComponent:name],0,error);
    }
    if (ok) ok=validate(stage,error);
    if (ok && exists(self.gameURL)) ok=[fm() moveItemAtURL:self.gameURL toURL:backup() error:error];
    if (ok) {
        ok=[fm() moveItemAtURL:stage toURL:self.gameURL error:error];
        if (!ok && exists(backup())) [fm() moveItemAtURL:backup() toURL:self.gameURL error:nil];
        if (ok && exists(backup())) [fm() removeItemAtURL:backup() error:nil];
    }
    if (exists(stage)) [fm() removeItemAtURL:stage error:nil];
    return ok;
}
@end
