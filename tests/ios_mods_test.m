#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import "FNVModArchive.h"
#import "FNVFomodParser.h"
#import "FNVModManager.h"
#import "FNVNexusAPI.h"
#import "FNVModOrganizerViewController.h"
#import "FNVFomodWizardViewController.h"
#include "mod_vfs.h"
#include "shims.h"

// Minimal shim harness so shims_files.c executes directly against real mod_vfs.c in-process.
uint8_t *MEM;
_Thread_local uint32_t host_last_error;
extern const ShimTable file_shims;
static void *g_objs[64];
static int g_types[64];
uint32_t handle_new(int type, void *object) {
    for (int i = 1; i < 64; i++) {
        if (!g_objs[i]) { g_objs[i] = object; g_types[i] = type; return (uint32_t)i; }
    }
    abort();
}
void *handle_get(uint32_t h, int type) { return (h > 0 && h < 64 && g_types[h] == type) ? g_objs[h] : NULL; }
int handle_type(uint32_t h) { return (h > 0 && h < 64) ? g_types[h] : 0; }
void file_close_obj(void *obj);
void handle_close(uint32_t h) {
    if (h > 0 && h < 64 && g_objs[h]) {
        if (g_types[h] == H_FILE) file_close_obj(g_objs[h]);
        g_objs[h] = NULL; g_types[h] = 0;
    }
}

static uint32_t CallShim(const char *name, const uint32_t *args, int count) {
    CPU c = {0};
    SETREG(&c, R_ESP, 0x1000);
    P32(0x1000, 0xabc);
    for (int i = 0; i < count; i++) P32(0x1004 + 4 * i, args[i]);
    for (size_t i = 0; i < file_shims.count; i++) {
        if (strcmp(file_shims.list[i].name, name) == 0) {
            file_shims.list[i].fn(&c);
            return REG(&c, R_EAX);
        }
    }
    abort();
}

static uint32_t GuestStr(const char *s) {
    static uint32_t at = 0x10000;
    uint32_t p = at;
    strcpy((char *)MEM + p, s);
    at += (uint32_t)strlen(s) + 1;
    return p;
}

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL %s:%d  ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void WaitRunLoopUntil(BOOL (^pred)(void), NSTimeInterval timeout) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!pred() && [NSDate.date compare:deadline] == NSOrderedAscending) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
}

static void TestNexusNXMParsing(void) {
    FNVNexusNXMLink *freeLink = [FNVNexusAPI parseNXMURL:[NSURL URLWithString:@"nxm://skyrim/mods/19/files/1000246046?key=abcDEF_1&expires=1799999999&user_id=42"]];
    CHECK(freeLink != nil && [freeLink.gameDomain isEqualToString:@"skyrim"] &&
          freeLink.modID == 19 && freeLink.fileID == 1000246046 &&
          [freeLink.key isEqualToString:@"abcDEF_1"] && [freeLink.expires isEqualToString:@"1799999999"],
          "NXM free link parse failed");

    FNVNexusNXMLink *premLink = [FNVNexusAPI parseNXMURL:[NSURL URLWithString:@"nxm://skyrimspecialedition/mods/266/files/500"]];
    CHECK(premLink != nil && [premLink.gameDomain isEqualToString:@"skyrimspecialedition"] &&
          premLink.modID == 266 && premLink.fileID == 500 && premLink.key == nil,
          "NXM SSE link parse failed");

    CHECK([FNVNexusAPI parseNXMURL:[NSURL URLWithString:@"https://nexusmods.com/skyrim/mods/19"]] == nil,
          "HTTPS URL falsely parsed as nxm://");
    CHECK([FNVNexusAPI parseNXMURL:[NSURL URLWithString:@"nxm://skyrim..evil/mods/1/files/2"]] == nil,
          "Malformed gameDomain with '..' must be rejected");
    CHECK([FNVNexusAPI parseNXMURL:[NSURL URLWithString:@"nxm://sky-rim/mods/1/files/2"]] == nil,
          "Malformed gameDomain with '-' must be rejected");
}

static void TestArchiveAndSecurity(NSString *fixtureDir) {
    // Evil zip with '../evil.txt' must fail safely and NOT write outside dest
    NSURL *evilZip = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"evil_traversal.zip"]];
    NSURL *evilDest = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"evil_out"] isDirectory:YES];
    NSError *err = nil;
    BOOL ok = [FNVModArchive extractArchiveAtURL:evilZip toDirectory:evilDest pathMapper:nil progress:nil error:&err];
    CHECK(!ok && err != nil, "Archive path traversal '../evil.txt' was not rejected");
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:[fixtureDir stringByAppendingPathComponent:@"evil.txt"]],
          "Traversal wrote outside dest");

    NSURL *badCRC = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"corrupt_crc.zip"]];
    err = nil;
    CHECK(![FNVModArchive readEntryNamed:@"Notes.txt" fromArchiveAtURL:badCRC maxBytes:128 error:&err] && err,
          "CRC mismatch should fail metadata reads");
    err = nil;
    CHECK(![FNVModArchive extractArchiveAtURL:badCRC toDirectory:evilDest pathMapper:nil progress:nil error:&err] && err,
          "CRC mismatch should fail extraction");
    err = nil;
    // Smart prefix detection on Wrapper/Data/...
    NSURL *wrapZip = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_wrapped.zip"]];
    NSArray<FNVModArchiveEntry *> *entries = [FNVModArchive listEntriesAtURL:wrapZip error:&err];
    CHECK(entries.count >= 2, "wrapped zip entries missing (%s)", err.localizedDescription.UTF8String);
    NSString *prefix = [FNVModArchive detectSmartRootPrefixForEntries:entries];
    CHECK([prefix isEqualToString:@"CoolMod v1.0/Data/"], "smart prefix got '%s'", prefix.UTF8String);
}

static void TestFomodParserAndResolution(NSString *fixtureDir) {
    NSURL *fomodZip = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_fomod.zip"]];
    NSError *err = nil;
    NSArray<FNVModArchiveEntry *> *entries = [FNVModArchive listEntriesAtURL:fomodZip error:&err];
    CHECK(entries != nil, "fomod listEntries failed: %s", err.localizedDescription.UTF8String);

    NSString *rootPrefix = nil;
    NSString *cfgPath = [FNVFomodConfig findModuleConfigEntryInEntries:entries outRootPrefix:&rootPrefix];
    CHECK([cfgPath isEqualToString:@"fomod/ModuleConfig.xml"] && [rootPrefix isEqualToString:@""],
          "findModuleConfigEntry got '%s' prefix '%s'", cfgPath.UTF8String, rootPrefix.UTF8String);

    NSData *xml = [FNVModArchive readEntryNamed:cfgPath fromArchiveAtURL:fomodZip maxBytes:(1024 * 1024) error:&err];
    CHECK(xml.length > 0, "read ModuleConfig.xml failed");
    FNVFomodConfig *cfg = [FNVFomodConfig parseModuleConfigXML:xml rootPrefix:rootPrefix error:&err];
    CHECK(cfg != nil && [cfg.moduleName isEqualToString:@"Nordic UI"] && cfg.steps.count == 2,
          "parsed FOMOD config wrong (cfg=%p steps=%lu)", cfg, (unsigned long)cfg.steps.count);

    // Step 0, option 1 ("Dark Gold") sets flag "Theme"="Dark"; Step 1 becomes visible when Theme=="Dark"
    FNVFomodPlugin *darkOpt = cfg.steps[0].groups[0].plugins[1];
    NSDictionary *flags = darkOpt.conditionFlags;
    CHECK([cfg visibleStepsForFlags:flags].count == 2, "visible step gating failed");
    CHECK([cfg visibleStepsForFlags:@{}].count == 1, "conditional step should be hidden when flag unset");

    NSDictionary<NSString *, NSString *> *pathMap =
        [cfg resolveArchivePathMapForSelectedPlugins:@[darkOpt, cfg.steps[1].groups[0].plugins[0]] entries:entries];
    CHECK([pathMap[@"00 core/nordic.esp"] isEqualToString:@"Nordic.esp"], "core esp map got '%s'",
          [pathMap[@"00 core/nordic.esp"] UTF8String]);
    CHECK([pathMap[@"02 dark/textures/ui.dds"] isEqualToString:@"textures/ui.dds"], "dark option map got '%s'",
          [pathMap[@"02 dark/textures/ui.dds"] UTF8String]);
    CHECK([pathMap[@"03 patch/textures/bonus.dds"] isEqualToString:@"textures/bonus.dds"], "conditional pattern failed");
    CHECK(pathMap[@"01 light/textures/ui.dds"] == nil, "unselected option leaked into pathMap");
    CHECK(pathMap[@"00 core/textures/ui.dds"] == nil, "lower priority core file displaced the chosen option");
    NSURL *out = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"fomod_out"] isDirectory:YES];
    CHECK([FNVModArchive extractArchiveAtURL:fomodZip toDirectory:out pathMapper:^NSString *(NSString *path) {
        return pathMap[path.lowercaseString];
    } progress:nil error:&err], "FOMOD extraction failed");
    NSString *ui = [NSString stringWithContentsOfURL:[out URLByAppendingPathComponent:@"textures/ui.dds"]
                                            encoding:NSUTF8StringEncoding error:&err];
    CHECK([ui isEqualToString:@"DARK"], "archive order overrode FOMOD priority");

    darkOpt.files.firstObject.source = @"../invalid";
    CHECK(![cfg resolveArchivePathMapForSelectedPlugins:@[darkOpt] entries:entries].count,
          "unsafe source was interpreted as the archive root");
}

static void TestModManagerConflictsLoadOrderAndVFS(NSString *fixtureDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"game_root"] isDirectory:YES];
    NSURL *dataDir = [root URLByAppendingPathComponent:@"Data" isDirectory:YES];
    [fm createDirectoryAtURL:[dataDir URLByAppendingPathComponent:@"Textures" isDirectory:YES] withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"VANILLA_TEX" writeToURL:[dataDir URLByAppendingPathComponent:@"Textures/shared.dds"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [@"VANILLA_ONLY" writeToURL:[dataDir URLByAppendingPathComponent:@"vanilla_only.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    NSString *skyrimIni = [root.path stringByAppendingPathComponent:@"UserDocuments/My Games/Skyrim/Skyrim.ini"];
    [fm createDirectoryAtPath:skyrimIni.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"[General]\nsLanguage=ENGLISH\n" writeToFile:skyrimIni atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    // Copy fixtures for vanilla ESM + mod plugins
    [fm copyItemAtPath:[fixtureDir stringByAppendingPathComponent:@"Skyrim.esm"]
                toPath:[dataDir.path stringByAppendingPathComponent:@"Skyrim.esm"] error:NULL];
    [fm copyItemAtPath:[fixtureDir stringByAppendingPathComponent:@"Update.esm"]
                toPath:[dataDir.path stringByAppendingPathComponent:@"Update.esm"] error:NULL];

    FNVModManager *mgr = [[FNVModManager alloc] initWithGameRoot:root];
    CHECK(mgr.mods.count == 0 && mgr.plugins.count == 2, "initial vanilla plugin scan count=%lu", (unsigned long)mgr.plugins.count);

    // Install Mod A (Priority 1, contains ModA.esp + shared.dds + ModA_only.txt)
    __block FNVModEntry *modA = nil;
    __block BOOL doneA = NO;
    [mgr installArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_a.zip"]]
               suggestedName:@"Mod A"
                  nexusModID:101
                 nexusFileID:1
                     version:@"1.2"
                  pathMapper:nil
                    progress:nil
                  completion:^(FNVModEntry *mod, NSError *err) {
        (void)err;
        modA = mod;
        doneA = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return doneA; }, 10.0);
    CHECK(modA != nil && mgr.mods.count == 1 && modA.plugins.count == 1 && !modA.seCompatibilityWarning,
          "Mod A install failed (warn=%s)", modA.seCompatibilityWarning.UTF8String);

    // Install Mod B (Priority 2, contains ModB.esp depending on ModA.esp + overwrites shared.dds)
    __block FNVModEntry *modB = nil;
    __block BOOL doneB = NO;
    [mgr installArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_b.zip"]]
               suggestedName:@"Mod B"
                  nexusModID:202
                 nexusFileID:2
                     version:@"2.0"
                  pathMapper:nil
                    progress:nil
                  completion:^(FNVModEntry *mod, NSError *err) {
        (void)err;
        modB = mod;
        doneB = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return doneB; }, 10.0);
    CHECK(modB != nil && mgr.mods.count == 2, "Mod B install failed");

    // Verify conflicts: Mod B (index 1, higher priority) overwrites Mod A (index 0) on Textures/shared.dds
    CHECK(mgr.mods[1].overwritesCount == 1 && mgr.mods[0].overwrittenByCount == 1,
          "conflict summary wrong: A=(+%lu,-%lu) B=(+%lu,-%lu)",
          (unsigned long)mgr.mods[0].overwritesCount, (unsigned long)mgr.mods[0].overwrittenByCount,
          (unsigned long)mgr.mods[1].overwritesCount, (unsigned long)mgr.mods[1].overwrittenByCount);

    // Install SSE Mod C -> must emit SE warning + SKSE warning
    __block FNVModEntry *modSE = nil;
    __block BOOL doneSE = NO;
    [mgr installArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_se_skse.zip"]]
               suggestedName:@"SE + SKSE Mod"
                  nexusModID:0
                 nexusFileID:0
                     version:@"1.0"
                  pathMapper:nil
                    progress:nil
                  completion:^(FNVModEntry *mod, NSError *err) {
        (void)err;
        modSE = mod;
        doneSE = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return doneSE; }, 10.0);
    CHECK(modSE != nil && modSE.hasSKSEDll && [modSE.seCompatibilityWarning containsString:@"Special Edition"],
          "SE/SKSE warnings not detected: '%s'", modSE.seCompatibilityWarning.UTF8String);

    // Remove SE mod so only clean LE mods remain
    CHECK([mgr uninstallModAtIndex:2 error:NULL], "uninstall SE mod failed");

    // Swap ModB before ModA in plugin load order to verify missing/late master warning, then autoSortPlugins!
    NSUInteger idxA = [mgr.plugins indexOfObjectPassingTest:^BOOL(FNVPluginEntry *p, NSUInteger i, BOOL *s) { (void)i; (void)s; return [p.filename isEqualToString:@"ModA.esp"]; }];
    NSUInteger idxB = [mgr.plugins indexOfObjectPassingTest:^BOOL(FNVPluginEntry *p, NSUInteger i, BOOL *s) { (void)i; (void)s; return [p.filename isEqualToString:@"ModB.esp"]; }];
    CHECK(idxA != NSNotFound && idxB != NSNotFound, "ModA.esp / ModB.esp not in load order");
    if (idxB > idxA) [mgr movePluginFromIndex:idxB toIndex:idxA];
    idxB = [mgr.plugins indexOfObjectPassingTest:^BOOL(FNVPluginEntry *p, NSUInteger i, BOOL *s) { (void)i; (void)s; return [p.filename isEqualToString:@"ModB.esp"]; }];
    CHECK([mgr.plugins[idxB].missingMasters containsObject:@"ModA.esp"], "late master ModA.esp was not flagged on ModB.esp");

    [mgr autoSortPlugins];
    idxA = [mgr.plugins indexOfObjectPassingTest:^BOOL(FNVPluginEntry *p, NSUInteger i, BOOL *s) { (void)i; (void)s; return [p.filename isEqualToString:@"ModA.esp"]; }];
    idxB = [mgr.plugins indexOfObjectPassingTest:^BOOL(FNVPluginEntry *p, NSUInteger i, BOOL *s) { (void)i; (void)s; return [p.filename isEqualToString:@"ModB.esp"]; }];
    CHECK(idxA < idxB && mgr.plugins[idxB].missingMasters.count == 0, "autoSortPlugins did not place ModA.esp before ModB.esp");

    // Check plugins.txt & Skyrim.ini
    NSString *pluginsTxt = [NSString stringWithContentsOfFile:[root.path stringByAppendingPathComponent:@"UserDocuments/LocalAppData/Skyrim/plugins.txt"]
                                                     encoding:NSISOLatin1StringEncoding error:NULL];
    CHECK([pluginsTxt containsString:@"ModA.esp\nModB.esp\n"], "plugins.txt content wrong:\n%s", pluginsTxt.UTF8String);
    NSString *iniOut = [NSString stringWithContentsOfFile:skyrimIni encoding:NSUTF8StringEncoding error:NULL];
    CHECK([iniOut containsString:@"bInvalidateOlderFiles=1"], "Skyrim.ini missing bInvalidateOlderFiles=1:\n%s", iniOut.UTF8String);

    // Apply to real C VFS and test through Win32 shims (CreateFileA, ReadFile, FindFirstFileA, GetFileAttributesExA)
    setenv("SKYRIM_ROOT", root.fileSystemRepresentation, 1);
    setenv("FNV_ROOT", root.fileSystemRepresentation, 1);
    MEM = calloc(1, 1 << 20);
    [mgr applyToVFS];
    CHECK(mod_vfs_is_active(), "mod_vfs should be active");

    // 1. Overridden file: Data\Textures\shared.dds must read "MOD_B_TEX"
    uint32_t openArgs[] = {GuestStr("Data\\Textures\\shared.dds"), 0x80000000u, 0, 0, 3, 0, 0};
    uint32_t fh = CallShim("CreateFileA", openArgs, 7);
    CHECK(fh != 0xFFFFFFFFu, "CreateFileA VFS overridden file failed");
    if (fh != 0xFFFFFFFFu) {
        uint32_t readArgs[] = {fh, 0x30000, 64, 0x31000, 0};
        CHECK(CallShim("ReadFile", readArgs, 5) && G32(0x31000) == 9 && memcmp(MEM + 0x30000, "MOD_B_TEX", 9) == 0,
              "VFS did not serve Mod B texture override");
        handle_close(fh);
    }

    // 2. Vanilla file stays intact on disk & readable via VFS
    uint32_t vanArgs[] = {GuestStr("Data\\vanilla_only.txt"), 0x80000000u, 0, 0, 3, 0, 0};
    fh = CallShim("CreateFileA", vanArgs, 7);
    CHECK(fh != 0xFFFFFFFFu, "VFS fallback to vanilla_only.txt failed");
    if (fh != 0xFFFFFFFFu) {
        uint32_t readArgs[] = {fh, 0x30200, 64, 0x31200, 0};
        CHECK(CallShim("ReadFile", readArgs, 5) && memcmp(MEM + 0x30200, "VANILLA_ONLY", 12) == 0, "vanilla content wrong");
        handle_close(fh);
    }
    NSString *vanillaTexOnDisk = [NSString stringWithContentsOfURL:[dataDir URLByAppendingPathComponent:@"Textures/shared.dds"]
                                                          encoding:NSUTF8StringEncoding error:NULL];
    CHECK([vanillaTexOnDisk isEqualToString:@"VANILLA_TEX"], "VFS modified vanilla file on disk!");

    // 3. Synthetic mtime order: ModA.esp < ModB.esp via GetFileAttributesExA
    uint32_t attrA[] = {GuestStr("Data\\ModA.esp"), 0, 0x40000};
    uint32_t attrB[] = {GuestStr("Data\\ModB.esp"), 0, 0x40100};
    CHECK(CallShim("GetFileAttributesExA", attrA, 3) && CallShim("GetFileAttributesExA", attrB, 3),
          "GetFileAttributesExA failed for virtual plugins");
    uint64_t mtimeA = 0, mtimeB = 0;
    memcpy(&mtimeA, MEM + 0x40000 + 20, 8);
    memcpy(&mtimeB, MEM + 0x40100 + 20, 8);
    CHECK(mtimeA > 0 && mtimeB > mtimeA, "plugin synthetic mtime order wrong: A=%llu B=%llu", mtimeA, mtimeB);

    // 4. FindFirstFileA("Data\\*.esp") finds both virtual ModA.esp and ModB.esp without duplicating
    NSMutableSet<NSString *> *foundESPs = [NSMutableSet set];
    uint32_t ffArgs[] = {GuestStr("Data\\*.esp"), 0x41000};
    uint32_t findH = CallShim("FindFirstFileA", ffArgs, 2);
    CHECK(findH != 0xFFFFFFFFu, "FindFirstFileA Data\\*.esp failed");
    if (findH != 0xFFFFFFFFu) {
        do {
            [foundESPs addObject:[NSString stringWithUTF8String:(const char *)(MEM + 0x41000 + 44)]];
            uint32_t fnArgs[] = {findH, 0x41000};
            if (!CallShim("FindNextFileA", fnArgs, 2)) break;
        } while (YES);
        uint32_t fcArgs[] = {findH};
        CallShim("FindClose", fcArgs, 1);
    }
    CHECK([foundESPs containsObject:@"ModA.esp"] && [foundESPs containsObject:@"ModB.esp"] && foundESPs.count == 2,
          "FindFirstFileA virtual .esp list wrong: count=%lu", (unsigned long)foundESPs.count);

    // Swap Mod priority (Mod A over Mod B) -> re-apply VFS -> Mod A wins!
    [mgr moveModFromIndex:0 toIndex:1];
    [mgr applyToVFS];
    fh = CallShim("CreateFileA", openArgs, 7);
    if (fh != 0xFFFFFFFFu) {
        uint32_t readArgs[] = {fh, 0x30400, 64, 0x31400, 0};
        CHECK(CallShim("ReadFile", readArgs, 5) && memcmp(MEM + 0x30400, "MOD_A_TEX", 9) == 0,
              "moving Mod A above Mod B did not change VFS winner");
        handle_close(fh);
    }

    mod_vfs_reset();
    free(MEM);

    // Verify FNVModOrganizerViewController lays out cleanly on both iPad and iPhone landscape across all 3 tabs
    FNVModOrganizerViewController *moVC = [[FNVModOrganizerViewController alloc] initWithGameRoot:root];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:moVC];
    [nav loadViewIfNeeded];
    [moVC loadViewIfNeeded];
    for (NSNumber *w in @[@1024, @852]) {
        CGFloat width = w.doubleValue;
        CGFloat height = (width > 900) ? 768.0 : 393.0;
        nav.view.frame = CGRectMake(0, 0, width, height);
        [nav.view layoutIfNeeded];
        for (NSInteger tab = 0; tab < 3; tab++) {
            moVC.modeSegment.selectedSegmentIndex = tab;
            [moVC.modeSegment sendActionsForControlEvents:UIControlEventValueChanged];
            [moVC.view setNeedsLayout];
            [moVC.view layoutIfNeeded];
        }
    }
    CHECK(moVC.modeSegment.numberOfSegments == 3, "expected 3 organizer tabs");
    UIColor *selColor = [moVC.modeSegment titleTextAttributesForState:UIControlStateSelected][NSForegroundColorAttributeName];
    CGFloat sr = 0, sg = 0, sb = 0, sa = 0;
    CHECK([selColor getRed:&sr green:&sg blue:&sb alpha:&sa] && sr > 0.7 && sg > 0.5,
          "Selected segment text must be bright gold for contrast on Liquid Glass (r=%.2f g=%.2f)", sr, sg);

    // 5. Verify SKSE 1.7.3 scripts installer (extracts ONLY Scripts/*.pex, places at index 0)
    CHECK(!mgr.hasSKSEScriptsInstalled, "hasSKSEScriptsInstalled should start NO before installing SKSE scripts");
    __block FNVModEntry *skseMod = nil;
    __block NSError *skseErr = nil;
    __block BOOL doneSKSE = NO;
    [mgr installSKSEScriptsFromArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"skse_1_07_03.zip"]]
                                   progress:nil
                                 completion:^(FNVModEntry *mod, NSError *err) {
        skseMod = mod;
        skseErr = err;
        doneSKSE = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return doneSKSE; }, 10.0);
    CHECK(skseMod != nil && skseErr == nil, "SKSE scripts install failed: %s", skseErr.localizedDescription.UTF8String);
    if (skseMod) {
        CHECK([skseMod.name isEqualToString:@"SKSE 1.7.3 Scripts"], "unexpected SKSE mod name: %s", skseMod.name.UTF8String);
        CHECK(skseMod.fileCount == 2, "expected ONLY 2 .pex files extracted (got %lu)", (unsigned long)skseMod.fileCount);
        CHECK(mgr.mods.count > 0 && mgr.mods[0] == skseMod, "SKSE scripts mod should sit at base priority index 0");
        NSURL *skseFolder = [mgr modFolderURLForEntry:skseMod];
        CHECK([NSFileManager.defaultManager fileExistsAtPath:[skseFolder.path stringByAppendingPathComponent:@"Scripts/SKSE.pex"]],
              "Scripts/SKSE.pex missing after SKSE install");
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:[skseFolder.path stringByAppendingPathComponent:@"skse_loader.exe"]],
              "skse_loader.exe should NOT be extracted into mod folder");
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:[skseFolder.path stringByAppendingPathComponent:@"Scripts/Source/SKSE.psc"]],
              ".psc source should NOT be extracted into mod folder");
    }
    CHECK(mgr.hasSKSEScriptsInstalled, "hasSKSEScriptsInstalled should be YES after install");

    // 6. Verify native SKSE DLL whitelist (supported DLLs emit no warning; unknown DLLs still warn)
    __block FNVModEntry *natMod = nil;
    __block BOOL doneNat = NO;
    [mgr installArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_native_dll.zip"]]
               suggestedName:@"Native DLL Bundle"
                  nexusModID:0
                 nexusFileID:0
                     version:@"1.0"
                  pathMapper:nil
                    progress:nil
                  completion:^(FNVModEntry *mod, NSError *err) {
        (void)err;
        natMod = mod;
        doneNat = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return doneNat; }, 10.0);
    CHECK(natMod != nil && !natMod.hasSKSEDll && !natMod.seCompatibilityWarning,
          "whitelisted native SKSE DLLs should not warn (hasDll=%d warn=%s)",
          natMod.hasSKSEDll, natMod.seCompatibilityWarning.UTF8String);

    __block FNVModEntry *unkMod = nil;
    __block BOOL doneUnk = NO;
    [mgr installArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"mod_unknown_dll.zip"]]
               suggestedName:@"Unknown DLL Mod"
                  nexusModID:0
                 nexusFileID:0
                     version:@"1.0"
                  pathMapper:nil
                    progress:nil
                  completion:^(FNVModEntry *mod, NSError *err) {
        (void)err;
        unkMod = mod;
        doneUnk = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return doneUnk; }, 10.0);
    CHECK(unkMod != nil && unkMod.hasSKSEDll && [unkMod.seCompatibilityWarning containsString:@"DLL"],
          "unknown SKSE DLL should emit warning");

    // 7. Verify SKSE Native Plugin Pack installer (places after SKSE scripts, enables FISS.esp)
    CHECK(!mgr.hasLatestSKSEPluginPackInstalled, "hasLatestSKSEPluginPackInstalled should start NO");
    __block FNVModEntry *packMod = nil;
    __block NSError *packErr = nil;
    __block BOOL donePack = NO;
    [mgr installSKSEPluginPackFromArchiveAtURL:[NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"SKSEPluginPack.zip"]]
                                    completion:^(FNVModEntry *mod, NSError *err) {
        packMod = mod;
        packErr = err;
        donePack = YES;
    }];
    WaitRunLoopUntil(^BOOL{ return donePack; }, 10.0);
    CHECK(packMod != nil && packErr == nil, "SKSE Plugin Pack install failed: %s", packErr.localizedDescription.UTF8String);
    CHECK([packMod.version isEqualToString:@"2.0"], "expected SKSEPluginPack v2.0, got %s", packMod.version.UTF8String);
    CHECK(mgr.hasLatestSKSEPluginPackInstalled, "hasLatestSKSEPluginPackInstalled should be YES after install");
    if (packMod) {
        NSURL *pdir = [mgr modFolderURLForEntry:packMod];
        for (NSString *rel in @[@"Scripts/PapyrusUtil.pex", @"Scripts/StorageUtil.pex", @"Scripts/JsonUtil.pex",
                               @"Scripts/MiscUtil.pex", @"Scripts/ActorUtil.pex",
                               @"Scripts/JContainers.pex", @"Scripts/JValue.pex", @"Scripts/JMap.pex",
                               @"Scripts/JArray.pex", @"Scripts/JDB.pex", @"Scripts/JFormDB.pex", @"Scripts/JString.pex"]) {
            CHECK([NSFileManager.defaultManager fileExistsAtPath:[pdir.path stringByAppendingPathComponent:rel]],
                  "missing pack file %s", rel.UTF8String);
        }
    }
    CHECK(mgr.mods.count >= 2 && mgr.mods[1] == packMod, "SKSE Native Plugin Pack should sit right after SKSE 1.7.3 Scripts (index 1)");
    NSUInteger fissIdx = [mgr.plugins indexOfObjectPassingTest:^BOOL(FNVPluginEntry *p, NSUInteger i, BOOL *s) {
        (void)i; (void)s; return [p.filename.lowercaseString isEqualToString:@"fiss.esp"];
    }];
    CHECK(fissIdx != NSNotFound && mgr.plugins[fissIdx].enabled, "FISS.esp should be present and enabled after pack install");
    NSURL *incomplete = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"incomplete.zip"]];
    __block BOOL rejected = NO;
    NSUInteger installed = mgr.mods.count;
    [mgr installSKSEPluginPackFromArchiveAtURL:incomplete completion:^(FNVModEntry *mod, NSError *err) {
        rejected = !mod && err;
    }];
    WaitRunLoopUntil(^BOOL{ return rejected; }, 3.0);
    CHECK(rejected && mgr.mods.count == installed && mgr.hasLatestSKSEPluginPackInstalled,
          "Incomplete replacement changed installed plugin pack");
    rejected = NO;
    [mgr installSKSEScriptsFromArchiveAtURL:incomplete progress:nil completion:^(FNVModEntry *mod, NSError *err) {
        rejected = !mod && err;
    }];
    WaitRunLoopUntil(^BOOL{ return rejected; }, 3.0);
    CHECK(rejected && mgr.mods.count == installed && mgr.hasSKSEScriptsInstalled,
          "Incomplete replacement changed installed scripts");

}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "Usage: ios_mods_test <fixture_dir>\n");
            return 2;
        }
        NSString *fixtureDir = [NSString stringWithUTF8String:argv[1]];
        TestNexusNXMParsing();
        TestArchiveAndSecurity(fixtureDir);
        TestFomodParserAndResolution(fixtureDir);
        TestModManagerConflictsLoadOrderAndVFS(fixtureDir);
    }
    if (failures) {
        printf("ios_mods_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("ios_mods_test: all checks passed\n");
    return 0;
}
