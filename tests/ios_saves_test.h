#pragma once
#import "FNVSaveManagerViewController.h"
#import "FNVSteamCloud.h"

// Exercise the real local commit step without connecting to a Steam account.
@interface FNVSteamCloud (SaveTests)
- (BOOL)installDownload:(NSData *)payload forFile:(FNVSteamCloudFile *)file
                 inRoot:(NSURL *)folder planned:(FNVSteamCloudLocalFile *)planned error:(NSError **)error;
@end

static NSData *SaveTestDigest(NSData *bytes) {
    unsigned char hash[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(bytes.bytes, (CC_LONG)bytes.length, hash);
    return [NSData dataWithBytes:hash length:sizeof(hash)];
}

static void TestSaveManager(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSURL *base = [root URLByAppendingPathComponent:@"UserDocuments/My Games/Skyrim" isDirectory:YES];
    NSURL *saves = [base URLByAppendingPathComponent:@"Saves" isDirectory:YES];
    NSURL *backups = [base URLByAppendingPathComponent:@"Save Backups" isDirectory:YES];
    CHECK([fm createDirectoryAtURL:saves withIntermediateDirectories:YES attributes:nil error:NULL], "Save fixture directory");
    NSURL *dst = [saves URLByAppendingPathComponent:@"Save 1.ess"];
    NSURL *side = FNVSaveCompanions(dst).lastObject;
    uint8_t bytes[80] = "TESV_SAVEGAME";
    bytes[13] = 46; bytes[17] = 9; bytes[55] = 2; bytes[59] = 2;
    NSData *local = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    bytes[21] = 1;
    NSData *remote = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    NSData *json = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK([local writeToURL:dst atomically:YES] && [json writeToURL:side atomically:YES], "Save fixture pair");

    FNVBackupLatestSave(root);
    FNVBackupLatestSave(root);
    NSArray<NSURL *> *slots = [fm contentsOfDirectoryAtURL:backups includingPropertiesForKeys:nil options:0 error:NULL];
    CHECK(slots.count == 1, "Rolling launch backup count");
    FNVSteamCloudLocalFile *expected = [FNVSteamCloudLocalFile new];
    expected.basename = dst.lastPathComponent;
    expected.fileURL = dst;
    expected.sha1 = SaveTestDigest(local);
    FNVSteamCloudFile *file = [FNVSteamCloudFile new];
    file.basename = @"SAVE 1.ESS";
    file.rawFileSize = (uint32_t)remote.length;
    FNVSteamCloud *cloud = [FNVSteamCloud new];
    NSError *error = nil;
    file.sha1 = expected.sha1;
    CHECK(![cloud installDownload:remote forFile:file inRoot:saves planned:expected error:&error], "Cloud must reject a stale hash");
    file.sha1 = SaveTestDigest(remote);
    cloud.gameRunning = YES;
    CHECK(![cloud installDownload:remote forFile:file inRoot:saves planned:expected error:&error], "No download during gameplay");
    cloud.gameRunning = NO;
    expected.sha1 = file.sha1;
    CHECK(![cloud installDownload:remote forFile:file inRoot:saves planned:expected error:&error], "Local revision changed");
    CHECK([[NSData dataWithContentsOfURL:dst] isEqual:local] && [[NSData dataWithContentsOfURL:side] isEqual:json],
          "Failed commits must preserve both files");
    expected.sha1 = SaveTestDigest(local);
    CHECK([cloud installDownload:remote forFile:file inRoot:saves planned:expected error:&error],
          "Download installation failed: %s", error.localizedDescription.UTF8String);
    CHECK([[NSData dataWithContentsOfURL:dst] isEqual:remote] && ![fm fileExistsAtPath:side.path],
          "Cloud must use existing filename and detach old plugin state");
    slots = [fm contentsOfDirectoryAtURL:backups includingPropertiesForKeys:nil options:0 error:NULL];
    CHECK(slots.count == 2, "Launch and Cloud snapshots must coexist");
    for (NSURL *slot in slots) {
        NSURL *backup = [slot URLByAppendingPathComponent:dst.lastPathComponent];
        CHECK([[NSData dataWithContentsOfURL:backup] isEqual:local] &&
              [[NSData dataWithContentsOfURL:FNVSaveCompanions(backup).lastObject] isEqual:json],
              "Snapshot pair must be restorable");
    }
    const uint8_t invalid[] = {0x12, 0x05, 0x00};
    NSData *truncated = [NSData dataWithBytes:invalid length:sizeof(invalid)];
    CHECK(FNVSteamCloudParseChangelistResponse(truncated, NULL) == nil, "Reject truncated Cloud inventory");
    CHECK([fm removeItemAtURL:root error:NULL], "Remove save fixture");
}
