#import "FNVFomodWizardViewController.h"

static UIColor *WizardBgColor(void) { return [UIColor colorWithRed:0.043 green:0.059 blue:0.090 alpha:1.0]; }
static UIColor *WizardCardColor(void) { return [UIColor colorWithRed:0.082 green:0.106 blue:0.157 alpha:1.0]; }
static UIColor *WizardGoldColor(void) { return [UIColor colorWithRed:0.831 green:0.620 blue:0.302 alpha:1.0]; }

@interface FNVFomodWizardViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) FNVFomodConfig *config;
@property (nonatomic, copy) NSURL *archiveURL;
@property (nonatomic, copy) NSArray<FNVModArchiveEntry *> *entries;
@property (nonatomic, copy) void (^completion)(NSDictionary<NSString *, NSString *> * _Nullable, NSString * _Nullable);

@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet<NSNumber *> *> *selectionsByGroupKey;
@property (nonatomic, strong) NSArray<FNVFomodStep *> *visibleSteps;
@property (nonatomic) NSUInteger currentVisibleIdx;
@property (nonatomic, strong, nullable) FNVFomodPlugin *focusedPlugin;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *imageCache;

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *stepLabel;
@property (nonatomic, strong) UIImageView *previewImageView;
@property (nonatomic, strong) UITextView *descriptionView;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UIButton *nextButton;
@end

@implementation FNVFomodWizardViewController

- (instancetype)initWithConfig:(FNVFomodConfig *)config
                    archiveURL:(NSURL *)archiveURL
                       entries:(NSArray<FNVModArchiveEntry *> *)entries
                    completion:(void (^)(NSDictionary<NSString *, NSString *> * _Nullable, NSString * _Nullable))completion {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _config = config;
        _archiveURL = [archiveURL copy];
        _entries = [entries copy];
        _completion = [completion copy];
        _selectionsByGroupKey = [NSMutableDictionary dictionary];
        _imageCache = [NSMutableDictionary dictionary];
        [self seedDefaultSelections];
    }
    return self;
}

+ (NSString *)keyForStep:(FNVFomodStep *)step groupIdx:(NSUInteger)gIdx {
    return [NSString stringWithFormat:@"%p#%lu", (__bridge void *)step, (unsigned long)gIdx];
}

- (void)seedDefaultSelections {
    for (FNVFomodStep *step in self.config.steps) {
        [step.groups enumerateObjectsUsingBlock:^(FNVFomodGroup *group, NSUInteger gIdx, BOOL *stop) {
            (void)stop;
            NSString *k = [FNVFomodWizardViewController keyForStep:step groupIdx:gIdx];
            NSMutableSet<NSNumber *> *sel = [NSMutableSet set];
            [group.plugins enumerateObjectsUsingBlock:^(FNVFomodPlugin *p, NSUInteger pIdx, BOOL *stop2) {
                (void)stop2;
                if (group.type == FNVFomodGroupSelectAll || p.isRequired) {
                    [sel addObject:@(pIdx)];
                } else if (p.isRecommended) {
                    if (group.type == FNVFomodGroupSelectExactlyOne || group.type == FNVFomodGroupSelectAtMostOne) {
                        if (sel.count == 0) [sel addObject:@(pIdx)];
                    } else {
                        [sel addObject:@(pIdx)];
                    }
                }
            }];
            if ((group.type == FNVFomodGroupSelectExactlyOne || group.type == FNVFomodGroupSelectAtLeastOne) &&
                sel.count == 0 && group.plugins.count > 0) {
                [sel addObject:@0];
            }
            self.selectionsByGroupKey[k] = sel;
        }];
    }
}

- (NSDictionary<NSString *, NSString *> *)flagsUpToVisibleStep:(NSUInteger)limitStepExclusive {
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < MIN(limitStepExclusive, self.config.steps.count); i++) {
        FNVFomodStep *step = self.config.steps[i];
        if (![step isVisibleForFlags:flags]) continue;
        [step.groups enumerateObjectsUsingBlock:^(FNVFomodGroup *g, NSUInteger gIdx, BOOL *stop) {
            (void)stop;
            NSSet<NSNumber *> *sel = self.selectionsByGroupKey[[FNVFomodWizardViewController keyForStep:step groupIdx:gIdx]];
            for (NSNumber *pIdx in [sel.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
                if (pIdx.unsignedIntegerValue < g.plugins.count) {
                    FNVFomodPlugin *p = g.plugins[pIdx.unsignedIntegerValue];
                    [p.conditionFlags enumerateKeysAndObjectsUsingBlock:^(NSString *fn, NSString *fv, BOOL *s2) {
                        (void)s2;
                        flags[fn] = fv;
                    }];
                }
            }
        }];
    }
    return flags;
}

- (void)recomputeVisibleSteps {
    NSMutableArray<FNVFomodStep *> *vis = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (FNVFomodStep *step in self.config.steps) {
        if (![step isVisibleForFlags:flags]) continue;
        [vis addObject:step];
        [step.groups enumerateObjectsUsingBlock:^(FNVFomodGroup *g, NSUInteger gIdx, BOOL *stop) {
            (void)stop;
            NSSet<NSNumber *> *sel = self.selectionsByGroupKey[[FNVFomodWizardViewController keyForStep:step groupIdx:gIdx]];
            for (NSNumber *pIdx in [sel.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
                if (pIdx.unsignedIntegerValue < g.plugins.count) {
                    FNVFomodPlugin *p = g.plugins[pIdx.unsignedIntegerValue];
                    [p.conditionFlags enumerateKeysAndObjectsUsingBlock:^(NSString *fn, NSString *fv, BOOL *s2) {
                        (void)s2;
                        flags[fn] = fv;
                    }];
                }
            }
        }];
    }
    self.visibleSteps = [vis copy];
    if (self.currentVisibleIdx >= self.visibleSteps.count && self.visibleSteps.count > 0) {
        self.currentVisibleIdx = self.visibleSteps.count - 1;
    }
}

- (nullable FNVFomodStep *)currentStep {
    if (self.currentVisibleIdx < self.visibleSteps.count) {
        return self.visibleSteps[self.currentVisibleIdx];
    }
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = WizardBgColor();
    self.title = self.config.moduleName.length ? self.config.moduleName : @"Mod Installer";

    UINavigationBarAppearance *navApp = [[UINavigationBarAppearance alloc] init];
    [navApp configureWithOpaqueBackground];
    navApp.backgroundColor = WizardBgColor();
    navApp.titleTextAttributes = @{NSForegroundColorAttributeName: UIColor.whiteColor};
    self.navigationController.navigationBar.standardAppearance = navApp;
    self.navigationController.navigationBar.scrollEdgeAppearance = navApp;
    self.navigationController.navigationBar.tintColor = WizardGoldColor();

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self
                                                      action:@selector(cancelTapped)];

    [self recomputeVisibleSteps];
    [self buildUI];
    [self refreshStepUI];
}

- (void)buildUI {
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    BOOL compact = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone);

    self.stepLabel = [UILabel new];
    self.stepLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.stepLabel.font = [UIFont systemFontOfSize:(compact ? 14 : 16) weight:UIFontWeightSemibold];
    self.stepLabel.textColor = WizardGoldColor();
    [self.view addSubview:self.stepLabel];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.backgroundColor = WizardBgColor();
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];

    UIView *previewCard = [UIView new];
    previewCard.translatesAutoresizingMaskIntoConstraints = NO;
    previewCard.backgroundColor = WizardCardColor();
    previewCard.layer.cornerRadius = 14;
    previewCard.layer.borderWidth = 1.0;
    previewCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
    [self.view addSubview:previewCard];

    self.previewImageView = [UIImageView new];
    self.previewImageView.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewImageView.contentMode = UIViewContentModeScaleAspectFit;
    self.previewImageView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.30];
    self.previewImageView.layer.cornerRadius = 10;
    self.previewImageView.clipsToBounds = YES;
    [previewCard addSubview:self.previewImageView];

    self.descriptionView = [UITextView new];
    self.descriptionView.translatesAutoresizingMaskIntoConstraints = NO;
    self.descriptionView.backgroundColor = UIColor.clearColor;
    self.descriptionView.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.descriptionView.font = [UIFont systemFontOfSize:(compact ? 13 : 14) weight:UIFontWeightRegular];
    self.descriptionView.editable = NO;
    [previewCard addSubview:self.descriptionView];

    UIButtonConfiguration *backCfg = [UIButtonConfiguration filledButtonConfiguration];
    backCfg.title = @"Back";
    backCfg.baseBackgroundColor = WizardCardColor();
    backCfg.baseForegroundColor = UIColor.whiteColor;
    backCfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    self.backButton = [UIButton buttonWithConfiguration:backCfg primaryAction:nil];
    self.backButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.backButton addTarget:self action:@selector(backTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButtonConfiguration *nextCfg = [UIButtonConfiguration filledButtonConfiguration];
    nextCfg.title = @"Next";
    nextCfg.baseBackgroundColor = WizardGoldColor();
    nextCfg.baseForegroundColor = UIColor.blackColor;
    nextCfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    self.nextButton = [UIButton buttonWithConfiguration:nextCfg primaryAction:nil];
    self.nextButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.nextButton addTarget:self action:@selector(nextTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *footer = [[UIStackView alloc] initWithArrangedSubviews:@[self.backButton, self.nextButton]];
    footer.translatesAutoresizingMaskIntoConstraints = NO;
    footer.axis = UILayoutConstraintAxisHorizontal;
    footer.spacing = 12;
    footer.distribution = UIStackViewDistributionFillEqually;
    [self.view addSubview:footer];

    CGFloat pad = compact ? 10 : 16;
    CGFloat imgH = compact ? 110 : 190;
    [NSLayoutConstraint activateConstraints:@[
        [self.stepLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.stepLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:pad],
        [self.stepLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-pad],

        [footer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [footer.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:pad],
        [footer.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-pad],
        [footer.heightAnchor constraintEqualToConstant:(compact ? 40 : 46)],

        [self.tableView.topAnchor constraintEqualToAnchor:self.stepLabel.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:pad],
        [self.tableView.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-10],
        [self.tableView.widthAnchor constraintEqualToAnchor:safe.widthAnchor multiplier:0.54 constant:-pad],

        [previewCard.topAnchor constraintEqualToAnchor:self.tableView.topAnchor],
        [previewCard.leadingAnchor constraintEqualToAnchor:self.tableView.trailingAnchor constant:12],
        [previewCard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-pad],
        [previewCard.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-10],

        [self.previewImageView.topAnchor constraintEqualToAnchor:previewCard.topAnchor constant:10],
        [self.previewImageView.leadingAnchor constraintEqualToAnchor:previewCard.leadingAnchor constant:10],
        [self.previewImageView.trailingAnchor constraintEqualToAnchor:previewCard.trailingAnchor constant:-10],
        [self.previewImageView.heightAnchor constraintEqualToConstant:imgH],

        [self.descriptionView.topAnchor constraintEqualToAnchor:self.previewImageView.bottomAnchor constant:8],
        [self.descriptionView.leadingAnchor constraintEqualToAnchor:previewCard.leadingAnchor constant:10],
        [self.descriptionView.trailingAnchor constraintEqualToAnchor:previewCard.trailingAnchor constant:-10],
        [self.descriptionView.bottomAnchor constraintEqualToAnchor:previewCard.bottomAnchor constant:-10],
    ]];
}

- (void)refreshStepUI {
    FNVFomodStep *step = [self currentStep];
    if (!step) {
        self.stepLabel.text = @"Ready to Install";
        self.backButton.enabled = NO;
        UIButtonConfiguration *cfg = self.nextButton.configuration;
        cfg.title = @"Install";
        self.nextButton.configuration = cfg;
        [self updatePreviewForPlugin:nil];
        [self.tableView reloadData];
        return;
    }
    self.stepLabel.text = [NSString stringWithFormat:@"Step %lu of %lu — %@",
                           (unsigned long)(self.currentVisibleIdx + 1),
                           (unsigned long)self.visibleSteps.count,
                           step.name];
    self.backButton.enabled = (self.currentVisibleIdx > 0);
    BOOL isLast = (self.currentVisibleIdx + 1 >= self.visibleSteps.count);
    UIButtonConfiguration *cfg = self.nextButton.configuration;
    cfg.title = isLast ? @"Install" : @"Next";
    self.nextButton.configuration = cfg;

    // Pick initial focused plugin for preview
    FNVFomodPlugin *firstSelected = nil;
    if (step.groups.count > 0) {
        FNVFomodGroup *g0 = step.groups[0];
        NSSet<NSNumber *> *sel = self.selectionsByGroupKey[[FNVFomodWizardViewController keyForStep:step groupIdx:0]];
        NSNumber *first = sel.anyObject;
        if (first && first.unsignedIntegerValue < g0.plugins.count) {
            firstSelected = g0.plugins[first.unsignedIntegerValue];
        } else {
            firstSelected = g0.plugins.firstObject;
        }
    }
    [self updatePreviewForPlugin:firstSelected];
    [self.tableView reloadData];
}

- (void)updatePreviewForPlugin:(nullable FNVFomodPlugin *)plugin {
    self.focusedPlugin = plugin;
    NSString *desc = plugin.descriptionText.length ? plugin.descriptionText : (plugin ? plugin.name : @"Tap an option to view details.");
    self.descriptionView.text = desc;

    NSString *imgPath = plugin.imagePath ?: self.config.moduleImagePath;
    NSString *resolved = [self.config resolveArchiveImagePath:imgPath entries:self.entries];
    if (!resolved.length) {
        self.previewImageView.image = [UIImage systemImageNamed:@"photo"];
        self.previewImageView.tintColor = [UIColor colorWithWhite:0.45 alpha:1.0];
        self.previewImageView.contentMode = UIViewContentModeCenter;
        return;
    }

    UIImage *cached = self.imageCache[resolved];
    if (cached) {
        self.previewImageView.image = cached;
        self.previewImageView.contentMode = UIViewContentModeScaleAspectFit;
        return;
    }

    self.previewImageView.image = nil;
    NSURL *arch = self.archiveURL;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *imgData = [FNVModArchive readEntryNamed:resolved fromArchiveAtURL:arch maxBytes:(10 * 1024 * 1024) error:NULL];
        UIImage *img = imgData.length ? [UIImage imageWithData:imgData] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            FNVFomodWizardViewController *s = weakSelf;
            if (!s || !img) return;
            s.imageCache[resolved] = img;
            NSString *curResolved = [s.config resolveArchiveImagePath:(s.focusedPlugin.imagePath ?: s.config.moduleImagePath)
                                                              entries:s.entries];
            if ([curResolved isEqualToString:resolved]) {
                s.previewImageView.image = img;
                s.previewImageView.contentMode = UIViewContentModeScaleAspectFit;
            }
        });
    });
}

#pragma mark - Navigation Actions

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.completion) self.completion(nil, nil);
    }];
}

- (void)backTapped {
    if (self.currentVisibleIdx > 0) {
        self.currentVisibleIdx--;
        [self refreshStepUI];
    }
}

- (void)nextTapped {
    FNVFomodStep *step = [self currentStep];
    if (step) {
        // Validate constraints on current step
        for (NSUInteger gIdx = 0; gIdx < step.groups.count; gIdx++) {
            FNVFomodGroup *g = step.groups[gIdx];
            NSSet<NSNumber *> *sel = self.selectionsByGroupKey[[FNVFomodWizardViewController keyForStep:step groupIdx:gIdx]];
            if ((g.type == FNVFomodGroupSelectExactlyOne || g.type == FNVFomodGroupSelectAtLeastOne) &&
                g.plugins.count > 0 && sel.count == 0) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Selection Required"
                                                                               message:[NSString stringWithFormat:@"Please select at least one option in \"%@\".", g.name]
                                                                        preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
                return;
            }
        }
    }

    [self recomputeVisibleSteps];
    if (self.currentVisibleIdx + 1 < self.visibleSteps.count) {
        self.currentVisibleIdx++;
        [self refreshStepUI];
        return;
    }

    // Gather selected plugins across all visible steps
    NSMutableArray<FNVFomodPlugin *> *selected = [NSMutableArray array];
    for (FNVFomodStep *visStep in self.visibleSteps) {
        [visStep.groups enumerateObjectsUsingBlock:^(FNVFomodGroup *g, NSUInteger gIdx, BOOL *stop) {
            (void)stop;
            NSSet<NSNumber *> *sel = self.selectionsByGroupKey[[FNVFomodWizardViewController keyForStep:visStep groupIdx:gIdx]];
            for (NSNumber *pIdx in [sel.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
                if (pIdx.unsignedIntegerValue < g.plugins.count) {
                    [selected addObject:g.plugins[pIdx.unsignedIntegerValue]];
                }
            }
        }];
    }
    NSDictionary<NSString *, NSString *> *pathMap =
        [self.config resolveArchivePathMapForSelectedPlugins:selected entries:self.entries];
    if (!pathMap.count) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"No Installable Files"
                                                                       message:@"Check the selected options and the file paths in ModuleConfig.xml."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSString *modName = self.config.moduleName;
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.completion) self.completion(pathMap, modName);
    }];
}

#pragma mark - Table Data Source & Selection

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return (NSInteger)[self currentStep].groups.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    FNVFomodStep *step = [self currentStep];
    if (section < 0 || (NSUInteger)section >= step.groups.count) return 0;
    return (NSInteger)step.groups[(NSUInteger)section].plugins.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    FNVFomodStep *step = [self currentStep];
    if (section < 0 || (NSUInteger)section >= step.groups.count) return nil;
    FNVFomodGroup *g = step.groups[(NSUInteger)section];
    NSString *hint = @"";
    switch (g.type) {
    case FNVFomodGroupSelectExactlyOne: hint = @" (Select One)"; break;
    case FNVFomodGroupSelectAtMostOne:  hint = @" (Optional: One)"; break;
    case FNVFomodGroupSelectAtLeastOne: hint = @" (Select 1+)"; break;
    case FNVFomodGroupSelectAll:        hint = @" (Required)"; break;
    case FNVFomodGroupSelectAny:        hint = @" (Optional)"; break;
    }
    return [g.name stringByAppendingString:hint];
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    (void)tableView; (void)section;
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        UITableViewHeaderFooterView *hf = (UITableViewHeaderFooterView *)view;
        hf.textLabel.textColor = WizardGoldColor();
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"fomodCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"fomodCell"];
        cell.backgroundColor = WizardCardColor();
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }

    FNVFomodStep *step = [self currentStep];
    FNVFomodGroup *g = step.groups[(NSUInteger)indexPath.section];
    FNVFomodPlugin *p = g.plugins[(NSUInteger)indexPath.row];
    NSString *k = [FNVFomodWizardViewController keyForStep:step groupIdx:(NSUInteger)indexPath.section];
    BOOL isSelected = [self.selectionsByGroupKey[k] containsObject:@(indexPath.row)];

    BOOL isRadio = (g.type == FNVFomodGroupSelectExactlyOne || g.type == FNVFomodGroupSelectAtMostOne);
    NSString *sym = isRadio
        ? (isSelected ? @"largecircle.fill.circle" : @"circle")
        : (isSelected ? @"checkmark.square.fill" : @"square");
    cell.imageView.image = [UIImage systemImageNamed:sym];
    cell.imageView.tintColor = isSelected ? WizardGoldColor() : [UIColor colorWithWhite:0.5 alpha:1.0];

    cell.textLabel.text = p.name;
    cell.textLabel.font = [UIFont systemFontOfSize:14 weight:(isSelected ? UIFontWeightSemibold : UIFontWeightRegular)];
    if (p.isRequired) cell.detailTextLabel.text = @"Required";
    else if (p.isRecommended) cell.detailTextLabel.text = @"Recommended";
    else cell.detailTextLabel.text = nil;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    FNVFomodStep *step = [self currentStep];
    FNVFomodGroup *g = step.groups[(NSUInteger)indexPath.section];
    FNVFomodPlugin *p = g.plugins[(NSUInteger)indexPath.row];
    NSString *k = [FNVFomodWizardViewController keyForStep:step groupIdx:(NSUInteger)indexPath.section];
    NSMutableSet<NSNumber *> *sel = self.selectionsByGroupKey[k];
    NSNumber *rowNum = @(indexPath.row);

    switch (g.type) {
    case FNVFomodGroupSelectExactlyOne:
        [sel removeAllObjects];
        [sel addObject:rowNum];
        break;
    case FNVFomodGroupSelectAtMostOne:
        if ([sel containsObject:rowNum]) [sel removeAllObjects];
        else { [sel removeAllObjects]; [sel addObject:rowNum]; }
        break;
    case FNVFomodGroupSelectAtLeastOne:
        if ([sel containsObject:rowNum] && sel.count > 1) [sel removeObject:rowNum];
        else [sel addObject:rowNum];
        break;
    case FNVFomodGroupSelectAny:
        if ([sel containsObject:rowNum]) {
            if (!p.isRequired) [sel removeObject:rowNum];
        } else {
            [sel addObject:rowNum];
        }
        break;
    case FNVFomodGroupSelectAll:
        [sel addObject:rowNum];
        break;
    }

    [self recomputeVisibleSteps];
    BOOL isLast = (self.currentVisibleIdx + 1 >= self.visibleSteps.count);
    UIButtonConfiguration *cfg = self.nextButton.configuration;
    cfg.title = isLast ? @"Install" : @"Next";
    self.nextButton.configuration = cfg;
    self.stepLabel.text = [NSString stringWithFormat:@"Step %lu of %lu — %@",
                           (unsigned long)(self.currentVisibleIdx + 1),
                           (unsigned long)self.visibleSteps.count,
                           step.name];

    [self updatePreviewForPlugin:p];
    [tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)indexPath.section]
             withRowAnimation:UITableViewRowAnimationNone];
}

@end
