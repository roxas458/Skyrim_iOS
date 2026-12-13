#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>
#import "FNVProtobuf.h"
#import "FNVSteamVDF.h"
#import "FNVLzmaDec.h"
#import "FNVSteamChunk.h"
#import "FNVSteamStubUnpacker.h"
#import "FNVSteamClient.h"
#import "FNVSteamDownloader.h"
#import "FNVLauncherViewController.h"
#import "FNVSteamCloud.h"
#import "FNVSettings.h"
#import "FNVShaderPrewarm.h"
#import <Metal/Metal.h>
#include "sm2msl.h"

int fnv_pad_connected(void) { return 0; }

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL %s:%d  ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

#import "ios_saves_test.h"

static void Wr16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
}

static void Wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static uint32_t Rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static NSData *SteamEncryptAES(NSData *plain, NSData *depotKey, NSData *realIV) {
    uint8_t encIV[16];
    size_t ivOut = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode,
                                 depotKey.bytes, depotKey.length, NULL,
                                 realIV.bytes, 16, encIV, sizeof(encIV), &ivOut);
    CHECK(st == kCCSuccess && ivOut == 16, "AES-ECB IV encrypt failed (%d)", (int)st);

    NSMutableData *cipher = [NSMutableData dataWithLength:plain.length + 32];
    size_t cipherOut = 0;
    st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                 depotKey.bytes, depotKey.length, realIV.bytes,
                 plain.bytes, plain.length,
                 cipher.mutableBytes, cipher.length, &cipherOut);
    CHECK(st == kCCSuccess, "AES-CBC encrypt failed (%d)", (int)st);
    cipher.length = cipherOut;

    NSMutableData *out = [NSMutableData dataWithBytes:encIV length:16];
    [out appendData:cipher];
    return out;
}

static NSData *SteamGzip(NSData *plain) {
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    CHECK(deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK,
          "deflateInit2 failed");
    zs.next_in = (Bytef *)plain.bytes;
    zs.avail_in = (uInt)plain.length;
    NSMutableData *out = [NSMutableData dataWithLength:plain.length + 128];
    zs.next_out = (Bytef *)out.mutableBytes;
    zs.avail_out = (uInt)out.length;
    int rc = deflate(&zs, Z_FINISH);
    CHECK(rc == Z_STREAM_END, "deflate failed (%d)", rc);
    out.length = (NSUInteger)zs.total_out;
    deflateEnd(&zs);
    return out;
}

#pragma mark - 1. Protobuf

static void TestProtobuf(void) {
    FNVPBEncoder enc;
    fnv_pb_init(&enc);
    fnv_pb_write_varint(&enc, 1, 72850);
    fnv_pb_write_fixed64(&enc, 2, 0x1122334455667788ULL);
    fnv_pb_write_string(&enc, 3, "Skyrim");
    fnv_pb_write_fixed32(&enc, 4, 0x40A00000u); // float 5.0
    fnv_pb_write_bool(&enc, 5, true);
    CHECK(!enc.error && enc.len > 0, "pb encode error");

    FNVPBReader r;
    fnv_pb_reader_init(&r, enc.buf, enc.len);
    FNVPBField f;
    uint64_t f1 = 0, f2 = 0;
    uint32_t f4 = 0;
    BOOL f5 = NO;
    NSString *f3 = nil;
    while (fnv_pb_next(&r, &f)) {
        if (f.field == 1 && f.wire_type == FNV_PB_WIRE_VARINT) f1 = f.varint;
        else if (f.field == 2 && f.wire_type == FNV_PB_WIRE_FIXED64) f2 = f.fixed64;
        else if (f.field == 3 && f.wire_type == FNV_PB_WIRE_BYTES) {
            f3 = [[NSString alloc] initWithBytes:f.bytes length:f.bytes_len encoding:NSUTF8StringEncoding];
        } else if (f.field == 4 && f.wire_type == FNV_PB_WIRE_FIXED32) f4 = f.fixed32;
        else if (f.field == 5 && f.wire_type == FNV_PB_WIRE_VARINT) f5 = (f.varint != 0);
    }
    CHECK(!r.error, "pb decode error");
    CHECK(f1 == 72850 && f2 == 0x1122334455667788ULL && [f3 isEqualToString:@"Skyrim"] && f4 == 0x40A00000u && f5,
          "pb round-trip values wrong");
    fnv_pb_free(&enc);
}

#pragma mark - 2. VDF Binary + Text

static void AppendBinVDFStr(NSMutableData *d, uint8_t type, const char *key) {
    [d appendBytes:&type length:1];
    [d appendBytes:key length:strlen(key) + 1];
}

static void TestVDF(void) {
    // Binary KeyValues (4-byte PICS header + root "packageinfo" { "appids" { "0" int32(72850), "1" int32(211720) }, "name" "Skyrim" })
    NSMutableData *bin = [NSMutableData data];
    uint8_t hdr4[4] = {0x01, 0x02, 0x03, 0x04};
    [bin appendBytes:hdr4 length:4];
    AppendBinVDFStr(bin, 0x00, "packageinfo"); // object
    AppendBinVDFStr(bin, 0x01, "name");
    [bin appendBytes:"Skyrim\0" length:7];
    AppendBinVDFStr(bin, 0x00, "appids");
    AppendBinVDFStr(bin, 0x02, "0");
    uint8_t aid0[4]; Wr32(aid0, 72850); [bin appendBytes:aid0 length:4];
    AppendBinVDFStr(bin, 0x02, "1");
    uint8_t aid1[4]; Wr32(aid1, 211720); [bin appendBytes:aid1 length:4];
    uint8_t endObj = 0x08;
    [bin appendBytes:&endObj length:1]; // end appids
    [bin appendBytes:&endObj length:1]; // end packageinfo
    [bin appendBytes:&endObj length:1]; // root EOF

    uint32_t appids[16];
    size_t na = fnv_vdf_bin_extract_appids(bin.bytes, bin.length, appids, 16);
    CHECK(na == 2 && appids[0] == 72850u && appids[1] == 211720u, "bin vdf appids count=%zu", na);

    // Text AppInfo VDF
    const char *text =
        "\"appinfo\"\n{\n"
        "  \"appid\" \"72850\"\n"
        "  \"depots\"\n  {\n"
        "    \"72851\"\n    {\n"
        "      \"config\" { \"oslist\" \"windows\" }\n"
        "      \"manifests\" { \"public\" { \"gid\" \"111222333444555666\" \"size\" \"5000000000\" \"download\" \"4000000000\" } }\n"
        "    }\n"
        "    \"72853\"\n    {\n"
        "      \"config\" { \"language\" \"english\" \"oslist\" \"windows\" }\n"
        "      \"manifests\" { \"public\" { \"gid\" \"999888777666555\" \"size\" \"1200000000\" } }\n"
        "    }\n"
        "    \"211721\"\n    {\n"
        "      \"dlcappid\" \"211720\"\n"
        "      \"manifests\" { \"public\" { \"gid\" \"444555666777\" \"size\" \"800000000\" } }\n"
        "    }\n"
        "  }\n"
        "}\n";
    FNVSteamDepotInfo depots[8];
    size_t nd = fnv_vdf_text_parse_depots(text, strlen(text), depots, 8);
    CHECK(nd == 3, "text vdf depot count=%zu", nd);
    if (nd == 3) {
        CHECK(depots[0].depot_id == 72851u && depots[0].manifest_id == 111222333444555666ULL &&
              depots[0].size_bytes == 5000000000ULL && strcmp(depots[0].oslist, "windows") == 0,
              "depot 72851 mismatch");
        CHECK(depots[1].depot_id == 72853u && strcmp(depots[1].language, "english") == 0,
              "depot 72853 language mismatch");
        CHECK(depots[2].depot_id == 211721u && depots[2].dlc_app_id == 211720u,
              "depot 211721 dlcappid mismatch");
    }
}

#pragma mark - 3. Chunks, LZMA1 VZip, ZIP, Filename Decrypt, Gunzip, JWT

static void TestChunksAndCrypto(NSString *fixtureDir) {
    NSData *plain = [NSData dataWithContentsOfFile:[fixtureDir stringByAppendingPathComponent:@"vzip_plain.bin"]];
    NSData *vzip  = [NSData dataWithContentsOfFile:[fixtureDir stringByAppendingPathComponent:@"vzip_blob.bin"]];
    NSData *zchunk = [NSData dataWithContentsOfFile:[fixtureDir stringByAppendingPathComponent:@"chunk.zip"]];
    CHECK(plain.length > 0 && vzip.length > 0 && zchunk.length > 0, "missing fixtures");

    uint8_t keyBytes[32];
    for (int i = 0; i < 32; i++) keyBytes[i] = (uint8_t)(0x10 + i);
    NSData *depotKey = [NSData dataWithBytes:keyBytes length:32];
    uint8_t ivBytes[16];
    for (int i = 0; i < 16; i++) ivBytes[i] = (uint8_t)(0xA0 + i);
    NSData *iv = [NSData dataWithBytes:ivBytes length:16];

    uint8_t sha[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(plain.bytes, (CC_LONG)plain.length, sha);
    NSData *shaData = [NSData dataWithBytes:sha length:CC_SHA1_DIGEST_LENGTH];
    uint32_t adler = FNVSteamAdler32(plain.bytes, plain.length);

    NSError *err = nil;
    NSData *encVZip = SteamEncryptAES(vzip, depotKey, iv);
    NSData *gotVZip = FNVSteamProcessChunk(encVZip, depotKey, (uint32_t)plain.length, shaData, YES, adler, &err);
    CHECK([gotVZip isEqualToData:plain], "VZip process chunk failed: %s", err.localizedDescription.UTF8String);

    err = nil;
    NSData *encZip = SteamEncryptAES(zchunk, depotKey, iv);
    NSData *gotZip = FNVSteamProcessChunk(encZip, depotKey, (uint32_t)plain.length, shaData, YES, adler, &err);
    CHECK([gotZip isEqualToData:plain], "ZIP process chunk failed: %s", err.localizedDescription.UTF8String);

    for (int iter = 0; iter < 64; iter++) {
        @autoreleasepool {
            NSError *loopErr = nil;
            NSData *decoded = FNVSteamProcessChunk((iter & 1) ? encZip : encVZip,
                                                   depotKey,
                                                   (uint32_t)plain.length,
                                                   shaData,
                                                   YES,
                                                   adler,
                                                   &loopErr);
            CHECK(decoded != nil && loopErr == nil && [decoded isEqualToData:plain],
                  "Repeated chunk processing failed at iter %d: %s", iter, loopErr.localizedDescription.UTF8String);
        }
    }

    // Filename decryption
    NSData *encName = SteamEncryptAES([@"Data\\Meshes\\Actor.nif" dataUsingEncoding:NSUTF8StringEncoding], depotKey, iv);
    NSString *b64Name = [encName base64EncodedStringWithOptions:0];
    NSString *decName = FNVSteamDecryptFilename(b64Name, depotKey, &err);
    CHECK([decName isEqualToString:@"Data/Meshes/Actor.nif"], "decrypt filename got '%s'", decName.UTF8String);

    // Gzip EMsgMulti helper
    NSData *gz = SteamGzip(plain);
    NSData *ungz = FNVSteamGunzip(gz, plain.length, &err);
    CHECK([ungz isEqualToData:plain], "gunzip failed: %s", err.localizedDescription.UTF8String);

    // JWT steamID extraction
    NSString *hdrB64 = @"eyJhbGciOiJFZERTQSJ9";
    NSString *payJSON = @"{\"sub\":\"76561198000000001\",\"exp\":1900000000}";
    NSString *payB64 = [[payJSON dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    payB64 = [[[payB64 stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
               stringByReplacingOccurrencesOfString:@"/" withString:@"_"]
              stringByReplacingOccurrencesOfString:@"=" withString:@""];
    NSString *jwt = [NSString stringWithFormat:@"%@.%@.sig", hdrB64, payB64];
    CHECK(FNVSteamIDFromRefreshTokenJWT(jwt) == 76561198000000001ULL, "JWT steamID extraction failed");
    CHECK(FNVSteamIDFromRefreshTokenJWT(@"invalid") == 0, "malformed JWT accepted");
}

#pragma mark - 4. Manifest Parsing

static void TestManifestParsing(NSString *fixtureDir) {
    NSData *zipManifest = [NSData dataWithContentsOfFile:[fixtureDir stringByAppendingPathComponent:@"manifest.zip"]];
    NSError *err = nil;
    NSArray<FNVSteamManifestFile *> *files = FNVSteamParseManifestData(zipManifest, nil, &err);
    CHECK(files.count == 1, "ZIP manifest file count=%lu (%s)", (unsigned long)files.count, err.localizedDescription.UTF8String);
    if (files.count == 1) {
        FNVSteamManifestFile *mf = files[0];
        CHECK([mf.relativePath isEqualToString:@"Data/Skyrim.esm"] && mf.sizeBytes == 512 &&
              !mf.isDirectory && !mf.isSymlink && mf.shaContent.length == 20 && mf.chunks.count == 1 &&
              mf.chunks[0].hasAdler32 && mf.chunks[0].adler32 == 0x12345678u,
              "manifest file fields wrong: %s", mf.relativePath.UTF8String);
    }

    // Encrypted filenames + path traversal rejection
    uint8_t keyBytes[32]; memset(keyBytes, 0x42, 32);
    NSData *key = [NSData dataWithBytes:keyBytes length:32];
    uint8_t ivBytes[16]; memset(ivBytes, 0x24, 16);
    NSData *iv = [NSData dataWithBytes:ivBytes length:16];
    NSString *evilB64 = [SteamEncryptAES([@"..\\..\\evil.exe" dataUsingEncoding:NSUTF8StringEncoding], key, iv)
                         base64EncodedStringWithOptions:0];

    FNVPBEncoder mapEnc, payEnc, metaEnc;
    fnv_pb_init(&mapEnc); fnv_pb_init(&payEnc); fnv_pb_init(&metaEnc);
    fnv_pb_write_string(&mapEnc, 1, evilB64.UTF8String);
    fnv_pb_write_varint(&mapEnc, 2, 0);
    fnv_pb_write_varint(&mapEnc, 3, 0);
    fnv_pb_write_bytes(&payEnc, 1, mapEnc.buf, mapEnc.len);
    fnv_pb_write_varint(&metaEnc, 4, 1); // filenames_encrypted = true (field 4)

    NSMutableData *badMan = [NSMutableData data];
    uint8_t b4[4];
    Wr32(b4, 0x71F617D0u); [badMan appendBytes:b4 length:4];
    Wr32(b4, (uint32_t)payEnc.len); [badMan appendBytes:b4 length:4];
    [badMan appendBytes:payEnc.buf length:payEnc.len];
    Wr32(b4, 0x1F4812BEu); [badMan appendBytes:b4 length:4];
    Wr32(b4, (uint32_t)metaEnc.len); [badMan appendBytes:b4 length:4];
    [badMan appendBytes:metaEnc.buf length:metaEnc.len];
    Wr32(b4, 0x32C415ABu); [badMan appendBytes:b4 length:4];
    fnv_pb_free(&mapEnc); fnv_pb_free(&payEnc); fnv_pb_free(&metaEnc);

    err = nil;
    NSArray *rejected = FNVSteamParseManifestData(badMan, key, &err);
    CHECK(rejected == nil && err != nil, "path traversal was not rejected");
}

#pragma mark - 5. SteamStub v2.1 Synthetic PE32 Unpacker End-to-End

static void SteamXorEncode(uint8_t *buf, size_t len, uint32_t *inOutKey) {
    uint32_t key = *inOutKey;
    for (size_t i = 0; i + 4 <= len; i += 4) {
        uint32_t plain = Rd32(buf + i);
        uint32_t enc = plain ^ key;
        Wr32(buf + i, enc);
        key = enc;
    }
    *inOutKey = key;
}

static void XteaEncryptPass1(uint8_t *buf, size_t len, const uint32_t keys[4]) {
    uint32_t c0 = 0x55555555u, c1 = 0x55555555u;
    const uint32_t delta = 0x9E3779B9u;
    for (size_t i = 0; i + 8 <= len; i += 8) {
        uint32_t v1 = Rd32(buf + i) ^ c0;
        uint32_t v2 = Rd32(buf + i + 4) ^ c1;
        uint32_t sum = 0;
        for (int r = 0; r < 32; r++) {
            v1 += (((v2 << 4) ^ (v2 >> 5)) + v2) ^ (sum + keys[sum & 3u]);
            sum += delta;
            v2 += (((v1 << 4) ^ (v1 >> 5)) + v1) ^ (sum + keys[(sum >> 11) & 3u]);
        }
        Wr32(buf + i, v1);
        Wr32(buf + i + 4, v2);
        c0 = v1;
        c1 = v2;
    }
}

static void TestSteamStubUnpacker(NSString *fixtureDir) {
    // Build a synthetic PE32 wrapped by SteamStub Variant 2.1 with .text, .rdata, .bind
    const uint32_t imageBase = 0x00400000u;
    const uint32_t textRVA = 0x1000u, textRawOff = 0x400u, textVSz = 0x1F0u, textSz = 0x200u;
    const uint32_t rdataRVA = 0x2000u, rdataRawOff = 0x600u, rdataSz = 0x200u;
    const uint32_t bindRVA = 0x3000u, bindRawOff = 0x800u, bindSz = 0x800u;
    const uint32_t epRVA = 0x3020u, oepRVA = 0x1040u;
    const uint32_t codeEncSz = 256u;

    uint8_t origText[0x200];
    for (size_t i = 0; i < sizeof(origText); i++) origText[i] = (uint8_t)((i * 37u + 0x5Au) & 0xFFu);

    uint8_t aesKey[32], realIV[16], encIV[16];
    for (int i = 0; i < 32; i++) aesKey[i] = (uint8_t)(0x70 + i);
    for (int i = 0; i < 16; i++) realIV[i] = (uint8_t)(0x21 + i);

    size_t outLen = 0;
    CHECK(CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, aesKey, 32, NULL,
                  realIV, 16, encIV, 16, &outLen) == kCCSuccess && outLen == 16, "AES ECB iv");

    // In Variant 2.1 CBC PaddingMode.None: enc_buf = stolen(16) || text[0..codeEncSz-1]
    // Encrypt plainWithPad (16 + codeEncSz bytes) where first 256 bytes match origText[0..255]:
    uint8_t plainFull[16 + 256];
    memcpy(plainFull, origText, 256);
    memset(plainFull + 256, 0xCC, 16);
    uint8_t cipherFull[16 + 256];
    outLen = 0;
    CHECK(CCCrypt(kCCEncrypt, kCCAlgorithmAES, 0, aesKey, 32, realIV,
                  plainFull, sizeof(plainFull), cipherFull, sizeof(cipherFull), &outLen) == kCCSuccess &&
          outLen == sizeof(cipherFull), "AES CBC code encrypt");
    const uint8_t *stolen = cipherFull; // first 16 bytes
    uint8_t wrappedText[0x200];
    memcpy(wrappedText, origText, sizeof(origText));
    memcpy(wrappedText, cipherFull + 16, codeEncSz);

    // Prepare SteamDRMP.dll containing kDrmpPat1 + the 7 payload offsets
    uint8_t drmpPlain[256];
    memset(drmpPlain, 0x90, sizeof(drmpPlain));
    // Match kDrmpPat1 at offset 32 with pos_normal = { 2, 14, 26, 38, 50, 62, 67 }
    const size_t p0 = 32;
    uint8_t patBytes[] = {
        0x8B, 0x80, 0,0,0,0, 0x89, 0x85, 0,0,0,0,
        0x8B, 0x88, 0,0,0,0, 0x89, 0x8D, 0,0,0,0,
        0x8B, 0x90, 0,0,0,0, 0x89, 0x95, 0,0,0,0,
        0x8B, 0x98, 0,0,0,0, 0x89, 0x9D, 0,0,0,0,
        0x8B, 0xA0, 0,0,0,0, 0x89, 0xA5, 0,0,0,0,
        0x8D, 0x80, 0,0,0,0, 0x05, 0,0,0,0
    };
    memcpy(drmpPlain + p0, patBytes, sizeof(patBytes));
    // Payload offsets inside 256-byte PayloadData
    const int32_t payOffFlags = 16;
    const int32_t payOffUnused1 = 20;
    const int32_t payOffOEP = 24;
    const int32_t payOffCodeVA = 28;
    const int32_t payOffCodeEncSz = 32;
    const int32_t payOffAesKey = 40;  // 32 bytes
    const int32_t payOffEncIV = 80;   // 16 bytes, stolen is +16 => 96
    Wr32(drmpPlain + p0 + 2,  (uint32_t)payOffFlags);
    Wr32(drmpPlain + p0 + 14, (uint32_t)payOffUnused1);
    Wr32(drmpPlain + p0 + 26, (uint32_t)payOffOEP);
    Wr32(drmpPlain + p0 + 38, (uint32_t)payOffCodeVA);
    Wr32(drmpPlain + p0 + 50, (uint32_t)payOffCodeEncSz);
    Wr32(drmpPlain + p0 + 62, (uint32_t)payOffAesKey);
    Wr32(drmpPlain + p0 + 67, (uint32_t)payOffEncIV);

    uint32_t xteaKeys[4] = { 0x11112222u, 0x33334444u, 0x55556666u, 0x77778888u };
    uint8_t drmpEnc[256];
    memcpy(drmpEnc, drmpPlain, sizeof(drmpPlain));
    XteaEncryptPass1(drmpEnc, sizeof(drmpEnc), xteaKeys);

    // Layout inside .bind (RVA 0x3000, Raw 0x800):
    //   0x01C: 0xC0DEC0DE (4 bytes before EP at 0x020)
    //   0x020: EP stub instructions
    //   0x100: XOR-encoded StubHeader (80 bytes)
    //   0x200: XOR-encoded PayloadData (256 bytes)
    //   0x400: XTEA-encoded SteamDRMP.dll (256 bytes)
    uint8_t payload[256];
    memset(payload, 0, sizeof(payload));
    const uint32_t drmpVAOff = 0, drmpSzOff = 4, xteaPayOff = 128;
    Wr32(payload + drmpVAOff, imageBase + bindRVA + 0x400u);
    Wr32(payload + drmpSzOff, sizeof(drmpEnc));
    for (int k = 0; k < 4; k++) Wr32(payload + xteaPayOff + (size_t)k * 4u, xteaKeys[k]);
    Wr32(payload + payOffFlags, 0u);
    Wr32(payload + payOffOEP, imageBase + oepRVA);
    Wr32(payload + payOffCodeVA, imageBase + textRVA);
    Wr32(payload + payOffCodeEncSz, codeEncSz);
    memcpy(payload + payOffAesKey, aesKey, 32);
    memcpy(payload + payOffEncIV, encIV, 16);
    memcpy(payload + payOffEncIV + 16, stolen, 16);

    uint8_t stubHdr[72];
    memset(stubHdr, 0, sizeof(stubHdr));
    // SteamStubVar21Header offsets:
    //  36: PayloadDataVirtualAddress, 40: PayloadDataSize, 60: SteamDRMPDllVirtualAddress (off in payload), 64: SteamDRMPDllSize (off in payload), 68: XTeaKeys
    Wr32(stubHdr + 36, imageBase + bindRVA + 0x200u);
    Wr32(stubHdr + 40, sizeof(payload));
    Wr32(stubHdr + 60, drmpVAOff);
    Wr32(stubHdr + 64, drmpSzOff);
    Wr32(stubHdr + 68, xteaPayOff);

    uint32_t initXorKey = 0xCAFEBABEu;
    uint32_t keyChain = initXorKey;
    SteamXorEncode(stubHdr, sizeof(stubHdr), &keyChain);
    SteamXorEncode(payload, sizeof(payload), &keyChain);

    NSMutableData *pe = [NSMutableData dataWithLength:bindRawOff + bindSz];
    uint8_t *p = (uint8_t *)pe.mutableBytes;
    Wr16(p, 0x5A4Du);                 // MZ
    memcpy(p + 0x40u, "VLV\0\x01\x00\x00\x00\xAA\xBB\xCC\xDD", 12);
    Wr32(p + 0x3Cu, 0x80u);           // lfanew
    Wr32(p + 0x80u, 0x00004550u);     // PE\0\0
    Wr16(p + 0x84u, 0x014Cu);         // Machine i386
    Wr16(p + 0x86u, 3u);              // NumberOfSections
    Wr16(p + 0x94u, 0xE0u);           // SizeOfOptionalHeader
    uint8_t *opt = p + 0x98u;
    Wr16(opt, 0x010Bu);               // PE32 magic
    Wr32(opt + 16, epRVA);            // AddressOfEntryPoint
    Wr32(opt + 28, imageBase);        // ImageBase
    Wr32(opt + 32, 0x1000u);          // SectionAlignment
    Wr32(opt + 36, 0x200u);           // FileAlignment
    Wr32(opt + 56, 0x4000u);          // SizeOfImage
    Wr32(opt + 64, 0x99999999u);      // CheckSum

    uint8_t *secTbl = p + 0x98u + 0xE0u;
    memcpy(secTbl + 0,  ".text\0\0\0", 8);
    Wr32(secTbl + 8,  textVSz); Wr32(secTbl + 12, textRVA); Wr32(secTbl + 16, textSz); Wr32(secTbl + 20, textRawOff);
    memcpy(secTbl + 40, ".rdata\0\0", 8);
    Wr32(secTbl + 48, rdataSz); Wr32(secTbl + 52, rdataRVA); Wr32(secTbl + 56, rdataSz); Wr32(secTbl + 60, rdataRawOff);
    memcpy(secTbl + 80, ".bind\0\0\0", 8);
    Wr32(secTbl + 88, bindSz); Wr32(secTbl + 92, bindRVA); Wr32(secTbl + 96, bindSz); Wr32(secTbl + 100, bindRawOff);

    memcpy(p + textRawOff, wrappedText, textSz);
    memset(p + rdataRawOff, 0x33, rdataSz);

    // Build .bind content
    Wr32(p + bindRawOff + 0x1Cu, 0xC0DEC0DEu);
    uint8_t *epStub = p + bindRawOff + 0x20u;
    // Standard SteamStub v2.1 EP prologue matching kBindSig (14 bytes) before movs
    static const uint8_t kEpPrologue[14] = {
        0x53, 0x51, 0x52, 0x56, 0x57, 0x55, 0x8B, 0xEC, 0x81, 0xEC, 0x00, 0x10, 0x00, 0x00
    };
    memcpy(epStub, kEpPrologue, sizeof(kEpPrologue));
    size_t sOff = sizeof(kEpPrologue);
    // mov [mem], hdr_va (C7 05 <mem> <hdr_va>)
    epStub[sOff + 0] = 0xC7; epStub[sOff + 1] = 0x05; Wr32(epStub + sOff + 2, 0x00403500u); Wr32(epStub + sOff + 6, imageBase + bindRVA + 0x100u);
    // mov ecx, sizeof(stubHdr)/4 (B9 <imm32>)
    epStub[sOff + 10] = 0xB9; Wr32(epStub + sOff + 11, sizeof(stubHdr) / 4u);
    // rep movsd (F3 A5)
    epStub[sOff + 15] = 0xF3; epStub[sOff + 16] = 0xA5;
    // mov [mem], initXorKey (C7 05 <mem> <initXorKey>)
    epStub[sOff + 17] = 0xC7; epStub[sOff + 18] = 0x05; Wr32(epStub + sOff + 19, 0x00403504u); Wr32(epStub + sOff + 23, initXorKey);

    memcpy(p + bindRawOff + 0x100u, stubHdr, sizeof(stubHdr));
    memcpy(p + bindRawOff + 0x200u, payload, sizeof(payload));
    memcpy(p + bindRawOff + 0x400u, drmpEnc, sizeof(drmpEnc));

    NSString *srcPath = [fixtureDir stringByAppendingPathComponent:@"TESV_wrapped.exe"];
    NSString *dstPath = [fixtureDir stringByAppendingPathComponent:@"TESV_unpacked.exe"];
    CHECK([pe writeToFile:srcPath atomically:YES], "write wrapped exe");
    CHECK(fnv_steamstub_has_bind_section(srcPath.fileSystemRepresentation), "bind section not detected");

    char errBuf[256] = {0};
    BOOL ok = fnv_steamstub_unpack_file(srcPath.fileSystemRepresentation,
                                        dstPath.fileSystemRepresentation,
                                        errBuf, sizeof(errBuf));
    CHECK(ok, "SteamStub unpack failed: %s", errBuf);
    if (ok) {
        CHECK(!fnv_steamstub_has_bind_section(dstPath.fileSystemRepresentation), "bind section remained");
        NSData *outPE = [NSData dataWithContentsOfFile:dstPath];
        const uint8_t *op = (const uint8_t *)outPE.bytes;
        uint16_t outSecs = (uint16_t)op[0x86] | ((uint16_t)op[0x87] << 8);
        uint32_t outOEP = Rd32(op + 0x98u + 16);
        uint32_t outChk = Rd32(op + 0x98u + 64);
        uint32_t outTextVSz = Rd32(op + 0x98u + 0xE0u + 8);
        BOOL stubCleared = YES;
        for (size_t k = 0x40; k < 0x80; k++) {
            if (op[k] != 0) { stubCleared = NO; break; }
        }
        CHECK(outSecs == 2 && outOEP == oepRVA && outChk == 0 && outTextVSz == textVSz && stubCleared,
              "unpacked PE headers mismatch (secs=%u oep=%#x chk=%u vSz=%#x cleared=%d)",
              outSecs, outOEP, outChk, outTextVSz, stubCleared);
        CHECK(memcmp(op + textRawOff, origText, textSz) == 0, "decrypted .text mismatch");
    }
}

#pragma mark - 6. Launcher Inspection, QR Generation & ViewController States

static NSString *SHA256Hex(NSData *data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *s = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", digest[i]];
    return s;
}

static void WaitForInspection(FNVLauncherViewController *vc) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
    while ([[vc valueForKey:@"checkingFiles"] boolValue] && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    CHECK(![[vc valueForKey:@"checkingFiles"] boolValue], "File inspection timed out");
}

static void TestLauncherInspectionAndUI(NSString *fixtureDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *gameRoot = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"skyrim_root"] isDirectory:YES];
    [fm createDirectoryAtURL:gameRoot withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *detail = nil;
    CHECK(FNVLauncherInspectGameRoot(gameRoot, nil, &detail) == FNVLauncherGameStateMissingGame, "empty root not MissingGame");

    // Check QR image helper
    UIImage *qr = FNVQRCodeImageForString(@"https://s.team/q/1/12345678", 200);
    CHECK(qr != nil && qr.size.width == 200 && qr.size.height == 200,
          "QR code image generation failed (qr=%p size=%.1fx%.1f)", qr, qr.size.width, qr.size.height);

    // Instantiate VC in MissingGame state
    FNVLauncherViewController *missingVC =
        [[FNVLauncherViewController alloc] initWithGameRoot:gameRoot
                                          expectedExeSHA256:nil
                                            prepareCallback:nil
                                               playCallback:^{}];
    [missingVC loadViewIfNeeded];
    WaitForInspection(missingVC);
    missingVC.view.frame = CGRectMake(0, 0, 1024, 768);
    [missingVC.view layoutIfNeeded];
    CHECK(missingVC.gameState == FNVLauncherGameStateMissingGame, "missingVC state mismatch");

    // iPhone landscape (852x393) regression checks: segment must not squash, keyboard must not crush card
    UIView *steamCard = [missingVC valueForKey:@"steamCard"];
    UISegmentedControl *authSegment = [missingVC valueForKey:@"authModeSegment"];
    UITextField *usernameField = [missingVC valueForKey:@"usernameField"];
    UITextField *passwordField = [missingVC valueForKey:@"passwordField"];
    UIButton *passwordSignInButton = [missingVC valueForKey:@"passwordSignInButton"];
    UITextField *guardCodeField = [missingVC valueForKey:@"guardCodeField"];
    UIButton *refreshQRButton = [missingVC valueForKey:@"refreshQRButton"];

    missingVC.view.frame = CGRectMake(0, 0, 852, 393);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [missingVC performSelector:NSSelectorFromString(@"showCredentialsLoginFormWithStatus:") withObject:nil];
#pragma clang diagnostic pop
    [missingVC.view layoutIfNeeded];

    CHECK(authSegment.frame.size.height >= 30.0,
          "iPhone landscape Password tab authModeSegment height=%.1f (<30)", authSegment.frame.size.height);
    CHECK(usernameField.frame.size.height >= 34.0 && usernameField.inputAccessoryView != nil,
          "usernameField height=%.1f accessory=%p", usernameField.frame.size.height, usernameField.inputAccessoryView);
    CHECK(passwordField.frame.size.height >= 34.0 && passwordField.inputAccessoryView != nil,
          "passwordField height=%.1f accessory=%p", passwordField.frame.size.height, passwordField.inputAccessoryView);
    CHECK(guardCodeField.inputAccessoryView != nil, "guardCodeField missing keyboard accessory");
    CHECK(passwordSignInButton.frame.size.height >= 40.0,
          "passwordSignInButton height=%.1f (<40)", passwordSignInButton.frame.size.height);
    CHECK(steamCard.frame.size.height >= 200.0,
          "steamCard height=%.1f (<200)", steamCard.frame.size.height);

    // Simulated iPhone landscape keyboard occupying bottom 200 pt (y=193..393)
    [NSNotificationCenter.defaultCenter postNotificationName:UIKeyboardWillChangeFrameNotification
                                                      object:nil
                                                    userInfo:@{
        UIKeyboardFrameEndUserInfoKey: [NSValue valueWithCGRect:CGRectMake(0, 193, 852, 200)],
        UIKeyboardAnimationDurationUserInfoKey: @0.0
    }];
    [missingVC.view layoutIfNeeded];
    CGRect cardInView = [missingVC.view convertRect:steamCard.frame fromView:steamCard.superview];
    CHECK(cardInView.size.height >= 150.0,
          "keyboard crushed steamCard height to %.1f (<150)", cardInView.size.height);
    CHECK(CGRectGetMaxY(cardInView) <= 193.0,
          "steamCard rect=(%.1f,%.1f %.1fx%.1f) overlaps keyboard at 193 (kbH=%.1f, bottomConst=%.1f)",
          cardInView.origin.x, cardInView.origin.y, cardInView.size.width, cardInView.size.height,
          [[missingVC valueForKey:@"currentKeyboardHeight"] doubleValue],
          [(NSLayoutConstraint *)[missingVC valueForKey:@"steamCardBottomConstraint"] constant]);
    CHECK(authSegment.frame.size.height >= 30.0,
          "keyboard crushed authModeSegment height to %.1f (<30)", authSegment.frame.size.height);

    // Keyboard dismiss restores full card height
    [NSNotificationCenter.defaultCenter postNotificationName:UIKeyboardWillHideNotification
                                                      object:nil
                                                    userInfo:@{
        UIKeyboardAnimationDurationUserInfoKey: @0.0
    }];
    [missingVC.view layoutIfNeeded];
    CHECK(steamCard.frame.size.height >= 200.0,
          "after keyboard hide steamCard height=%.1f (<200)", steamCard.frame.size.height);

    // Switch back to QR tab at iPhone landscape size
    FNVSteamQRSession *qrSess = [FNVSteamQRSession new];
    qrSess.challengeURL = @"https://s.team/q/1/99999999";
    qrSess.pollInterval = 5.0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [missingVC performSelector:NSSelectorFromString(@"displayQRSession:") withObject:qrSess];
#pragma clang diagnostic pop
    [missingVC.view layoutIfNeeded];
    CHECK(authSegment.frame.size.height >= 30.0 && refreshQRButton.frame.size.height >= 36.0,
          "QR tab layout compressed: seg=%.1f refresh=%.1f",
          authSegment.frame.size.height, refreshQRButton.frame.size.height);

    UIScrollView *installationMenu=[missingVC valueForKey:@"readyMenuScroll"];
    CHECK(installationMenu && installationMenu.hidden, "ready menu visible during installation");
    missingVC = nil;

    // Populate wrapped TESV.exe + Data/Skyrim.esm -> NeedsUnpack
    NSURL *dataDir = [gameRoot URLByAppendingPathComponent:@"Data" isDirectory:YES];
    [fm createDirectoryAtURL:dataDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [[@"ESM" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:[dataDir URLByAppendingPathComponent:@"Skyrim.esm"] atomically:YES];
    NSString *wrappedSrc = [fixtureDir stringByAppendingPathComponent:@"TESV_wrapped.exe"];
    NSURL *exeURL = [gameRoot URLByAppendingPathComponent:@"TESV.exe"];
    [fm copyItemAtPath:wrappedSrc toPath:exeURL.path error:NULL];
    CHECK(FNVLauncherInspectGameRoot(gameRoot, nil, NULL) == FNVLauncherGameStateNeedsUnpack, "wrapped exe not NeedsUnpack");

    // Replace with unpacked exe -> check HashMismatch and Ready
    NSString *unpackedSrc = [fixtureDir stringByAppendingPathComponent:@"TESV_unpacked.exe"];
    [fm removeItemAtURL:exeURL error:NULL];
    [fm copyItemAtPath:unpackedSrc toPath:exeURL.path error:NULL];
    NSData *exeBytes = [NSData dataWithContentsOfURL:exeURL];
    NSString *goodSHA = SHA256Hex(exeBytes);

    CHECK(FNVLauncherInspectGameRoot(gameRoot, @"00000000", NULL) == FNVLauncherGameStateHashMismatch, "wrong hash not HashMismatch");
    CHECK(FNVLauncherInspectGameRoot(gameRoot, goodSHA, NULL) == FNVLauncherGameStateReady, "good exe not Ready");
    NSURL *esm = [dataDir URLByAppendingPathComponent:@"Skyrim.esm"];
    [[NSData data] writeToURL:esm atomically:YES];
    CHECK(FNVLauncherInspectGameRoot(gameRoot,goodSHA,NULL)==FNVLauncherGameStateMissingGame, "empty ESM accepted");
    [fm removeItemAtURL:esm error:NULL];
    [fm createDirectoryAtURL:esm withIntermediateDirectories:YES attributes:nil error:NULL];
    CHECK(FNVLauncherInspectGameRoot(gameRoot,goodSHA,NULL)==FNVLauncherGameStateMissingGame, "ESM directory accepted");
    [fm removeItemAtURL:esm error:NULL];
    [[@"ESM" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:esm atomically:YES];

    __block BOOL prepared = NO;
    __block BOOL played = NO;
    FNVLauncherViewController *readyVC =
        [[FNVLauncherViewController alloc] initWithGameRoot:gameRoot
                                          expectedExeSHA256:goodSHA
                                            prepareCallback:^(NSURL *r) { (void)r; prepared = YES; }
                                               playCallback:^{ played = YES; }];
    [readyVC loadViewIfNeeded];
    [readyVC.playButton sendActionsForControlEvents:UIControlEventTouchUpInside];
    CHECK(!played, "Play during inspection");
    WaitForInspection(readyVC);
    readyVC.view.frame = CGRectMake(0, 0, 1024, 768);
    [readyVC.view layoutIfNeeded];
    CHECK(readyVC.gameState == FNVLauncherGameStateReady && prepared, "readyVC did not prepare");
    CHECK(readyVC.playButton && readyVC.graphicsButton && readyVC.modsButton,
          "readyVC missing menu buttons");
    CHECK(!readyVC.playButton.hidden && !readyVC.graphicsButton.hidden && !readyVC.modsButton.hidden, "readyVC menu buttons hidden");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [readyVC setValue:@YES forKey:@"astcBuilding"];
    [readyVC performSelector:NSSelectorFromString(@"skipAstcTapped")];
    [readyVC performSelector:NSSelectorFromString(@"playTapped")];
    CHECK(!played && [[readyVC valueForKey:@"astcBuilding"] boolValue], "Play raced cache cancellation");
    [readyVC setValue:@NO forKey:@"astcBuilding"];
    [readyVC performSelector:NSSelectorFromString(@"playTapped")];
#pragma clang diagnostic pop
    CHECK(played, "playTapped did not invoke playCallback");
    UIScrollView *menu=[readyVC valueForKey:@"readyMenuScroll"];
    UIButton *support=[readyVC valueForKey:@"supportButton"];
    CHECK(menu && !menu.hidden && support && !support.hidden, "ready menu/support unavailable");
    UIStackView *stack = [readyVC valueForKey:@"menuStack"];
    NSArray *labels = @[@"Play", @"Settings", @"Game Files", @"Save Manager", @"Mod Manager", @"Performance", @"Support", @"About"];
    CHECK(stack.arrangedSubviews.count == labels.count + 1, "Missing a launcher row");
    for (NSUInteger i = 0; i < MIN(stack.arrangedSubviews.count, labels.count); i++) {
        UIButton *button = (UIButton *)stack.arrangedSubviews[i];
        CHECK([button isKindOfClass:UIButton.class] && [button.accessibilityLabel isEqual:labels[i]] &&
              [button actionsForTarget:readyVC forControlEvent:UIControlEventTouchUpInside].count, "Missing menu action %lu", (unsigned long)i);
    }
    for(NSValue *size in @[[NSValue valueWithCGSize:CGSizeMake(667,375)],[NSValue valueWithCGSize:CGSizeMake(844,390)],[NSValue valueWithCGSize:CGSizeMake(852,393)],[NSValue valueWithCGSize:CGSizeMake(1194,834)]]){
        CGSize b=size.CGSizeValue;
        readyVC.view.frame=(CGRect){CGPointZero,b};
        [readyVC.view setNeedsLayout];[readyVC.view layoutIfNeeded];
        CHECK(CGRectGetMidX(menu.frame)>b.width*0.5, "menu is not right aligned");
        CHECK(CGRectContainsRect(readyVC.view.bounds,CGRectInset(menu.frame,0.5,0.5)), "menu outside viewport");
        CHECK(readyVC.playButton.bounds.size.height>=44, "Play target too small");
        CHECK(CGRectGetMinY(readyVC.playButton.frame)<CGRectGetMinY(readyVC.graphicsButton.frame), "Play not first");
    }
}

#pragma mark - 7. Steam Cloud Selective Sync & Protobuf Changelist

static FNVSteamCloudFile *MakeCloudFile(NSString *name, uint64_t ts, uint32_t state) {
    FNVSteamCloudFile *f = [FNVSteamCloudFile new];
    f.cloudPath = FNVSteamCloudJoinPath(@"%WinMyDocuments%My Games/Skyrim/Saves", name);
    f.basename = name;
    f.timestamp = ts;
    f.rawFileSize = 1024;
    f.persistState = state;
    return f;
}

static void TestSteamCloudSelectionAndProto(void) {
    NSMutableArray<FNVSteamCloudFile *> *list = [NSMutableArray array];
    for (int i = 1; i <= 10; i++) {
        [list addObject:MakeCloudFile([NSString stringWithFormat:@"Save %02d.ess", i], (uint64_t)(1000 + i * 10), 0)];
    }
    [list addObject:MakeCloudFile(@"autosave1.ess", 2001, 0)];
    [list addObject:MakeCloudFile(@"autosave2.ess", 2002, 0)];
    [list addObject:MakeCloudFile(@"autosave3.ess", 2003, 0)];
    [list addObject:MakeCloudFile(@"quicksave.ess", 2004, 0)];
    [list addObject:MakeCloudFile(@"Save 99.ess", 3000, 2)]; // deleted -> must be skipped
    [list addObject:MakeCloudFile(@"notes.txt", 3001, 0)];   // non-.ess -> must be skipped

    NSArray<FNVSteamCloudFile *> *sel3 = FNVSteamCloudSelectFilesToDownload(list, 3);
    CHECK(sel3.count == 7, "limit=3 expected 7 files, got %lu", (unsigned long)sel3.count);
    NSSet *names3 = [NSSet setWithArray:[sel3 valueForKey:@"basename"]];
    CHECK([names3 containsObject:@"autosave1.ess"] && [names3 containsObject:@"autosave2.ess"] &&
          [names3 containsObject:@"autosave3.ess"] && [names3 containsObject:@"quicksave.ess"] &&
          [names3 containsObject:@"Save 10.ess"] && [names3 containsObject:@"Save 09.ess"] &&
          [names3 containsObject:@"Save 08.ess"] && ![names3 containsObject:@"Save 07.ess"] &&
          ![names3 containsObject:@"Save 99.ess"] && ![names3 containsObject:@"notes.txt"],
          "limit=3 wrong save selection");

    NSArray<FNVSteamCloudFile *> *sel5 = FNVSteamCloudSelectFilesToDownload(list, 5);
    CHECK(sel5.count == 9, "limit=5 expected 9 files, got %lu", (unsigned long)sel5.count);

    NSArray<FNVSteamCloudFile *> *selAll = FNVSteamCloudSelectFilesToDownload(list, 0);
    CHECK(selAll.count == 14, "limit=0 expected 14 files, got %lu", (unsigned long)selAll.count);

    // Modded autosave cap: 20 autosaves + 5 manual saves -> 4 newest autosaves + 3 manual saves = 7
    NSMutableArray<FNVSteamCloudFile *> *spam = [NSMutableArray array];
    for (int i = 1; i <= 20; i++) {
        [spam addObject:MakeCloudFile([NSString stringWithFormat:@"autosave_%02d.ess", i], (uint64_t)(5000 + i), 0)];
    }
    for (int i = 1; i <= 5; i++) {
        [spam addObject:MakeCloudFile([NSString stringWithFormat:@"Manual_%02d.ess", i], (uint64_t)(4000 + i), 0)];
    }
    NSArray<FNVSteamCloudFile *> *selSpam = FNVSteamCloudSelectFilesToDownload(spam, 3);
    CHECK(selSpam.count == 7, "autosave cap expected 7 files, got %lu", (unsigned long)selSpam.count);
    NSSet *namesSpam = [NSSet setWithArray:[selSpam valueForKey:@"basename"]];
    CHECK([namesSpam containsObject:@"autosave_20.ess"] && [namesSpam containsObject:@"autosave_17.ess"] &&
          ![namesSpam containsObject:@"autosave_16.ess"] && [namesSpam containsObject:@"Manual_05.ess"],
          "autosave cap selected wrong saves");

    // Synthetic CCloud_GetAppFileChangelist_Response protobuf
    uint8_t sha[20];
    for (int i = 0; i < 20; i++) sha[i] = (uint8_t)(0x30 + i);
    FNVPBEncoder fEnc, clEnc;
    fnv_pb_init(&fEnc);
    fnv_pb_write_string(&fEnc, 1, "Save 1.ess");
    fnv_pb_write_bytes(&fEnc, 2, sha, sizeof(sha));
    fnv_pb_write_varint(&fEnc, 3, 1796000123ULL);
    fnv_pb_write_varint(&fEnc, 4, 4800000);
    fnv_pb_write_varint(&fEnc, 5, 0); // persisted
    fnv_pb_write_varint(&fEnc, 7, 0); // path_prefix_index 0

    fnv_pb_init(&clEnc);
    fnv_pb_write_varint(&clEnc, 1, 42);
    fnv_pb_write_bytes(&clEnc, 2, fEnc.buf, fEnc.len);
    fnv_pb_write_string(&clEnc, 4, "%WinMyDocuments%My Games/Skyrim/Saves");
    NSData *clData = [NSData dataWithBytes:clEnc.buf length:clEnc.len];
    fnv_pb_free(&fEnc);
    fnv_pb_free(&clEnc);

    NSString *prefix = nil;
    NSArray<FNVSteamCloudFile *> *parsed = FNVSteamCloudParseChangelistResponse(clData, &prefix);
    CHECK(parsed.count == 1, "changelist count=%lu", (unsigned long)parsed.count);
    if (parsed.count == 1) {
        FNVSteamCloudFile *pf = parsed[0];
        CHECK([pf.basename isEqualToString:@"Save 1.ess"] &&
              [pf.cloudPath isEqualToString:@"%WinMyDocuments%My Games/Skyrim/Saves/Save 1.ess"] &&
              pf.timestamp == 1796000123ULL && pf.rawFileSize == 4800000u &&
              pf.persistState == 0u && pf.sha1.length == 20 && memcmp(pf.sha1.bytes, sha, 20) == 0,
              "changelist parsed fields wrong: path=%s", pf.cloudPath.UTF8String);
    }
    CHECK([prefix isEqualToString:@"%WinMyDocuments%My Games/Skyrim/Saves/"],
          "inferred prefix mismatch: %s", prefix.UTF8String);

    // Settings steamCloudSyncCount defaults & persistence
    FNVSettings *st = FNVSettings.shared;
    NSInteger origCount = st.steamCloudSyncCount;
    st.steamCloudSyncCount = 5;
    CHECK(st.steamCloudSyncCount == 5, "steamCloudSyncCount set 5 failed");
    st.steamCloudSyncCount = 0;
    CHECK(st.steamCloudSyncCount == 0, "steamCloudSyncCount set 0 failed");
    st.steamCloudSyncCount = origCount;

    // 3-way Steam Cloud conflict detection & planner tests
    NSData * (^makeSHA)(uint8_t) = ^NSData *(uint8_t byteVal) {
        uint8_t buf[20];
        memset(buf, byteVal, sizeof(buf));
        return [NSData dataWithBytes:buf length:sizeof(buf)];
    };
    NSString * (^makeHex)(uint8_t) = ^NSString *(uint8_t byteVal) {
        NSMutableString *s = [NSMutableString stringWithCapacity:40];
        for (int i = 0; i < 20; i++) [s appendFormat:@"%02x", byteVal];
        return s;
    };
    FNVSteamCloudLocalFile * (^makeLocal)(NSString *, uint8_t, uint64_t) =
        ^FNVSteamCloudLocalFile *(NSString *name, uint8_t shaByte, uint64_t ts) {
            FNVSteamCloudLocalFile *lf = [FNVSteamCloudLocalFile new];
            lf.basename = name;
            lf.fileURL = [NSURL fileURLWithPath:[NSString stringWithFormat:@"/tmp/%@", name]];
            lf.sha1 = makeSHA(shaByte);
            lf.timestamp = ts;
            lf.fileSize = 2048;
            return lf;
        };

    NSString *upPfx = @"%WinMyDocuments%My Games/Skyrim/Saves/";

    // Case 1: Identical SHA-1 -> 0 downloads, 0 uploads, 0 conflicts
    {
        FNVSteamCloudFile *rf = MakeCloudFile(@"Save 1.ess", 1000, 0);
        rf.sha1 = makeSHA(0xAA);
        FNVSteamCloudLocalFile *lf = makeLocal(@"Save 1.ess", 0xAA, 1000);
        FNVSteamCloudSyncPlan *p = FNVSteamCloudBuildSyncPlan(@[lf], @[rf], @[rf], upPfx, nil);
        CHECK(p.downloads.count == 0 && p.uploads.count == 0 && p.conflicts.count == 0,
              "identical SHA-1 should require zero transfers or conflicts");
    }

    // Case 2: Clean fast-forward download (local matches baseline, cloud changed)
    {
        FNVSteamCloudFile *rf = MakeCloudFile(@"Save 1.ess", 2000, 0);
        rf.sha1 = makeSHA(0xBB);
        FNVSteamCloudLocalFile *lf = makeLocal(@"Save 1.ess", 0xAA, 1000);
        FNVSteamCloudSyncPlan *p = FNVSteamCloudBuildSyncPlan(@[lf], @[rf], @[rf], upPfx, @{@"save 1.ess": makeHex(0xAA)});
        CHECK(p.downloads.count == 1 && p.uploads.count == 0 && p.conflicts.count == 0,
              "clean cloud update should queue download with zero conflicts");
    }

    // Case 3: Clean fast-forward upload (cloud matches baseline, local changed)
    {
        FNVSteamCloudFile *rf = MakeCloudFile(@"Save 1.ess", 1000, 0);
        rf.sha1 = makeSHA(0xAA);
        FNVSteamCloudLocalFile *lf = makeLocal(@"Save 1.ess", 0xCC, 2000);
        FNVSteamCloudSyncPlan *p = FNVSteamCloudBuildSyncPlan(@[lf], @[rf], @[rf], upPfx, @{@"save 1.ess": makeHex(0xAA)});
        CHECK(p.downloads.count == 0 && p.uploads.count == 1 && p.conflicts.count == 0,
              "clean device update should queue upload with zero conflicts");
    }

    // Case 4: Diverged since baseline (both local and cloud changed) -> conflict, nothing clobbered
    {
        FNVSteamCloudFile *rf = MakeCloudFile(@"Save 1.ess", 2500, 0);
        rf.sha1 = makeSHA(0xBB);
        FNVSteamCloudLocalFile *lf = makeLocal(@"Save 1.ess", 0xCC, 2400);
        FNVSteamCloudSyncPlan *p = FNVSteamCloudBuildSyncPlan(@[lf], @[rf], @[rf], upPfx, @{@"save 1.ess": makeHex(0xAA)});
        CHECK(p.downloads.count == 0 && p.uploads.count == 0 && p.conflicts.count == 1,
              "diverged local+cloud save must produce conflict and zero automatic transfers");
    }

    // Case 5: No baseline (first sync where same filename exists locally & in cloud with different SHA-1) -> conflict
    {
        FNVSteamCloudFile *rf = MakeCloudFile(@"quicksave.ess", 3000, 0);
        rf.sha1 = makeSHA(0x11);
        FNVSteamCloudLocalFile *lf = makeLocal(@"quicksave.ess", 0x22, 1000);
        FNVSteamCloudSyncPlan *p = FNVSteamCloudBuildSyncPlan(@[lf], @[rf], @[rf], upPfx, nil);
        CHECK(p.downloads.count == 0 && p.uploads.count == 0 && p.conflicts.count == 1,
              "missing baseline with differing save content must trigger conflict prompt");
    }

    // Case 6: Non-overlapping local-only + cloud-only saves -> clean upload + clean download, 0 conflicts
    {
        FNVSteamCloudFile *rf = MakeCloudFile(@"autosave1.ess", 2000, 0);
        rf.sha1 = makeSHA(0x33);
        FNVSteamCloudLocalFile *lf = makeLocal(@"Save 2.ess", 0x44, 1500);
        FNVSteamCloudSyncPlan *p = FNVSteamCloudBuildSyncPlan(@[lf], @[rf], @[rf], upPfx, nil);
        CHECK(p.downloads.count == 1 && p.uploads.count == 1 && p.conflicts.count == 0,
              "non-overlapping saves should sync cleanly in both directions");
    }
}

#pragma mark - 8. One-Time Shader Prewarm (BSA Scan + Deduplication + Metal Compile)

static void AppendLE32(NSMutableData *buf, uint32_t v) {
    [buf appendBytes:&v length:4];
}

static void AppendLE64(NSMutableData *buf, uint64_t v) {
    [buf appendBytes:&v length:8];
}

static void AppendFXPShader(NSMutableData *fxp, const char tag[4], uint32_t sid,
                            const uint32_t *tok, size_t ntok) {
    uint32_t slen = (uint32_t)(ntok * 4);
    [fxp appendBytes:tag length:4];
    AppendLE32(fxp, sid);
    AppendLE32(fxp, slen);
    [fxp appendBytes:tok length:slen];
}

static void TestShaderPrewarm(NSString *fixtureDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = [NSURL fileURLWithPath:[fixtureDir stringByAppendingPathComponent:@"prewarm_root"] isDirectory:YES];
    NSURL *dataDir = [root URLByAppendingPathComponent:@"Data" isDirectory:YES];
    [fm createDirectoryAtURL:dataDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *markerPath = [fixtureDir stringByAppendingPathComponent:@"prewarm_marker.json"];
    [fm removeItemAtPath:markerPath error:NULL];
    setenv("FNV_SHADER_PREWARM_MARKER", markerPath.UTF8String, 1);
    unsetenv("FNV_NO_SHADER_PREWARM");

    const uint32_t vs0[] = {
        0xFFFE0300u,
        (31u | (2u << 24)), 0x80000000u, 0x900F0000u, // dcl_position v0
        (31u | (2u << 24)), 0x80000000u, 0xE00F0000u, // dcl_position o0
        (1u | (2u << 24)),  0xE00F0000u, 0x90E40000u, // mov o0, v0
        0x0000FFFFu,
    };
    const uint32_t ps0[] = {0xFFFF0300u, (1u | (2u << 24)), 0x800F0800u, 0xA0E40000u, 0x0000FFFFu};
    const uint32_t ps1[] = {0xFFFF0300u, (1u | (2u << 24)), 0x800F0800u, 0xA0E40001u, 0x0000FFFFu};

    NSMutableData *fxp = [NSMutableData data];
    AppendFXPShader(fxp, "BSVS", 1, vs0, sizeof(vs0) / 4);
    AppendFXPShader(fxp, "BSPS", 2, ps0, sizeof(ps0) / 4);
    AppendFXPShader(fxp, "BSPS", 3, ps1, sizeof(ps1) / 4);
    AppendFXPShader(fxp, "BSPS", 4, ps0, sizeof(ps0) / 4); // intentional duplicate

    NSArray<NSData *> *extracted = FNVShaderPrewarmExtractShadersFromFXP(fxp);
    CHECK(extracted.count == 4, "expected 4 extracted shaders, got %lu", (unsigned long)extracted.count);

    // Build a valid uncompressed BSA v104 holding shadersfx/shaders001.fxp
    const char folderStr[] = "shadersfx";
    const char fileStr[] = "shaders001.fxp";
    uint32_t folderNameBlockLen = 1 + (uint32_t)(sizeof(folderStr)); // len byte + chars + nul
    uint32_t fileNameBlockLen = (uint32_t)sizeof(fileStr);         // chars + nul
    uint32_t offsetToFileRecs = 36u + 16u;
    uint32_t offsetToData = offsetToFileRecs + folderNameBlockLen + 16u + fileNameBlockLen;

    NSMutableData *bsa = [NSMutableData data];
    [bsa appendBytes:"BSA\0" length:4];
    AppendLE32(bsa, 104);                    // version
    AppendLE32(bsa, 36);                     // offset
    AppendLE32(bsa, 0x3);                    // archiveFlags (dir+file names, uncompressed)
    AppendLE32(bsa, 1);                      // folderCount
    AppendLE32(bsa, 1);                      // fileCount
    AppendLE32(bsa, (uint32_t)sizeof(folderStr));
    AppendLE32(bsa, fileNameBlockLen);
    AppendLE32(bsa, 0);                      // fileFlags

    // FolderRecord (16 bytes)
    AppendLE64(bsa, 0x1122334455667788ULL);
    AppendLE32(bsa, 1);                      // fileCount
    AppendLE32(bsa, offsetToFileRecs + fileNameBlockLen);

    // Folder name block: length byte (including NUL) + "shadersfx\0"
    uint8_t flen = (uint8_t)sizeof(folderStr);
    [bsa appendBytes:&flen length:1];
    [bsa appendBytes:folderStr length:sizeof(folderStr)];

    // FileRecord (16 bytes)
    AppendLE64(bsa, 0x8877665544332211ULL);
    AppendLE32(bsa, (uint32_t)fxp.length);
    AppendLE32(bsa, offsetToData);

    // File name table
    [bsa appendBytes:fileStr length:sizeof(fileStr)];
    [bsa appendData:fxp];

    NSURL *bsaURL = [dataDir URLByAppendingPathComponent:@"Skyrim - Shaders.bsa"];
    CHECK([bsa writeToURL:bsaURL atomically:YES], "failed writing test shader BSA");

    CHECK(FNVShaderPrewarmHasShaderData(root), "HasShaderData should be YES");
    CHECK(!FNVShaderPrewarmIsReady(root), "IsReady should be NO before running");

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (dev) {
        CHECK(FNVShaderPrewarmNeedsRun(root), "NeedsRun should be YES with Metal device");

        volatile int preCancelled = 1;
        NSError *cancelErr = nil;
        BOOL cancelOK = FNVShaderPrewarmRun(root, &preCancelled, nil, &cancelErr);
        CHECK(!cancelOK && !FNVShaderPrewarmIsReady(root),
              "cancelled prewarm must return NO and leave marker incomplete");

        volatile int cancel = 0;
        __block NSUInteger lastTotal = 0;
        __block NSUInteger lastCompiled = 0;
        NSError *runErr = nil;
        BOOL ok = FNVShaderPrewarmRun(root, &cancel, ^(NSUInteger done, NSUInteger total, NSUInteger compiled, NSString *phase) {
            (void)done; (void)phase;
            if (total > 0) { lastTotal = total; lastCompiled = compiled; }
        }, &runErr);
        CHECK(ok, "FNVShaderPrewarmRun failed: %s", runErr.localizedDescription.UTF8String);
        CHECK(lastTotal == 3 && lastCompiled == 3,
              "expected 3 unique compiled shaders (dedup from 4), got %lu/%lu",
              (unsigned long)lastCompiled, (unsigned long)lastTotal);
        CHECK(FNVShaderPrewarmIsReady(root), "IsReady should be YES after completion");
        CHECK(!FNVShaderPrewarmNeedsRun(root), "NeedsRun should be NO after completion");

        // Compile one shader directly with exact d3d9_metal options to verify translation & options match
        SMInfo info;
        char err[256];
        CHECK(sm_reflect(ps1, sizeof(ps1) / 4, &info, err, sizeof(err)), "sm_reflect failed");
        info.depth_mask_in = 0;
        char *msl = sm_translate(ps1, sizeof(ps1) / 4, &info, NULL, 0, err, sizeof(err));
        CHECK(msl != NULL, "sm_translate failed");
        if (msl) {
            MTLCompileOptions *copts = [MTLCompileOptions new];
            if (@available(macOS 15.0, iOS 18.0, *)) copts.mathMode = MTLMathModeSafe;
            id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:msl] options:copts error:nil];
            free(msl);
            CHECK(lib != nil, "MTLDevice failed compiling translated ps1");
        }
    }

    unsetenv("FNV_SHADER_PREWARM_MARKER");
    [fm removeItemAtPath:markerPath error:NULL];
    [fm removeItemAtURL:root error:NULL];
}

#pragma mark - 9. Steam Credential RSA Crypto & Protobuf Parsing

static NSString *HexFromBytes(const uint8_t *b, size_t n) {
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

static size_t ReadDERLen(const uint8_t *b, size_t limit, size_t *pos) {
    if (*pos >= limit) return 0;
    uint8_t first = b[(*pos)++];
    if ((first & 0x80u) == 0) return first;
    size_t nbytes = first & 0x7Fu;
    if (nbytes == 0 || nbytes > sizeof(size_t) || *pos + nbytes > limit) return 0;
    size_t val = 0;
    for (size_t i = 0; i < nbytes; i++) val = (val << 8) | b[(*pos)++];
    return val;
}

static void TestSteamCredentialAuthCryptoAndProto(void) {
    NSDictionary *keyAttrs = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
        (__bridge id)kSecAttrKeySizeInBits: @2048,
    };
    CFErrorRef err = NULL;
    SecKeyRef privKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)keyAttrs, &err);
    CHECK(privKey != NULL, "SecKeyCreateRandomKey failed");
    if (!privKey) { if (err) CFRelease(err); return; }

    SecKeyRef pubKey = SecKeyCopyPublicKey(privKey);
    NSData *pkcs1Pub = CFBridgingRelease(SecKeyCopyExternalRepresentation(pubKey, NULL));
    CFRelease(pubKey);
    CHECK(pkcs1Pub.length > 260, "expected PKCS#1 RSA-2048 public key DER");

    // Extract modulus & exponent hex strings from PKCS#1 SEQUENCE { INTEGER mod, INTEGER exp }
    const uint8_t *b = (const uint8_t *)pkcs1Pub.bytes;
    size_t limit = pkcs1Pub.length, pos = 0;
    CHECK(b[pos++] == 0x30, "DER outer sequence missing");
    (void)ReadDERLen(b, limit, &pos);
    CHECK(pos < limit && b[pos++] == 0x02, "DER mod integer missing");
    size_t mlen = ReadDERLen(b, limit, &pos);
    NSString *modHex = HexFromBytes(b + pos, mlen);
    pos += mlen;
    CHECK(pos < limit && b[pos++] == 0x02, "DER exp integer missing");
    size_t elen = ReadDERLen(b, limit, &pos);
    NSString *expHex = HexFromBytes(b + pos, elen);

    NSData *rebuiltDER = FNVSteamBuildRSAPublicKeyDER(modHex, expHex);
    CHECK(rebuiltDER != nil, "FNVSteamBuildRSAPublicKeyDER returned nil");

    const char *samplePW = "Dovahkiin_Test#2026!";
    NSError *encErr = nil;
    NSString *cipherB64 = FNVSteamEncryptPasswordRSA((const uint8_t *)samplePW, strlen(samplePW),
                                                     modHex, expHex, &encErr);
    CHECK(cipherB64.length > 0, "FNVSteamEncryptPasswordRSA failed: %s", encErr.localizedDescription.UTF8String);
    if (cipherB64.length) {
        NSData *cipher = [[NSData alloc] initWithBase64EncodedString:cipherB64 options:0];
        NSData *plain = CFBridgingRelease(SecKeyCreateDecryptedData(privKey, kSecKeyAlgorithmRSAEncryptionPKCS1,
                                                                    (__bridge CFDataRef)cipher, NULL));
        CHECK(plain.length == strlen(samplePW) && memcmp(plain.bytes, samplePW, strlen(samplePW)) == 0,
              "RSA PKCS#1 decrypted password mismatch");
    }
    CFRelease(privKey);

    // Reject weak 512-bit (64-byte) modulus
    NSMutableString *weakMod = [NSMutableString stringWithCapacity:128];
    for (int i = 0; i < 64; i++) [weakMod appendString:@"ab"];
    CHECK(FNVSteamBuildRSAPublicKeyDER(weakMod, @"010001") == nil, "weak 512-bit RSA key must be rejected");
    NSError *weakErr = nil;
    CHECK(FNVSteamEncryptPasswordRSA((const uint8_t *)samplePW, strlen(samplePW), weakMod, @"010001", &weakErr) == nil,
          "encryption under weak RSA key must fail");

    // Synthetic CAuthentication_BeginAuthSessionViaCredentials_Response protobuf
    FNVPBEncoder c1, c2, rsp;
    fnv_pb_init(&c1);
    fnv_pb_write_varint(&c1, 1, FNVSteamGuardDeviceConfirmation);
    fnv_pb_init(&c2);
    fnv_pb_write_varint(&c2, 1, FNVSteamGuardEmailCode);
    fnv_pb_write_string(&c2, 2, "t***@example.com");

    uint8_t reqID[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    uint32_t ivBits = 0; float iv = 5.0f; memcpy(&ivBits, &iv, 4);
    fnv_pb_init(&rsp);
    fnv_pb_write_varint(&rsp, 1, 987654321ULL);
    fnv_pb_write_bytes(&rsp, 2, reqID, sizeof(reqID));
    fnv_pb_write_fixed32(&rsp, 3, ivBits);
    fnv_pb_write_bytes(&rsp, 4, c1.buf, c1.len);
    fnv_pb_write_bytes(&rsp, 4, c2.buf, c2.len);
    fnv_pb_write_varint(&rsp, 5, 76561198000000001ULL);
    NSData *rspData = [NSData dataWithBytes:rsp.buf length:rsp.len];
    fnv_pb_free(&c1); fnv_pb_free(&c2); fnv_pb_free(&rsp);

    FNVSteamCredentialSession *parsed = FNVSteamParseCredentialAuthResponse(rspData, NULL);
    CHECK(parsed != nil && parsed.clientID == 987654321ULL &&
          parsed.steamID == 76561198000000001ULL &&
          parsed.requestID.length == 8 &&
          parsed.allowedConfirmations.count == 2 &&
          parsed.allowedConfirmations[0].type == FNVSteamGuardDeviceConfirmation &&
          parsed.allowedConfirmations[1].type == FNVSteamGuardEmailCode &&
          [parsed.allowedConfirmations[1].associatedMessage isEqualToString:@"t***@example.com"],
          "credential auth response parsing mismatch");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "Usage: ios_launcher_test <fixture_dir>\n");
            return 2;
        }
        NSString *fixtureDir = [NSString stringWithUTF8String:argv[1]];
        TestProtobuf();
        TestVDF();
        TestChunksAndCrypto(fixtureDir);
        TestManifestParsing(fixtureDir);
        TestSteamStubUnpacker(fixtureDir);
        TestLauncherInspectionAndUI(fixtureDir);
        TestSteamCloudSelectionAndProto();
        TestSaveManager();
        TestShaderPrewarm(fixtureDir);
        TestSteamCredentialAuthCryptoAndProto();
    }
    if (failures) {
        printf("ios_launcher_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("ios_launcher_test: all checks passed\n");
    return 0;
}
