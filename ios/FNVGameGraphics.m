#import "FNVGameGraphics.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

NSNotificationName const FNVGameGraphicsDidChangeNotification = @"FNVGameGraphicsDidChange";

// ---- INI text -----------------------------------------------------------------------------

@implementation FNVIniEntry
- (instancetype)initWithSection:(NSString *)s key:(NSString *)k value:(NSString *)v {
    self = [super init];
    if (!self) return self;
    _section = [s copy]; _key = [k copy]; _value = [v copy];
    _ident = [NSString stringWithFormat:@"%@/%@", s.lowercaseString, k.lowercaseString];
    return self;
}
+ (instancetype)section:(NSString *)s key:(NSString *)k value:(NSString *)v {
    return [[self alloc] initWithSection:s key:k value:v];
}
@end

static NSString *Trimmed(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// "[Display]" -> "display". Not a header (including a "[" with no "]", which GetPrivateProfile
// as the host implements it also skips) -> nil.
static NSString *HeaderName(NSString *trimmed) {
    if (![trimmed hasPrefix:@"["]) return nil;
    NSRange close = [trimmed rangeOfString:@"]"];
    if (close.location == NSNotFound) return nil;
    return [[trimmed substringWithRange:NSMakeRange(1, close.location - 1)] lowercaseString];
}

// A `key=value` line, read the way the host's ini_get reads it: whitespace around both ends
// dropped, one pair of surrounding quotes dropped from the value. A ';' line is a comment.
static BOOL SplitKeyValue(NSString *trimmed, NSString **key, NSString **value) {
    if ([trimmed hasPrefix:@";"]) return NO;
    NSRange eq = [trimmed rangeOfString:@"="];
    if (eq.location == NSNotFound) return NO;
    NSString *k = Trimmed([trimmed substringToIndex:eq.location]);
    NSString *v = Trimmed([trimmed substringFromIndex:eq.location + 1]);
    if (!k.length) return NO;
    if (v.length >= 2) {
        unichar a = [v characterAtIndex:0], b = [v characterAtIndex:v.length - 1];
        if ((a == '"' || a == '\'') && a == b) v = [v substringWithRange:NSMakeRange(1, v.length - 2)];
    }
    *key = k; *value = v;
    return YES;
}

NSArray<FNVIniEntry *> *FNVIniParse(NSString *text) {
    NSMutableArray<FNVIniEntry *> *out = [NSMutableArray array];
    NSString *section = nil;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *t = Trimmed(line);
        NSString *h = HeaderName(t);
        if (h) { section = [t substringWithRange:NSMakeRange(1, [t rangeOfString:@"]"].location - 1)]; continue; }
        NSString *k, *v;
        if (section && SplitKeyValue(t, &k, &v)) [out addObject:[FNVIniEntry section:section key:k value:v]];
    }
    return out;
}

static BOOL ParseNumber(NSString *s, double *out) {
    NSString *t = Trimmed(s);
    if (!t.length) return NO;
    const char *c = t.UTF8String; char *end = NULL;
    double v = strtod(c, &end);
    if (end == c || *end != '\0' || !isfinite(v)) return NO;
    *out = v;
    return YES;
}

BOOL FNVIniValuesEqual(NSString *a, NSString *b) {
    if (!a || !b) return !a && !b;
    double x, y;
    if (ParseNumber(a, &x) && ParseNumber(b, &y)) return x == y;
    return [a caseInsensitiveCompare:b] == NSOrderedSame;
}

NSString *FNVIniApply(NSString *text, NSArray<FNVIniEntry *> *edits) {
    if (!edits.count) return text;
    // One edit per setting; a later one for the same setting wins.
    NSMutableDictionary<NSString *, FNVIniEntry *> *want = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (FNVIniEntry *e in edits) {
        if (!want[e.ident]) [order addObject:e.ident];
        want[e.ident] = e;
    }

    NSMutableArray<NSString *> *lines = [[text componentsSeparatedByString:@"\n"] mutableCopy];
    // New lines follow the file's own habit: Skyrim's files are CRLF, and a line we add must
    // not be the odd one out. Judged on the whole file, and on the neighbour where it is local.
    NSUInteger crlfCount = [text componentsSeparatedByString:@"\r\n"].count - 1;
    NSUInteger lfCount = [text componentsSeparatedByString:@"\n"].count - 1;
    BOOL crlf = crlfCount > 0 && crlfCount * 2 >= lfCount;

    BOOL touched = NO;
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    NSString *section = nil;
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = lines[i], *t = Trimmed(line);
        NSString *h = HeaderName(t);
        if (h) { section = h; continue; }
        NSString *k, *v;
        if (!section || !SplitKeyValue(t, &k, &v)) continue;
        NSString *ident = [NSString stringWithFormat:@"%@/%@", section, k.lowercaseString];
        FNVIniEntry *e = want[ident];
        if (!e) continue;
        [found addObject:ident];
        if (FNVIniValuesEqual(v, e.value)) continue;       // leave the player's own spelling alone
        lines[i] = [NSString stringWithFormat:@"%@=%@%@", k, e.value, [line hasSuffix:@"\r"] ? @"\r" : @""];
        touched = YES;
    }

    // Keys the file does not have, grouped by section in the order they were asked for.
    NSMutableArray<NSString *> *sectionOrder = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray<FNVIniEntry *> *> *bySection = [NSMutableDictionary dictionary];
    for (NSString *ident in order) {
        if ([found containsObject:ident]) continue;
        FNVIniEntry *e = want[ident];
        NSString *sec = e.section.lowercaseString;
        if (!bySection[sec]) { bySection[sec] = [NSMutableArray array]; [sectionOrder addObject:sec]; }
        [bySection[sec] addObject:e];
    }
    for (NSString *sec in sectionOrder) {
        NSArray<FNVIniEntry *> *group = bySection[sec];
        NSInteger header = -1, last = -1;
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *t = Trimmed(lines[i]), *h = HeaderName(t);
            if (h) {
                if (header >= 0) break;                    // the first occurrence of the section only
                if ([h isEqualToString:sec]) { header = (NSInteger)i; last = (NSInteger)i; }
                continue;
            }
            if (header >= 0 && t.length) last = (NSInteger)i;
        }
        if (header >= 0) {
            // After the section's last real line, not after its trailing blank lines.
            NSUInteger at = (NSUInteger)last + 1;
            NSString *suffix = ([lines[(NSUInteger)last] hasSuffix:@"\r"] || crlf) ? @"\r" : @"";
            for (FNVIniEntry *e in group)
                [lines insertObject:[NSString stringWithFormat:@"%@=%@%@", e.key, e.value, suffix] atIndex:at++];
        } else {
            // A file's final newline is the empty element after the last "\n"; build the new
            // section before it, and give the file one if it had none.
            if (lines.count && [lines.lastObject length] == 0) [lines removeLastObject];
            NSString *suffix = crlf ? @"\r" : @"";
            [lines addObject:[NSString stringWithFormat:@"[%@]%@", ((FNVIniEntry *)group[0]).section, suffix]];
            for (FNVIniEntry *e in group) [lines addObject:[NSString stringWithFormat:@"%@=%@%@", e.key, e.value, suffix]];
            [lines addObject:@""];
        }
        touched = YES;
    }
    if (!touched) return text;
    NSString *out = [lines componentsJoinedByString:@"\n"];
    if (![out hasSuffix:@"\n"]) out = [out stringByAppendingString:@"\n"];
    return out;
}

// The host reads narrow strings. An embedded NUL can make an apparently
// successful merge invisible to it, especially for a UTF-16 file.
static NSData *ReadIniBytes(NSString *path) {
    struct stat st;
    if (!path.length || lstat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) return nil;
    NSData *bytes = [NSData dataWithContentsOfFile:path];
    if (bytes.length && memchr(bytes.bytes, 0, bytes.length)) return nil;
    return bytes;
}

FNVIniWrite FNVIniMergeFile(NSString *path, NSArray<FNVIniEntry *> *edits, NSString *backupSuffix) {
    NSData *original = ReadIniBytes(path);
    if (!original) return FNVIniWriteFailed;
    // Latin-1 maps every byte to a character and back, so a byte this code does not understand
    // is carried through untouched rather than lost.
    NSString *text = [[NSString alloc] initWithData:original encoding:NSISOLatin1StringEncoding];
    if (!text) return FNVIniWriteFailed;
    NSString *merged = FNVIniApply(text, edits);
    if ([merged isEqualToString:text]) return FNVIniWriteUnchanged;
    NSData *data = [merged dataUsingEncoding:NSISOLatin1StringEncoding allowLossyConversion:NO];
    if (!data) return FNVIniWriteFailed;      // an edit with a character Latin-1 cannot hold

    NSString *createdBackup = nil;
    if (backupSuffix.length) {
        NSString *backup = [path stringByAppendingString:backupSuffix];
        if (!ReadIniBytes(backup)) {
            // Atomically publish the complete copy with no replacement. A
            // directory, symlink or unreadable file at the backup path must
            // never be mistaken for an existing backup or removed on failure.
            NSString *temp = [backup stringByAppendingFormat:@".%@", NSUUID.UUID.UUIDString];
            if (![original writeToFile:temp atomically:YES]) return FNVIniWriteFailed;
            int result = link(temp.fileSystemRepresentation, backup.fileSystemRepresentation);
            unlink(temp.fileSystemRepresentation);
            if (result != 0) return FNVIniWriteFailed;
            createdBackup = backup;
        }
    }
    if (![data writeToFile:path atomically:YES]) {
        // A new backup is treated as evidence of a prior choice at launch.
        // Remove it only when the original and our copy are both intact.
        if (createdBackup && [original isEqualToData:ReadIniBytes(path)] &&
            [original isEqualToData:ReadIniBytes(createdBackup)])
            unlink(createdBackup.fileSystemRepresentation);
        return FNVIniWriteFailed;
    }
    NSData *back = ReadIniBytes(path);
    return [back isEqualToData:data] ? FNVIniWriteChanged : FNVIniWriteFailed;
}

// ---- presets ------------------------------------------------------------------------------

NSString *FNVQualityPresetName(FNVQualityPreset p) {
    switch (p) {
    case FNVPresetLow: return @"Low";
    case FNVPresetMedium: return @"Medium";
    case FNVPresetHigh: return @"High";
    case FNVPresetVeryHigh: return @"Ultra";
    default: return @"Custom";
    }
}

NSString *FNVQualityPresetFileName(FNVQualityPreset p) {
    switch (p) {
    case FNVPresetLow: return @"low.ini";
    case FNVPresetMedium: return @"medium.ini";
    case FNVPresetHigh: return @"high.ini";
    case FNVPresetVeryHigh: return @"VeryHigh.ini";
    default: return nil;
    }
}

NSString *FNVGraphicsGroupName(FNVGraphicsGroup g) {
    switch (g) {
    case FNVGroupDrawDistance: return @"Draw distance";
    case FNVGroupTrees: return @"Trees";
    case FNVGroupGrass: return @"Grass";
    case FNVGroupWater: return @"Water reflections";
    }
    return @"";
}

static NSString *const kSkip = @"display/itexmipmapskip";
static NSString *const kAniso = @"display/imaxanisotropy";
static NSString *const kShadowRes = @"display/ishadowmapresolution";
static NSString *const kShadowPrimary = @"display/ishadowmapresolutionprimary";
static NSString *const kShadowSecondary = @"display/ishadowmapresolutionsecondary";
static NSString *const kShadowDist = @"display/fshadowdistance";

static NSArray<NSString *> *GroupIDs(FNVGraphicsGroup g) {
    switch (g) {
    case FNVGroupDrawDistance:
        return @[@"lod/flodfadeoutmultobjects", @"lod/flodfadeoutmultactors", @"lod/flodfadeoutmultitems",
                 @"terrainmanager/fblocklevel0distance", @"terrainmanager/fblocklevel1distance",
                 @"terrainmanager/fblockmaximumdistance", @"terrainmanager/fsplitdistancemult",
                 @"display/fmeshlodlevel1fadedist", @"display/fmeshlodlevel2fadedist"];
    case FNVGroupTrees:
        return @[@"terrainmanager/ftreeloaddistance", @"display/ftreesmidlodswitchdist"];
    case FNVGroupGrass:
        return @[@"grass/b30grassvs", @"grass/fgrassstartfadedistance"];
    case FNVGroupWater:
        return @[@"water/breflectlodland", @"water/breflectlodobjects", @"water/breflectlodtrees", @"water/breflectsky"];
    }
    return @[];
}

// A preset copied from a PC can contain unrelated preferences. Only merge the
// 39 recognized graphics keys. The UI owns AA, texture detail and render size.
static NSSet<NSString *> *PresetIDs(void) {
    static NSSet *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet *s = [NSMutableSet setWithArray:@[
            kAniso, kShadowRes, kShadowDist,
            @"display/itexmipmapminimum", @"display/fdecallod1", @"display/fdecallod2",
            @"display/iactorshadowcountint", @"display/iactorshadowcountext",
            @"display/fspecularlodstartfade", @"display/flightlodstartfade",
            @"display/fshadowbiasscale", @"display/ishadowmaskquarter", @"display/iblurdeferredshadowmask",
            @"display/imaxdecalsperframe", @"display/imaxskindecalsperframe",
            @"imagespace/iradialblurlevel", @"blurshaderhdr/bdohighdynamicrange",
            @"decals/bdecals", @"decals/bskinneddecals", @"decals/umaxdecals",
            @"decals/umaxskindecals", @"decals/umaxskindecalperactor"
        ]];
        for (NSInteger g = 0; g < FNV_GROUP_COUNT; ++g)
            [s addObjectsFromArray:GroupIDs((FNVGraphicsGroup)g)];
        keys = [s copy];
    });
    return keys;
}

static BOOL ValidPresetValue(FNVIniEntry *entry) {
    double v;
    if (!ParseNumber(entry.value, &v) || v < 0 || v > INT32_MAX) return NO;
    // The host reads integers with strtol, which would interpret e.g. 1e3
    // differently from the preset comparison and shadow-map calculations.
    const char *s = entry.value.UTF8String;
    if (s[strspn(s, "0123456789.")] != 0) return NO;
    NSString *kind = entry.key.lowercaseString;
    if ([kind hasPrefix:@"b"]) return v == 0 || v == 1;
    if (![kind hasPrefix:@"f"] && trunc(v) != v) return NO;
    if ([entry.ident isEqualToString:kShadowRes])
        return v == 512 || v == 1024 || v == 2048 || v == 4096;
    if ([entry.ident isEqualToString:kAniso])
        return v == 0 || v == 1 || v == 2 || v == 4 || v == 8 || v == 16;
    return YES;
}

static NSArray<NSString *> *KnobIDs(FNVGraphicsKnob k) {
    switch (k) {
    case FNVKnobTextureSkip: return @[kSkip];
    case FNVKnobAnisotropy: return @[kAniso];
    case FNVKnobShadowResolution: return @[kShadowRes, kShadowPrimary, kShadowSecondary];
    case FNVKnobShadowDistance: return @[kShadowDist];
    }
    return @[];
}

// The macOS launcher's pairing, which is the one that was benchmarked: Secondary is half of
// Primary, and never below 512 (its Low is 512/512/512, Medium 1024/1024/512, High 2048/2048/1024,
// Ultra 4096/4096/2048).
static NSInteger SecondaryShadowResolution(NSInteger primary) { return primary / 2 < 512 ? 512 : primary / 2; }

static NSArray<FNVIniEntry *> *ShadowResolutionEdits(NSInteger res) {
    return @[
        [FNVIniEntry section:@"Display" key:@"iShadowMapResolution" value:[NSString stringWithFormat:@"%ld", (long)res]],
        [FNVIniEntry section:@"Display" key:@"iShadowMapResolutionPrimary" value:[NSString stringWithFormat:@"%ld", (long)res]],
        [FNVIniEntry section:@"Display" key:@"iShadowMapResolutionSecondary"
                       value:[NSString stringWithFormat:@"%ld", (long)SecondaryShadowResolution(res)]],
    ];
}

static const NSUInteger kNearLimit = 8;      // "close" is about a fifth of the 39 judged settings, or fewer

static NSString *ReadLatin1(NSString *path) {
    NSData *d = ReadIniBytes(path);
    return d ? [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding] : nil;
}

static NSDictionary<NSString *, NSString *> *LookupByID(NSArray<FNVIniEntry *> *entries) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (FNVIniEntry *e in entries) if (!m[e.ident]) m[e.ident] = e.value;      // first one wins
    return m;
}

// The player may have copied the files from Windows, where case does not matter.
static NSString *FindFile(NSString *dir, NSString *name) {
    if (!dir.length) return nil;
    for (NSString *leaf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL])
        if ([leaf caseInsensitiveCompare:name] == NSOrderedSame) return [dir stringByAppendingPathComponent:leaf];
    return nil;
}

static BOOL ParseDouble(NSString *s, double *out) { return s && ParseNumber(s, out); }

@implementation FNVPresetDifference
- (instancetype)initWithKey:(NSString *)k have:(NSString *)h want:(NSString *)w {
    self = [super init];
    if (!self) return self;
    _key = [k copy]; _have = [h copy]; _want = [w copy];
    return self;
}
@end

@interface FNVPresetMatch ()
@property (nonatomic, readwrite) FNVQualityPreset preset, closest;
@property (nonatomic, readwrite) NSArray<FNVPresetDifference *> *differences;
@property (nonatomic, readwrite) NSUInteger compared, missing;
@end
@implementation FNVPresetMatch
- (BOOL)isNearClosest { return _closest != FNVPresetCustom && _differences.count <= kNearLimit; }
@end

// ---- the model ----------------------------------------------------------------------------

@implementation FNVGameGraphics {
    NSString *_prefsPath, *_presetDirectory, *_presetProblem;
    BOOL _available, _presetsAvailable;
    NSDictionary<NSString *, NSString *> *_live, *_launch;          // ident -> value
    NSArray<NSArray<FNVIniEntry *> *> *_presetEntries;              // per preset, limited to PresetIDs
    NSArray<NSDictionary<NSString *, FNVIniEntry *> *> *_presetByID;
    NSMutableSet<NSString *> *_wrote;                               // settings changed from here this session
}
@synthesize prefsPath = _prefsPath, available = _available, presetsAvailable = _presetsAvailable,
            presetProblem = _presetProblem;

+ (NSString *)backupSuffix { return @".before-ios-graphics"; }
+ (NSString *)startedSuffix { return @".ios-started-at-low"; }
- (NSString *)startedPath { return [_prefsPath stringByAppendingString:FNVGameGraphics.startedSuffix]; }
- (BOOL)startedRecorded { return [NSFileManager.defaultManager fileExistsAtPath:self.startedPath]; }
- (NSString *)backupPath { return [_prefsPath stringByAppendingString:FNVGameGraphics.backupSuffix]; }
- (BOOL)backupExists { return ReadIniBytes(self.backupPath) != nil; }
+ (double)shadowDistanceMin { return 1000; }
+ (double)shadowDistanceMax { return 8000; }

- (instancetype)initWithPrefsPath:(NSString *)prefsPath presetDirectory:(NSString *)presetDirectory {
    self = [super init];
    if (!self) return self;
    _prefsPath = [prefsPath copy];
    _presetDirectory = [presetDirectory copy];
    _wrote = [NSMutableSet set];
    [self reload];
    return self;
}

- (void)reload {
    NSString *text = ReadLatin1(_prefsPath);
    _available = text != nil;
    _live = text ? LookupByID(FNVIniParse(text)) : @{};
    [self loadPresets];
}

- (void)loadPresets {
    NSMutableArray *entries = [NSMutableArray array], *byID = [NSMutableArray array];
    NSMutableArray<NSString *> *missing = [NSMutableArray array], *unusable = [NSMutableArray array];
    // What the controls and the grouped rows read out of a preset. Texture detail is not among
    // them: a preset file need not state it, because a preset never applies it.
    NSMutableArray<NSString *> *required = [NSMutableArray arrayWithArray:@[kAniso, kShadowRes, kShadowDist]];
    for (NSInteger g = 0; g < FNV_GROUP_COUNT; g++) [required addObjectsFromArray:GroupIDs((FNVGraphicsGroup)g)];

    for (NSInteger p = 0; p < FNV_PRESET_COUNT; p++) {
        NSString *name = FNVQualityPresetFileName((FNVQualityPreset)p);
        NSString *text = ReadLatin1(FindFile(_presetDirectory, name));
        NSMutableArray<FNVIniEntry *> *list = [NSMutableArray array];
        NSMutableDictionary<NSString *, FNVIniEntry *> *index = [NSMutableDictionary dictionary];
        BOOL usable = YES;
        for (FNVIniEntry *e in text ? FNVIniParse(text) : @[]) {
            if (![PresetIDs() containsObject:e.ident] || index[e.ident]) continue;
            if (!ValidPresetValue(e)) { usable = NO; break; }
            [list addObject:e]; index[e.ident] = e;
        }
        for (NSString *r in required) if (!index[r]) { usable = NO; break; }
        if (!text) [missing addObject:name]; else if (!usable) [unusable addObject:name];
        [entries addObject:list]; [byID addObject:index];
    }
    _presetEntries = entries; _presetByID = byID;
    _presetsAvailable = !missing.count && !unusable.count;
    if (_presetsAvailable) _presetProblem = nil;
    else if (!_presetDirectory.length) _presetProblem = @"The folder holding the preset files is not known.";
    else if (missing.count)
        _presetProblem = [NSString stringWithFormat:@"%@ not found next to TESV.exe.", [missing componentsJoinedByString:@", "]];
    else
        _presetProblem = [NSString stringWithFormat:@"Missing or invalid graphics values in %@.", [unusable componentsJoinedByString:@", "]];
}

- (void)captureLaunchState {
    [self reload];
    _launch = [_live copy];
    [_wrote removeAllObjects];
}

- (NSDictionary<NSString *, NSString *> *)valuesAtLaunch:(BOOL)atLaunch { return (atLaunch && _launch) ? _launch : _live; }

// ---- reading

- (FNVPresetMatch *)matchAtLaunch:(BOOL)atLaunch {
    FNVPresetMatch *m = [FNVPresetMatch new];
    m.preset = m.closest = FNVPresetCustom; m.differences = @[];
    if (!_presetsAvailable || !_available) return m;
    NSDictionary<NSString *, NSString *> *vals = [self valuesAtLaunch:atLaunch];

    NSArray<FNVPresetDifference *> *best = nil; NSInteger bestPreset = FNVPresetCustom; NSUInteger bestMissing = 0;
    for (NSInteger p = 0; p < FNV_PRESET_COUNT; p++) {
        NSMutableArray<FNVPresetDifference *> *different = [NSMutableArray array], *absent = [NSMutableArray array];
        for (FNVIniEntry *e in _presetEntries[(NSUInteger)p]) {
            NSString *have = vals[e.ident];
            if (have && FNVIniValuesEqual(have, e.value)) continue;
            FNVPresetDifference *d = [[FNVPresetDifference alloc] initWithKey:e.key have:have want:e.value];
            [have ? different : absent addObject:d];
        }
        NSUInteger n = different.count + absent.count;
        if (!best || n < best.count) {                     // strictly fewer: a tie keeps the lower preset
            best = [different arrayByAddingObjectsFromArray:absent]; bestPreset = p; bestMissing = absent.count;
            m.compared = _presetEntries[(NSUInteger)p].count;
        }
    }
    m.closest = (FNVQualityPreset)bestPreset;
    m.differences = best;
    m.missing = bestMissing;
    if (best.count == 0) m.preset = m.closest;
    return m;
}

// "iMaxAnisotropy 4 (Medium: 1)": the setting as the file spells it, what it holds, what the
// preset has. A setting the file lacks says so, because the game then uses a value we cannot see.
static NSString *DifferenceText(FNVPresetDifference *d, FNVQualityPreset closest) {
    NSString *name = FNVQualityPresetName(closest);
    return d.have ? [NSString stringWithFormat:@"%@ %@ (%@: %@)", d.key, d.have, name, d.want]
                  : [NSString stringWithFormat:@"%@ not in your file (%@: %@)", d.key, name, d.want];
}

- (NSString *)presetStatusText {
    return [self presetStatusTextShowingPending:YES];
}

- (NSString *)presetStatusTextShowingPending:(BOOL)showPending {
    FNVPresetMatch *now = [self matchAtLaunch:NO];
    NSMutableString *n = [NSMutableString string];
    NSString *closest = FNVQualityPresetName(now.closest);
    if (now.preset != FNVPresetCustom) {
        // Said every time, because the preset names a texture detail in its own file (Low: half,
        // the others: full) and this one deliberately never applies it: without the sentence a
        // player comparing the screen with low.ini would find "the Low preset" with another value.
        [n appendFormat:@"Your SkyrimPrefs.ini holds the %@ preset (%@). Texture detail is not part of a preset; it is set under Detail.",
            closest, FNVQualityPresetFileName(now.preset)];
    } else if (now.isNearClosest) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (FNVPresetDifference *d in now.differences) {
            if (parts.count == 4) break;
            [parts addObject:DifferenceText(d, now.closest)];
        }
        [n appendFormat:@"Custom: none of the presets, but close to %@. It differs in %@%@.", closest,
            [parts componentsJoinedByString:@"; "],
            now.differences.count > parts.count
                ? [NSString stringWithFormat:@", and %lu more", (unsigned long)(now.differences.count - parts.count)] : @""];
        [n appendFormat:@" Choosing %@ changes only %@.", closest, now.differences.count == 1 ? @"that" : @"those"];
    } else {
        [n appendFormat:@"Custom: not one of the four presets. The nearest, %@, still differs or is missing in %lu of its %lu settings.",
            closest, (unsigned long)now.differences.count, (unsigned long)now.compared];
        if (now.missing)
            [n appendFormat:@" %lu of those are not in your file at all, so the game uses its own built-in values for them.", (unsigned long)now.missing];
        [n appendFormat:@" Choosing a preset sets all %lu of its settings.", (unsigned long)now.compared];
    }
    // Only what a preset is made of: a change to texture detail alone is waiting for a restart
    // too, but the preset is the same one, and "It is running with Low settings now" under a row
    // that says Low would read as a mistake. The texture row says its own.
    if (showPending && [self presetChangedSinceLaunch]) {
        FNVPresetMatch *run = [self matchAtLaunch:YES];
        [n appendFormat:@"\nRestart the game to apply. It is running with %@ now.",
            run.preset == FNVPresetCustom ? @"Custom settings" : [FNVQualityPresetName(run.preset) stringByAppendingString:@" settings"]];
    }
    return n;
}

- (NSUInteger)changesForPreset:(FNVQualityPreset)preset {
    if (!_presetsAvailable || preset < FNVPresetLow || preset > FNVPresetVeryHigh) return 0;
    NSUInteger changes = 0;
    for (FNVIniEntry *e in _presetEntries[(NSUInteger)preset])
        if (!FNVIniValuesEqual(_live[e.ident], e.value)) changes++;
    return changes;
}

- (double)valueOfKnob:(FNVGraphicsKnob)k atLaunch:(BOOL)atLaunch {
    double v = NAN;
    if (!ParseDouble([self valuesAtLaunch:atLaunch][KnobIDs(k)[0]], &v)) return NAN;
    if (k == FNVKnobAnisotropy && v < 1) v = 1;           // 0 and 1 both mean off; the presets say 1
    return v;
}

- (FNVQualityPreset)presetOfGroup:(FNVGraphicsGroup)g atLaunch:(BOOL)atLaunch {
    if (!_presetsAvailable || !_available) return FNVPresetCustom;
    NSDictionary<NSString *, NSString *> *vals = [self valuesAtLaunch:atLaunch];
    for (NSInteger p = 0; p < FNV_PRESET_COUNT; p++) {
        BOOL all = YES;
        for (NSString *ident in GroupIDs(g)) {
            FNVIniEntry *e = _presetByID[(NSUInteger)p][ident];
            if (!e || !vals[ident] || !FNVIniValuesEqual(vals[ident], e.value)) { all = NO; break; }
        }
        if (all) return (FNVQualityPreset)p;
    }
    return FNVPresetCustom;
}

// ---- pending

// A setting counts as waiting for a restart only if this session wrote it and it still differs
// from what the game started with. A key the game appended to the file by itself (it writes the
// defaults of settings the file lacks) is not a change we made.
- (BOOL)anyChangedSinceLaunch:(NSArray<NSString *> *)idents {
    if (!_launch) return NO;
    for (NSString *ident in idents)
        if ([_wrote containsObject:ident] && !FNVIniValuesEqual(_live[ident], _launch[ident])) return YES;
    return NO;
}
- (BOOL)knobChangedSinceLaunch:(FNVGraphicsKnob)k { return [self anyChangedSinceLaunch:KnobIDs(k)]; }
- (BOOL)groupChangedSinceLaunch:(FNVGraphicsGroup)g { return [self anyChangedSinceLaunch:GroupIDs(g)]; }
- (BOOL)changedSinceLaunch { return [self anyChangedSinceLaunch:_wrote.allObjects]; }
- (BOOL)presetChangedSinceLaunch {
    NSMutableArray<NSString *> *idents = [NSMutableArray array];
    for (NSArray<FNVIniEntry *> *list in _presetEntries)
        for (FNVIniEntry *e in list) [idents addObject:e.ident];
    return [self anyChangedSinceLaunch:idents];
}

// ---- writing

- (BOOL)merge:(NSArray<FNVIniEntry *> *)edits what:(NSString *)what {
    FNVIniWrite r = FNVIniMergeFile(_prefsPath, edits, FNVGameGraphics.backupSuffix);
    [self reload];                                    // the screen shows the file, not what we meant to write
    if (r == FNVIniWriteChanged) for (FNVIniEntry *e in edits) [_wrote addObject:e.ident];
    fprintf(stderr, "[settings] graphics: %s -> %s\n", what.UTF8String,
            r == FNVIniWriteChanged ? "written" : (r == FNVIniWriteUnchanged ? "already so" : "FAILED to write or verify"));
    [NSNotificationCenter.defaultCenter postNotificationName:FNVGameGraphicsDidChangeNotification object:self];
    return r != FNVIniWriteFailed;
}

// The preset's settings and the shadow-resolution trio, which is what a preset writes. Texture
// detail is not in _presetEntries (PresetIDs), so it is not here, and nothing below has to
// remember to skip it.
- (NSArray<FNVIniEntry *> *)editsForPreset:(FNVQualityPreset)preset {
    NSMutableArray<FNVIniEntry *> *edits = [_presetEntries[(NSUInteger)preset] mutableCopy];
    double res;
    if (ParseDouble(_presetByID[(NSUInteger)preset][kShadowRes].value, &res))
        [edits addObjectsFromArray:ShadowResolutionEdits((NSInteger)res)];     // the three keys move together
    return edits;
}

- (BOOL)applyPreset:(FNVQualityPreset)preset {
    if (!_presetsAvailable || !_available || preset < FNVPresetLow || preset > FNVPresetVeryHigh) return NO;
    return [self merge:[self editsForPreset:preset]
                  what:[NSString stringWithFormat:@"preset %@", FNVQualityPresetName(preset)]];
}

+ (NSInteger)defaultTextureSkip { return 1; }

// The record, written after the file: if the process dies between the two, the next launch finds
// the backup the merge made and records the choice then, with the file as it was left, which is Low.
- (void)recordStarted {
    NSString *text = @"Written by the app the first time it gave SkyrimPrefs.ini its starting graphics: the Low preset, "
                      "and texture detail Half. While this file is here that is not done again. Delete it, and "
                      "SkyrimPrefs.ini.before-ios-graphics, to have it done again.\n";
    if (![text writeToFile:self.startedPath atomically:YES encoding:NSUTF8StringEncoding error:NULL])
        fprintf(stderr, "[settings] graphics: could not write %s; it will be written at the next launch\n", self.startedPath.UTF8String);
}

// The one place that writes texture detail without the player asking. Low and the default agree
// (low.ini says 1), so for a fresh install this is "Low" with nothing left over to disagree about.
// Merged in one go so the backup is the file as the player had it and the write is atomic.
//
// A failed write records nothing and is tried again at the next launch, as is a launch with no
// usable presets next to the game. A hand-set texture detail on a file with no record and no
// backup is replaced by Half, like everything else here: that file has never been changed from
// the screen, the shipped value (Full) is not a choice, and the copy taken first holds whatever
// was there.
- (FNVStartingOutcome)applyStartingSettingsOnce {
    if (!_available) return FNVStartingNotPossible;
    if (self.startedRecorded) return FNVStartingAlreadyDone;
    if (self.backupExists) { [self recordStarted]; return FNVStartingChoiceExists; }
    if (!_presetsAvailable) return FNVStartingNotPossible;
    NSMutableArray<FNVIniEntry *> *edits = [[self editsForPreset:FNVPresetLow] mutableCopy];
    [edits addObject:[FNVIniEntry section:@"Display" key:@"iTexMipMapSkip"
                                    value:[NSString stringWithFormat:@"%ld", (long)FNVGameGraphics.defaultTextureSkip]]];
    if (![self merge:edits what:@"starting settings: the Low preset, texture detail Half"])
        return FNVStartingNotPossible;
    [self recordStarted];
    return FNVStartingApplied;
}

- (BOOL)setGroup:(FNVGraphicsGroup)g toPreset:(FNVQualityPreset)preset {
    if (!_presetsAvailable || !_available || preset < FNVPresetLow || preset > FNVPresetVeryHigh) return NO;
    NSMutableArray<FNVIniEntry *> *edits = [NSMutableArray array];
    for (NSString *ident in GroupIDs(g)) [edits addObject:_presetByID[(NSUInteger)preset][ident]];
    return [self merge:edits what:[NSString stringWithFormat:@"%@ -> %@", FNVGraphicsGroupName(g), FNVQualityPresetName(preset)]];
}

- (BOOL)setKnob:(FNVGraphicsKnob)k value:(double)v {
    if (!_available || !isfinite(v)) return NO;
    if (k != FNVKnobShadowDistance && (v < 0 || v > 4096 || trunc(v) != v)) return NO;
    NSArray<FNVIniEntry *> *edits = nil; NSString *what = nil;
    switch (k) {
    case FNVKnobTextureSkip: {
        long n = lround(v);
        if (n < 0 || n > 2) return NO;
        edits = @[[FNVIniEntry section:@"Display" key:@"iTexMipMapSkip" value:[NSString stringWithFormat:@"%ld", n]]];
        what = [NSString stringWithFormat:@"iTexMipMapSkip %ld", n];
        break;
    }
    case FNVKnobAnisotropy: {
        long n = lround(v);
        if (n != 0 && n != 1 && n != 2 && n != 4 && n != 8 && n != 16) return NO;
        if (n == 0) n = 1;
        edits = @[[FNVIniEntry section:@"Display" key:@"iMaxAnisotropy" value:[NSString stringWithFormat:@"%ld", n]]];
        what = [NSString stringWithFormat:@"iMaxAnisotropy %ld", n];
        break;
    }
    case FNVKnobShadowResolution: {
        long n = lround(v);
        if (n != 512 && n != 1024 && n != 2048 && n != 4096) return NO;
        edits = ShadowResolutionEdits(n);
        what = [NSString stringWithFormat:@"shadow resolution %ld", n];
        break;
    }
    case FNVKnobShadowDistance: {
        double d = fmin(fmax(v, FNVGameGraphics.shadowDistanceMin), FNVGameGraphics.shadowDistanceMax);
        edits = @[[FNVIniEntry section:@"Display" key:@"fShadowDistance" value:[NSString stringWithFormat:@"%.4f", d]]];
        what = [NSString stringWithFormat:@"fShadowDistance %.0f", d];
        break;
    }
    }
    return edits ? [self merge:edits what:what] : NO;
}

// ---- reporting

// Which settings, not only how many: "1 of 39 differing" says a file is nearly a preset and not
// what to look at, and the log is what survives to be read after the screen is gone.
static NSString *DifferencesForLog(FNVPresetMatch *m) {
    if (!m.differences.count) return @"";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (FNVPresetDifference *d in m.differences) {
        if (parts.count == 6) break;
        [parts addObject:DifferenceText(d, m.closest)];
    }
    return [NSString stringWithFormat:@" (%@%@)", [parts componentsJoinedByString:@"; "],
            m.differences.count > parts.count
                ? [NSString stringWithFormat:@"; and %lu more", (unsigned long)(m.differences.count - parts.count)] : @""];
}

- (NSString *)summaryAtLaunch:(BOOL)atLaunch {
    if (!_available) return @"no SkyrimPrefs.ini";
    NSDictionary<NSString *, NSString *> *vals = [self valuesAtLaunch:atLaunch];
    NSString *which;
    if (!_presetsAvailable) {
        which = [NSString stringWithFormat:@"presets unavailable (%@)", _presetProblem];
    } else {
        FNVPresetMatch *m = [self matchAtLaunch:atLaunch];
        which = m.preset != FNVPresetCustom
            ? [NSString stringWithFormat:@"preset %@", FNVQualityPresetName(m.preset)]
            : [NSString stringWithFormat:@"custom, closest %@ with %lu of %lu settings differing or missing%@",
               FNVQualityPresetName(m.closest), (unsigned long)m.differences.count, (unsigned long)m.compared,
               DifferencesForLog(m)];
    }
    return [NSString stringWithFormat:@"%@; iTexMipMapSkip=%@ iMaxAnisotropy=%@ iShadowMapResolution=%@ fShadowDistance=%@",
            which, vals[kSkip] ?: @"-", vals[kAniso] ?: @"-", vals[kShadowRes] ?: @"-", vals[kShadowDist] ?: @"-"];
}
@end
