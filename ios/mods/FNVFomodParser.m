#import "FNVFomodParser.h"

static BOOL EvaluateDeps(NSArray<FNVFomodFlagDep *> *deps, BOOL operatorAnd, NSDictionary<NSString *, NSString *> *flags) {
    if (deps.count == 0) return YES;
    if (operatorAnd) {
        for (FNVFomodFlagDep *d in deps) {
            NSString *actual = flags[d.flagName] ?: @"";
            if (![actual isEqualToString:d.value]) return NO;
        }
        return YES;
    } else {
        for (FNVFomodFlagDep *d in deps) {
            NSString *actual = flags[d.flagName] ?: @"";
            if ([actual isEqualToString:d.value]) return YES;
        }
        return NO;
    }
}

@implementation FNVFomodFileSpec
@end

@implementation FNVFomodFlagDep
@end

@implementation FNVFomodPlugin
@end

@implementation FNVFomodGroup
@end

@implementation FNVFomodStep
- (BOOL)isVisibleForFlags:(NSDictionary<NSString *, NSString *> *)flags {
    return EvaluateDeps(self.visibleDeps, self.visibleOperatorAnd, flags);
}
@end

@implementation FNVFomodConditionalPattern
- (BOOL)matchesFlags:(NSDictionary<NSString *, NSString *> *)flags {
    return EvaluateDeps(self.deps, self.operatorAnd, flags);
}
@end

@interface FNVFomodXMLDelegate : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) FNVFomodConfig *config;
@property (nonatomic, strong) NSMutableString *textBuf;
@property (nonatomic, strong) NSMutableArray<NSString *> *stack;

@property (nonatomic, strong) NSMutableArray<FNVFomodFileSpec *> *requiredFiles;
@property (nonatomic, strong) NSMutableArray<FNVFomodStep *> *steps;
@property (nonatomic, strong) NSMutableArray<FNVFomodConditionalPattern *> *patterns;

@property (nonatomic, strong, nullable) FNVFomodStep *curStep;
@property (nonatomic, strong, nullable) NSMutableArray<FNVFomodFlagDep *> *curVisibleDeps;
@property (nonatomic, strong, nullable) NSMutableArray<FNVFomodGroup *> *curGroups;
@property (nonatomic, strong, nullable) FNVFomodGroup *curGroup;
@property (nonatomic, strong, nullable) NSMutableArray<FNVFomodPlugin *> *curPlugins;
@property (nonatomic, strong, nullable) FNVFomodPlugin *curPlugin;
@property (nonatomic, strong, nullable) NSMutableArray<FNVFomodFileSpec *> *curFileList;
@property (nonatomic, strong, nullable) NSMutableDictionary<NSString *, NSString *> *curCondFlags;
@property (nonatomic, copy, nullable) NSString *curFlagName;
@property (nonatomic, strong, nullable) FNVFomodConditionalPattern *curPattern;
@property (nonatomic, strong, nullable) NSMutableArray<FNVFomodFlagDep *> *curPatternDeps;
@property (nonatomic) BOOL inVisible;
@property (nonatomic) BOOL inPatternDeps;
@property (nonatomic) BOOL inDependencyType;
@property (nonatomic, strong, nullable) NSError *parseError;
@end

@implementation FNVFomodXMLDelegate

- (instancetype)initWithRootPrefix:(NSString *)rootPrefix {
    self = [super init];
    if (self) {
        _config = [FNVFomodConfig new];
        _config.moduleName = @"Mod";
        _config.fomodRootPrefix = rootPrefix ?: @"";
        _textBuf = [NSMutableString string];
        _stack = [NSMutableArray array];
        _requiredFiles = [NSMutableArray array];
        _steps = [NSMutableArray array];
        _patterns = [NSMutableArray array];
    }
    return self;
}

static FNVFomodGroupType ParseGroupType(NSString *s) {
    if ([s isEqualToString:@"SelectExactlyOne"]) return FNVFomodGroupSelectExactlyOne;
    if ([s isEqualToString:@"SelectAtMostOne"]) return FNVFomodGroupSelectAtMostOne;
    if ([s isEqualToString:@"SelectAtLeastOne"]) return FNVFomodGroupSelectAtLeastOne;
    if ([s isEqualToString:@"SelectAll"]) return FNVFomodGroupSelectAll;
    return FNVFomodGroupSelectAny;
}

static BOOL ParseTypeRecommended(NSString *name) {
    return [name isEqualToString:@"Recommended"];
}

static BOOL ParseTypeRequired(NSString *name) {
    return [name isEqualToString:@"Required"];
}

- (void)parser:(NSXMLParser *)parser
didStartElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName
    attributes:(NSDictionary<NSString *, NSString *> *)attrs {
    (void)parser; (void)namespaceURI; (void)qName;
    [self.stack addObject:elementName];
    [self.textBuf setString:@""];

    if ([elementName isEqualToString:@"moduleImage"]) {
        NSString *p = attrs[@"path"];
        if (p.length) self.config.moduleImagePath = p;
    } else if ([elementName isEqualToString:@"requiredInstallFiles"]) {
        self.curFileList = self.requiredFiles;
    } else if ([elementName isEqualToString:@"installStep"]) {
        self.curStep = [FNVFomodStep new];
        self.curStep.name = attrs[@"name"] ?: @"Options";
        self.curStep.visibleOperatorAnd = YES;
        self.curGroups = [NSMutableArray array];
    } else if ([elementName isEqualToString:@"visible"] && self.curStep) {
        self.inVisible = YES;
        self.curVisibleDeps = [NSMutableArray array];
    } else if ([elementName isEqualToString:@"dependencies"]) {
        NSString *op = attrs[@"operator"];
        BOOL isAnd = !op.length || [op caseInsensitiveCompare:@"And"] == NSOrderedSame;
        if (self.inVisible && self.curStep) {
            self.curStep.visibleOperatorAnd = isAnd;
        } else if (self.inPatternDeps && self.curPattern) {
            self.curPattern.operatorAnd = isAnd;
        }
    } else if ([elementName isEqualToString:@"flagDependency"]) {
        FNVFomodFlagDep *dep = [FNVFomodFlagDep new];
        dep.flagName = attrs[@"flag"] ?: @"";
        dep.value = attrs[@"value"] ?: @"";
        if (dep.flagName.length) {
            if (self.inVisible) [self.curVisibleDeps addObject:dep];
            else if (self.inPatternDeps) [self.curPatternDeps addObject:dep];
        }
    } else if ([elementName isEqualToString:@"group"] && self.curStep) {
        self.curGroup = [FNVFomodGroup new];
        self.curGroup.name = attrs[@"name"] ?: @"Group";
        self.curGroup.type = ParseGroupType(attrs[@"type"]);
        self.curPlugins = [NSMutableArray array];
    } else if ([elementName isEqualToString:@"plugin"] && self.curGroup) {
        self.curPlugin = [FNVFomodPlugin new];
        self.curPlugin.name = attrs[@"name"] ?: @"Option";
        self.curPlugin.descriptionText = @"";
        self.curCondFlags = [NSMutableDictionary dictionary];
    } else if ([elementName isEqualToString:@"image"] && self.curPlugin) {
        NSString *p = attrs[@"path"];
        if (p.length) self.curPlugin.imagePath = p;
    } else if ([elementName isEqualToString:@"files"] && self.curPlugin) {
        self.curFileList = [NSMutableArray array];
    } else if ([elementName isEqualToString:@"flag"] && self.curPlugin) {
        self.curFlagName = attrs[@"name"];
    } else if ([elementName isEqualToString:@"dependencyType"] && self.curPlugin) {
        self.inDependencyType = YES;
    } else if ([elementName isEqualToString:@"type"] && self.curPlugin && !self.inDependencyType) {
        NSString *t = attrs[@"name"] ?: @"Optional";
        self.curPlugin.isRecommended = ParseTypeRecommended(t);
        self.curPlugin.isRequired = ParseTypeRequired(t);
    } else if ([elementName isEqualToString:@"defaultType"] && self.curPlugin && self.inDependencyType) {
        NSString *t = attrs[@"name"] ?: @"Optional";
        self.curPlugin.isRecommended = ParseTypeRecommended(t);
        self.curPlugin.isRequired = ParseTypeRequired(t);
    } else if ([elementName isEqualToString:@"pattern"] && [self.stack containsObject:@"conditionalFileInstalls"]) {
        self.curPattern = [FNVFomodConditionalPattern new];
        self.curPattern.operatorAnd = YES;
        self.curPatternDeps = [NSMutableArray array];
        self.inPatternDeps = YES;
    } else if ([elementName isEqualToString:@"files"] && self.curPattern) {
        self.inPatternDeps = NO;
        self.curFileList = [NSMutableArray array];
    } else if (([elementName isEqualToString:@"file"] || [elementName isEqualToString:@"folder"]) && self.curFileList) {
        NSString *src = attrs[@"source"];
        if (src) {
            FNVFomodFileSpec *fs = [FNVFomodFileSpec new];
            fs.source = src;
            fs.destination = attrs[@"destination"] ?: @"";
            fs.isFolder = [elementName isEqualToString:@"folder"];
            fs.priority = attrs[@"priority"] ? [attrs[@"priority"] integerValue] : 0;
            [self.curFileList addObject:fs];
        }
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    (void)parser;
    if (string.length) [self.textBuf appendString:string];
}

- (void)parser:(NSXMLParser *)parser
 didEndElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName {
    (void)parser; (void)namespaceURI; (void)qName;
    NSString *trimmed = [self.textBuf stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];

    if ([elementName isEqualToString:@"moduleName"] && trimmed.length) {
        self.config.moduleName = trimmed;
    } else if ([elementName isEqualToString:@"requiredInstallFiles"]) {
        self.config.requiredInstallFiles = [self.requiredFiles copy];
        self.curFileList = nil;
    } else if ([elementName isEqualToString:@"visible"] && self.curStep) {
        self.curStep.visibleDeps = [self.curVisibleDeps copy];
        self.curVisibleDeps = nil;
        self.inVisible = NO;
    } else if ([elementName isEqualToString:@"description"] && self.curPlugin) {
        self.curPlugin.descriptionText = trimmed ?: @"";
    } else if ([elementName isEqualToString:@"flag"] && self.curPlugin && self.curFlagName.length) {
        self.curCondFlags[self.curFlagName] = trimmed ?: @"";
        self.curFlagName = nil;
    } else if ([elementName isEqualToString:@"files"] && self.curPlugin) {
        self.curPlugin.files = [self.curFileList copy];
        self.curFileList = nil;
    } else if ([elementName isEqualToString:@"dependencyType"]) {
        self.inDependencyType = NO;
    } else if ([elementName isEqualToString:@"plugin"] && self.curPlugin) {
        if (!self.curPlugin.files) self.curPlugin.files = @[];
        self.curPlugin.conditionFlags = [self.curCondFlags copy];
        [self.curPlugins addObject:self.curPlugin];
        self.curPlugin = nil;
        self.curCondFlags = nil;
    } else if ([elementName isEqualToString:@"group"] && self.curGroup) {
        self.curGroup.plugins = [self.curPlugins copy];
        [self.curGroups addObject:self.curGroup];
        self.curGroup = nil;
        self.curPlugins = nil;
    } else if ([elementName isEqualToString:@"installStep"] && self.curStep) {
        self.curStep.groups = [self.curGroups copy];
        if (!self.curStep.visibleDeps) self.curStep.visibleDeps = @[];
        [self.steps addObject:self.curStep];
        self.curStep = nil;
        self.curGroups = nil;
    } else if ([elementName isEqualToString:@"files"] && self.curPattern) {
        self.curPattern.files = [self.curFileList copy];
        self.curFileList = nil;
    } else if ([elementName isEqualToString:@"pattern"] && self.curPattern) {
        self.curPattern.deps = [self.curPatternDeps copy];
        if (!self.curPattern.files) self.curPattern.files = @[];
        [self.patterns addObject:self.curPattern];
        self.curPattern = nil;
        self.curPatternDeps = nil;
        self.inPatternDeps = NO;
    }

    if (self.stack.count) [self.stack removeLastObject];
    [self.textBuf setString:@""];
}

- (void)parser:(NSXMLParser *)parser parseErrorOccurred:(NSError *)parseError {
    (void)parser;
    self.parseError = parseError;
}

@end

@implementation FNVFomodConfig

+ (nullable NSString *)findModuleConfigEntryInEntries:(NSArray<FNVModArchiveEntry *> *)entries
                                        outRootPrefix:(NSString * _Nullable * _Nullable)outRootPrefix {
    for (FNVModArchiveEntry *e in entries) {
        if (e.isDirectory) continue;
        NSString *norm = e.path;
        NSArray<NSString *> *parts = [norm componentsSeparatedByString:@"/"];
        if (parts.count == 2 &&
            [parts[0] caseInsensitiveCompare:@"fomod"] == NSOrderedSame &&
            [parts[1] caseInsensitiveCompare:@"ModuleConfig.xml"] == NSOrderedSame) {
            if (outRootPrefix) *outRootPrefix = @"";
            return norm;
        }
        if (parts.count == 3 &&
            [parts[1] caseInsensitiveCompare:@"fomod"] == NSOrderedSame &&
            [parts[2] caseInsensitiveCompare:@"ModuleConfig.xml"] == NSOrderedSame) {
            if (outRootPrefix) *outRootPrefix = [parts[0] stringByAppendingString:@"/"];
            return norm;
        }
    }
    return nil;
}

+ (nullable FNVFomodConfig *)parseModuleConfigXML:(NSData *)xmlData
                                       rootPrefix:(NSString *)rootPrefix
                                            error:(NSError **)error {
    if (!xmlData.length) {
        if (error) {
            *error = [NSError errorWithDomain:@"FNVFomodParser"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"Empty FOMOD ModuleConfig.xml."}];
        }
        return nil;
    }
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:xmlData];
    FNVFomodXMLDelegate *del = [[FNVFomodXMLDelegate alloc] initWithRootPrefix:rootPrefix];
    parser.delegate = del;
    if (![parser parse] || del.parseError) {
        if (error) {
            *error = del.parseError ?: parser.parserError ?: [NSError errorWithDomain:@"FNVFomodParser"
                                                                                code:2
                                                                            userInfo:@{NSLocalizedDescriptionKey: @"Failed to parse FOMOD ModuleConfig.xml."}];
        }
        return nil;
    }
    del.config.requiredInstallFiles = [del.requiredFiles copy];
    del.config.steps = [del.steps copy];
    del.config.conditionalPatterns = [del.patterns copy];
    return del.config;
}

- (NSArray<FNVFomodStep *> *)visibleStepsForFlags:(NSDictionary<NSString *, NSString *> *)flags {
    NSMutableArray<FNVFomodStep *> *out = [NSMutableArray array];
    for (FNVFomodStep *step in self.steps) {
        if ([step isVisibleForFlags:flags]) [out addObject:step];
    }
    return out;
}

static NSString *CleanDataRelativeDestination(NSString *rawDest) {
    if (!rawDest.length) return @"";
    NSString *s = [rawDest stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    while ([s hasPrefix:@"./"]) s = [s substringFromIndex:2];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    if (!s.length || [s isEqualToString:@"."]) return @"";
    if ([s caseInsensitiveCompare:@"Data"] == NSOrderedSame) return @"";
    if (s.length > 5 && [[s substringToIndex:5] caseInsensitiveCompare:@"Data/"] == NSOrderedSame) {
        s = [s substringFromIndex:5];
    }
    return [FNVModArchive normalizedSafeRelativePath:s];
}

static NSString *NormalizeArchiveLookupPath(NSString *raw) {
    return [FNVModArchive normalizedSafeRelativePath:raw] ?: @"";
}

- (nullable NSString *)resolveArchiveImagePath:(nullable NSString *)imagePath
                                       entries:(NSArray<FNVModArchiveEntry *> *)entries {
    if (!imagePath.length) return nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *clean = NormalizeArchiveLookupPath(imagePath);
    if (self.fomodRootPrefix.length && clean.length) {
        [candidates addObject:[self.fomodRootPrefix stringByAppendingString:clean]];
    }
    if (clean.length) [candidates addObject:clean];

    for (NSString *cand in candidates) {
        for (FNVModArchiveEntry *e in entries) {
            if (!e.isDirectory && [e.path caseInsensitiveCompare:cand] == NSOrderedSame) {
                return e.path;
            }
        }
    }
    return nil;
}

- (NSDictionary<NSString *, NSString *> *)resolveArchivePathMapForSelectedPlugins:(NSArray<FNVFomodPlugin *> *)selected
                                                                          entries:(NSArray<FNVModArchiveEntry *> *)entries {
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    NSMutableArray<FNVFomodFileSpec *> *allSpecs = [NSMutableArray array];
    if (self.requiredInstallFiles.count) {
        [allSpecs addObjectsFromArray:self.requiredInstallFiles];
    }
    for (FNVFomodPlugin *p in selected) {
        [p.conditionFlags enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
            (void)stop;
            flags[k] = v;
        }];
        if (p.files.count) [allSpecs addObjectsFromArray:p.files];
    }
    for (FNVFomodConditionalPattern *pat in self.conditionalPatterns) {
        if ([pat matchesFlags:flags] && pat.files.count) {
            [allSpecs addObjectsFromArray:pat.files];
        }
    }

    [allSpecs sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(FNVFomodFileSpec *a, FNVFomodFileSpec *b) {
        if (a.priority < b.priority) return NSOrderedAscending;
        if (a.priority > b.priority) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    // Build case-insensitive lookup of non-directory archive entries.
    NSMutableDictionary<NSString *, NSString *> *lowerToOriginal = [NSMutableDictionary dictionaryWithCapacity:entries.count];
    for (FNVModArchiveEntry *e in entries) {
        if (!e.isDirectory) {
            lowerToOriginal[e.path.lowercaseString] = e.path;
        }
    }

    // Resolve conflicts before extraction. Archive order is independent of
    // FOMOD priority. Equal priorities follow the declared selection order.
    NSMutableDictionary<NSString *, NSString *> *outMap = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *winner = [NSMutableDictionary dictionary];
    void (^assign)(NSString *, NSString *) = ^(NSString *source, NSString *target) {
        NSString *previousTarget = outMap[source];
        if (previousTarget) [winner removeObjectForKey:previousTarget.lowercaseString];
        NSString *displaced = winner[target.lowercaseString];
        if (displaced) [outMap removeObjectForKey:displaced];
        outMap[source] = target;
        winner[target.lowercaseString] = source;
    };
    for (FNVFomodFileSpec *spec in allSpecs) {
        NSString *srcNorm = NormalizeArchiveLookupPath(spec.source);
        NSString *destClean = CleanDataRelativeDestination(spec.destination);
        // Never reinterpret a malformed source or destination as the root.
        if (!destClean || (!srcNorm.length && (!spec.isFolder ||
            ![@[@"", @".", @"./", @".\\", @"/", @"\\"] containsObject:spec.source]))) return @{};

        NSMutableArray<NSString *> *srcCandidates = [NSMutableArray array];
        if (self.fomodRootPrefix.length) {
            NSString *prefixed = srcNorm.length ? [self.fomodRootPrefix stringByAppendingString:srcNorm]
                                                : [self.fomodRootPrefix substringToIndex:self.fomodRootPrefix.length - 1];
            [srcCandidates addObject:prefixed];
        }
        [srcCandidates addObject:srcNorm];

        if (!spec.isFolder && srcNorm.length) {
            NSString *matchedOriginal = nil;
            for (NSString *cand in srcCandidates) {
                matchedOriginal = lowerToOriginal[cand.lowercaseString];
                if (matchedOriginal) break;
            }
            if (matchedOriginal) {
                NSString *target = destClean.length ? destClean : srcNorm.lastPathComponent;
                if (target.length) {
                    assign(matchedOriginal.lowercaseString, target);
                }
                continue;
            }
        }

        // Handle <folder> (or <file> whose source actually points to a directory).
        NSString *prefixMatched = nil;
        NSString *prefixLower = nil;
        for (NSString *cand in srcCandidates) {
            NSString *pl = cand.length ? [cand.lowercaseString stringByAppendingString:@"/"] : @"";
            for (NSString *ek in lowerToOriginal) {
                if (!pl.length || [ek hasPrefix:pl]) {
                    prefixMatched = cand;
                    prefixLower = pl;
                    break;
                }
            }
            if (prefixLower != nil) break;
        }
        if (prefixLower == nil) continue;
        NSUInteger n = [prefixMatched componentsSeparatedByString:@"/"].count;
        for (NSString *ek in lowerToOriginal) {
            if (prefixLower.length && ![ek hasPrefix:prefixLower]) continue;
            NSString *orig = lowerToOriginal[ek];
            // Unicode lowercase conversion can change the number of characters.
            // Slice the original by components, never by the folded byte count.
            NSString *rel = orig;
            if (prefixLower.length) {
                NSArray<NSString *> *parts = [orig componentsSeparatedByString:@"/"];
                if (parts.count <= n) continue;
                rel = [[parts subarrayWithRange:NSMakeRange(n, parts.count - n)] componentsJoinedByString:@"/"];
            }
            if ([rel.lowercaseString hasPrefix:@"fomod/"]) continue;
            NSString *relClean = CleanDataRelativeDestination(rel);
            if (!relClean.length) continue;
            NSString *target = destClean.length ? [destClean stringByAppendingPathComponent:relClean] : relClean;
            assign(ek, target);
        }
    }

    return outMap;
}

@end
