#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^FNVShaderPrewarmProgress)(NSUInteger done, NSUInteger total, NSUInteger compiled, NSString *phase);

// Extracts valid DX9 vertex/pixel shader bytecode blobs (BSVS/BSPS headers) from an .fxp file.
NSArray<NSData *> *FNVShaderPrewarmExtractShadersFromFXP(NSData *fxpData);

// YES if Data/ holds at least one shader BSA (*shader*.bsa) or loose .fxp under Data/shadersfx.
BOOL FNVShaderPrewarmHasShaderData(NSURL * _Nullable gameRoot);

// YES if the cache marker matches the current OS build and game shader archive fingerprint.
BOOL FNVShaderPrewarmIsReady(NSURL * _Nullable gameRoot);

// YES if Metal is available, shader data exists, and one-time precompilation has not completed yet.
BOOL FNVShaderPrewarmNeedsRun(NSURL * _Nullable gameRoot);

// Translates and compiles unique DX9 shaders into Metal's on-disk source cache across 1–4 worker
// threads, selected from the launch-time CPU and thermal state. Returns YES on full completion; returns NO without marking complete if cancelled or errored.
BOOL FNVShaderPrewarmRun(NSURL *gameRoot,
                         volatile int * _Nullable cancelFlag,
                         FNVShaderPrewarmProgress _Nullable progress,
                         NSError **error);

NS_ASSUME_NONNULL_END
