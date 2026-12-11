#import "FNVLayoutEditorController.h"
#import "FNVLayoutProfiles.h"
#import "FNVSettings.h"

// A stand-in for one control. Round, like the real ones, and hit-tested as a circle so two
// neighbours whose square bounds overlap can still be told apart.
@interface FNVEditorDisc : UIView
@property (nonatomic) const FNVControl *control;
@property (nonatomic, strong) UILabel *caption;
@end
@implementation FNVEditorDisc
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e {
    CGFloat r = self.bounds.size.width / 2;
    return hypot(p.x - r, p.y - r) <= r;
}
@end

@interface FNVLayoutEditorController () <UIGestureRecognizerDelegate>
@end

// ---- where the editor's own panels go -----------------------------------------------------
// The panels are there to edit the controls, so they must never be what stands between a
// finger and one. A panel is put where it overlaps none of them, searched for rather than
// fixed: on an iPad the top centre is empty, but on a phone the table's own top-row buttons are
// clamped into the strip a fixed bar would have sat on, and there is no corner that is free in
// every layout either. When nothing is free the cost below picks the place that hides least,
// and the controls are drawn above the panels (see viewDidLoad), so one can still be grabbed.
static const CGFloat kPanelClear = 8;       // gap kept between a panel and any control
static const CGFloat kPanelEdge = 10;       // gap kept between a panel and the safe area's edge

static CGFloat OverlapArea(CGRect a, CGRect b) {
    CGRect i = CGRectIntersection(a, b);
    return CGRectIsNull(i) ? 0 : i.size.width * i.size.height;
}

// What a panel at `r` costs: the area it would cover of the controls in `hard` (one that must
// stay clear, 1000 times as bad) and in `soft`, each grown by the gap. Zero means free.
static CGFloat PanelCost(CGRect r, NSArray<NSValue *> *hard, NSArray<NSValue *> *soft) {
    CGFloat cost = 0;
    for (NSValue *v in hard) cost += 1000 * OverlapArea(r, CGRectInset(v.CGRectValue, -kPanelClear, -kPanelClear));
    for (NSValue *v in soft) cost += OverlapArea(r, CGRectInset(v.CGRectValue, -kPanelClear, -kPanelClear));
    return cost;
}

// Where a panel of `size` goes inside `safe`: the six places a hand expects one -- centre, left
// and right, along the top and along the bottom, whichever edge `bottomFirst` says comes first
// -- and then a sweep of the whole area for anything better. The first of equal costs wins, so
// the answer is stable and a layout that leaves the preferred place free always gets it.
static CGRect PlacePanel(CGSize size, CGRect safe, BOOL bottomFirst,
                         NSArray<NSValue *> *hard, NSArray<NSValue *> *soft, CGFloat *costOut) {
    size.width = MIN(size.width, safe.size.width);
    size.height = MIN(size.height, safe.size.height);
    CGFloat lo[2] = { CGRectGetMinX(safe), CGRectGetMinY(safe) };
    CGFloat hi[2] = { CGRectGetMaxX(safe) - size.width, CGRectGetMaxY(safe) - size.height };
    CGFloat edge = MIN(kPanelEdge, MAX(0, (safe.size.height - size.height) / 2));
    CGFloat xs[3] = { (lo[0] + hi[0]) / 2, lo[0] + MIN(kPanelEdge, hi[0] - lo[0]), hi[0] - MIN(kPanelEdge, hi[0] - lo[0]) };
    CGFloat top = lo[1] + edge, bottom = hi[1] - edge;
    CGFloat ys[2] = { bottomFirst ? bottom : top, bottomFirst ? top : bottom };

    CGRect best = CGRectZero; CGFloat bestCost = CGFLOAT_MAX;
    #define TRY(rx, ry) do { CGRect r_ = CGRectMake(rx, ry, size.width, size.height); \
        CGFloat c_ = PanelCost(r_, hard, soft); if (c_ < bestCost) { bestCost = c_; best = r_; } } while (0)
    for (int row = 0; row < 2; row++) for (int col = 0; col < 3; col++) TRY(xs[col], ys[row]);
    if (bestCost > 0) {
        // Row by row from the preferred edge, and from the middle of each row outwards.
        for (CGFloat y = ys[0];; y += (bottomFirst ? -12 : 12)) {
            if (y < lo[1] || y > hi[1]) break;
            for (CGFloat dx = 0; xs[0] - dx >= lo[0] || xs[0] + dx <= hi[0]; dx += 12) {
                if (xs[0] - dx >= lo[0]) TRY(xs[0] - dx, y);
                if (dx > 0 && xs[0] + dx <= hi[0]) TRY(xs[0] + dx, y);
            }
            if (bestCost == 0) break;
        }
    }
    #undef TRY
    if (costOut) *costOut = bestCost;
    return best;
}

@implementation FNVLayoutEditorController {
    NSMutableArray<FNVEditorDisc *> *_discs;
    FNVEditorDisc *_selected;
    CGPoint _dragStart;
    BOOL _dragging;                  // a drag is under way: the panels are out of its way

    UIView *_zone;                   // where a touch takes hold of the stick, shaded under the controls
    UILabel *_zoneLabel;
    BOOL _zoneSelected;
    CGPoint _zoneDragStart;
    UIVisualEffectView *_bar;
    UISegmentedControl *_setPicker;
    UIButton *_resetAll;
    UILabel *_hint;
    UIStackView *_barStack;

    UIVisualEffectView *_inspector;
    UILabel *_inspTitle, *_inspSub, *_inspNote, *_sizeValue, *_shownLabel;
    UISlider *_sizeSlider;
    UISwitch *_shown;
    UIButton *_resetOne, *_opacityButton;
    UIStackView *_inspStack;
}

- (instancetype)init {
    self = [super init];
    if (!self) return self;
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    // Dark regardless of the system setting: the panels float over a game picture that is dark
    // far more often than not, and a white sheet over a night scene hides what is being edited.
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    return self;
}

// ---- setup --------------------------------------------------------------------------------
- (void)viewDidLoad {
    [super viewDidLoad];
    // A dim, not an opaque cover: the game stays visible so the player can judge a placement
    // against the picture, while the real overlay (hidden by the owner) is not drawn twice.
    self.view.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.42];

    // Back to front: the stick's zone, the panels, then the controls. The controls are what
    // the panels exist to edit, so they are drawn and hit above them -- a panel that has to
    // sit over one (see PlacePanel) hides the panel's corner, never the control.
    _zone = [UIView new];
    _zone.userInteractionEnabled = YES;
    _zone.layer.cornerRadius = 14;
    _zone.layer.borderWidth = 1.5;
    _zone.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.08];
    _zoneLabel = [UILabel new];
    _zoneLabel.text = @"Stick Zone";
    _zoneLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _zoneLabel.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.65];
    [_zone addSubview:_zoneLabel];
    UIPanGestureRecognizer *zonePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panZone:)];
    zonePan.maximumNumberOfTouches = 1;
    [_zone addGestureRecognizer:zonePan];
    [_zone addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapZone:)]];
    [self.view addSubview:_zone];
    [self buildBar];
    [self buildInspector];

    _discs = [NSMutableArray array];
    for (NSUInteger i = 0; i < kFNVControlCount; i++) {
        FNVEditorDisc *d = [FNVEditorDisc new];
        d.control = &kFNVControls[i];
        d.layer.borderWidth = 1.5;
        d.caption = [UILabel new];
        d.caption.textColor = UIColor.whiteColor;
        d.caption.textAlignment = NSTextAlignmentCenter;
        d.caption.adjustsFontSizeToFitWidth = YES;
        d.caption.minimumScaleFactor = 0.6;
        [d addSubview:d.caption];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
        pan.maximumNumberOfTouches = 1;
        [d addGestureRecognizer:pan];
        [d addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapDisc:)]];
        [self.view addSubview:d];
        [_discs addObject:d];
    }
    UITapGestureRecognizer *bg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapBackground:)];
    bg.delegate = self;
    [self.view addGestureRecognizer:bg];

    _setPicker.selectedSegmentIndex = self.layoutSet == FNVLayoutSetMenu ? 1 : 0;
    [self select:nil];
}

- (void)buildBar {
    _bar = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    _bar.layer.cornerRadius = 16; _bar.clipsToBounds = YES;
    _setPicker = [[UISegmentedControl alloc] initWithItems:@[@"Gameplay", @"Menus"]];
    [_setPicker addTarget:self action:@selector(setChanged) forControlEvents:UIControlEventValueChanged];

    UIButtonConfiguration *rc = [UIButtonConfiguration plainButtonConfiguration];
    rc.title = @"Layouts";
    rc.baseForegroundColor = UIColor.systemRedColor;
    _resetAll = [UIButton buttonWithConfiguration:rc primaryAction:nil];
    [_resetAll addTarget:self action:@selector(showLayoutActions) forControlEvents:UIControlEventTouchUpInside];

    UIButtonConfiguration *dc = [UIButtonConfiguration filledButtonConfiguration];
    dc.title = @"Done";
    UIButton *done = [UIButton buttonWithConfiguration:dc primaryAction:nil];
    [done addTarget:self action:@selector(done) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_setPicker, _resetAll, done]];
    row.spacing = 10; row.alignment = UIStackViewAlignmentCenter;

    // The hint is inside the bar. It used to be a label of its own, as wide as the screen,
    // under the bar -- a second strip across every control that happened to sit there.
    _hint = [UILabel new];
    _hint.text = @"Drag a button, the stick, or the stick zone to move it. Tap to adjust.";
    _hint.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    _hint.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.85];
    _hint.textAlignment = NSTextAlignmentCenter;

    _barStack = [[UIStackView alloc] initWithArrangedSubviews:@[row, _hint]];
    _barStack.axis = UILayoutConstraintAxisVertical; _barStack.spacing = 4;
    _barStack.alignment = UIStackViewAlignmentCenter;
    _barStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_bar.contentView addSubview:_barStack];
    [NSLayoutConstraint activateConstraints:@[
        [_barStack.leadingAnchor constraintEqualToAnchor:_bar.contentView.leadingAnchor constant:10],
        [_barStack.trailingAnchor constraintEqualToAnchor:_bar.contentView.trailingAnchor constant:-10],
        [_barStack.topAnchor constraintEqualToAnchor:_bar.contentView.topAnchor constant:8],
        [_barStack.bottomAnchor constraintEqualToAnchor:_bar.contentView.bottomAnchor constant:-8],
    ]];
    [self.view addSubview:_bar];
}

- (void)buildInspector {
    _inspector = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    _inspector.layer.cornerRadius = 16; _inspector.clipsToBounds = YES;

    _inspTitle = [UILabel new];
    _inspTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _inspSub = [UILabel new];
    _inspSub.font = [UIFont systemFontOfSize:13]; _inspSub.textColor = UIColor.secondaryLabelColor;
    _inspSub.textAlignment = NSTextAlignmentRight;
    UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[_inspTitle, _inspSub]];

    UILabel *sizeName = [UILabel new]; sizeName.text = @"Size"; sizeName.font = [UIFont systemFontOfSize:15];
    _sizeSlider = [UISlider new];
    [_sizeSlider addTarget:self action:@selector(sizeMoved) forControlEvents:UIControlEventValueChanged];
    // The inspector holds still while the slider is under a finger -- it is what the finger is
    // on -- and finds its place again once the finger lifts.
    [_sizeSlider addTarget:self action:@selector(placeChrome)
          forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    _sizeValue = [UILabel new];
    _sizeValue.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular];
    _sizeValue.textColor = UIColor.secondaryLabelColor;
    [_sizeValue.widthAnchor constraintEqualToConstant:46].active = YES;
    [sizeName setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *sizeRow = [[UIStackView alloc] initWithArrangedSubviews:@[sizeName, _sizeSlider, _sizeValue]];
    sizeRow.spacing = 10; sizeRow.alignment = UIStackViewAlignmentCenter;

    _shownLabel = [UILabel new]; _shownLabel.font = [UIFont systemFontOfSize:15];
    _shown = [UISwitch new];
    [_shown addTarget:self action:@selector(shownToggled) forControlEvents:UIControlEventValueChanged];
    UIStackView *shownRow = [[UIStackView alloc] initWithArrangedSubviews:@[_shownLabel, _shown]];
    shownRow.alignment = UIStackViewAlignmentCenter;

    _inspNote = [UILabel new];
    _inspNote.font = [UIFont systemFontOfSize:12]; _inspNote.numberOfLines = 0;
    _inspNote.textColor = UIColor.secondaryLabelColor;

    UIButtonConfiguration *rc = [UIButtonConfiguration plainButtonConfiguration];
    rc.title = @"Reset This Button";
    _resetOne = [UIButton buttonWithConfiguration:rc primaryAction:nil];
    _resetOne.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    [_resetOne addTarget:self action:@selector(resetOne) forControlEvents:UIControlEventTouchUpInside];

    // Two groups, stacked on a tall screen and side by side on a short one (see placeInspector):
    // the panel that edits a button used to be 260 pt tall, which on a phone held sideways is
    // most of the screen.
    UIStackView *left = [[UIStackView alloc] initWithArrangedSubviews:@[head, sizeRow, shownRow]];
    _opacityButton=[UIButton buttonWithConfiguration:[UIButtonConfiguration plainButtonConfiguration] primaryAction:nil];
    _opacityButton.showsMenuAsPrimaryAction=YES;
    UIStackView *actions=[[UIStackView alloc] initWithArrangedSubviews:@[_resetOne,_opacityButton]];
    actions.distribution=UIStackViewDistributionFillProportionally;
    UIStackView *right = [[UIStackView alloc] initWithArrangedSubviews:@[_inspNote, actions]];
    for (UIStackView *g in @[left, right]) { g.axis = UILayoutConstraintAxisVertical; g.spacing = 8; }
    _inspStack = [[UIStackView alloc] initWithArrangedSubviews:@[left, right]];
    _inspStack.axis = UILayoutConstraintAxisVertical; _inspStack.spacing = 8;
    _inspStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_inspector.contentView addSubview:_inspStack];
    [NSLayoutConstraint activateConstraints:@[
        [_inspStack.leadingAnchor constraintEqualToAnchor:_inspector.contentView.leadingAnchor constant:16],
        [_inspStack.trailingAnchor constraintEqualToAnchor:_inspector.contentView.trailingAnchor constant:-16],
        [_inspStack.topAnchor constraintEqualToAnchor:_inspector.contentView.topAnchor constant:12],
    ]];
    [self.view addSubview:_inspector];
}

// ---- geometry -----------------------------------------------------------------------------
- (CGRect)safeRect { return UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets); }

- (FNVLayoutSpace)space {
    // The same clamp layoutSubviews applies to the size setting.
    CGFloat s = MAX(0.6, MIN(1.6, FNVSettings.shared.controlScale));
    return (FNVLayoutSpace){ [self safeRect], FNVLayoutImageRect(self.view.bounds), s,
                             FNVSettings.shared.movementRadius };
}

- (FNVLayoutSet)currentSet { return _setPicker.selectedSegmentIndex == 1 ? FNVLayoutSetMenu : FNVLayoutSetPlay; }

// The captions the real overlay shows depend on game state it reads at runtime; the editor
// has no game state, so the two that change with the layout are named for the layout.
- (NSString *)captionFor:(const FNVControl *)c {
    if (c->kind == FNVControlPrimary) return [self currentSet] == FNVLayoutSetMenu ? @"Accept" : @"Interact";
    if (c->kind == FNVControlButton && c->mask == 0x2000) return [self currentSet] == FNVLayoutSetMenu ? @"Back" : @"Menu";
    return @(c->label);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutDiscs];
    [self placeChrome];
}

- (void)layoutDiscs {
    FNVLayoutSpace sp = [self space];
    FNVLayoutSet set = [self currentSet];
    // The overlay's own opacity setting is honoured, but not below a floor: a control the
    // player has made 20% opaque is invisible here, which is the one place it must be found.
    CGFloat alpha = MAX(0.6, FNVSettings.shared.controlOpacity);
    // The stick's zone is drawn under everything, as the same rectangle the overlay's touch
    // handling asks for, so the shaded area is exactly where a finger takes hold of the stick.
    const FNVControl *stick = FNVLayoutStickControl();
    CGRect zone = FNVLayoutStickZone(stick, set, sp, self.view.bounds);
    _zone.hidden = CGRectIsNull(zone) || !stick || !FNVControlInSet(stick, set);
    if (!_zone.hidden) {
        _zone.frame = zone;
        _zoneLabel.frame = CGRectMake(12, MAX(12, self.view.safeAreaInsets.top + 8),
                                      MAX(0, zone.size.width - 24), 16);
    }
    _zone.layer.borderColor = (_zoneSelected ? UIColor.systemYellowColor
                                             : [UIColor.whiteColor colorWithAlphaComponent:0.28]).CGColor;
    _zone.layer.borderWidth = _zoneSelected ? 2.5 : 1.5;
    for (FNVEditorDisc *d in _discs) {
        const FNVControl *c = d.control;
        d.hidden = !FNVControlInSet(c, set);
        if (d.hidden) continue;
        FNVPlacement p = FNVLayoutResolve(c, set, sp);
        d.bounds = CGRectMake(0, 0, p.radius * 2, p.radius * 2);
        d.center = p.center;
        d.layer.cornerRadius = p.radius;
        d.caption.text = [self captionFor:c];
        d.caption.frame = CGRectInset(d.bounds, 5, p.radius - 11);
        d.caption.font = [UIFont systemFontOfSize:MAX(9.0, p.radius * 0.30) weight:UIFontWeightSemibold];
        BOOL sel = d == _selected;
        // A hidden control stays on the canvas, faint and dashed in spirit, because it is the
        // only way to get it back.
        d.alpha = p.hidden ? 0.3 : MAX(0.55, alpha * [FNVLayoutStore.shared opacityForControl:c inSet:set]);
        d.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:p.hidden ? 0.15 : 0.45];
        d.layer.borderColor = (sel ? UIColor.systemYellowColor : [UIColor.whiteColor colorWithAlphaComponent:0.7]).CGColor;
        d.layer.borderWidth = sel ? 3.5 : 1.5;
    }
    // Warn only for controls that can actually be visible together. Do not
    // silently reposition a user's custom layout.
    for(FNVEditorDisc *a in _discs){
        if(a.hidden || a==_selected || FNVLayoutResolve(a.control,set,sp).hidden)continue;
        for(FNVEditorDisc *b in _discs){
            if(a==b||b.hidden||!(a.control->modes&b.control->modes)||FNVLayoutResolve(b.control,set,sp).hidden)continue;
            if(hypot(a.center.x-b.center.x,a.center.y-b.center.y)<(a.bounds.size.width+b.bounds.size.width)*0.5-1){
                a.layer.borderColor=UIColor.systemOrangeColor.CGColor;break;
            }
        }
    }
}

// The frames of the controls on the canvas, for the panels to keep clear of.
- (NSArray<NSValue *> *)controlFramesExcept:(FNVEditorDisc *)skip {
    NSMutableArray *out = [NSMutableArray array];
    for (FNVEditorDisc *d in _discs)
        if (!d.hidden && d != skip) [out addObject:[NSValue valueWithCGRect:d.frame]];
    return out;
}

- (void)placeChrome {
    if (_dragging) return;           // -setChromeAway:NO puts them back when the drag ends
    [self placeBar];
    [self placeInspector];
}

// The bar, at the first of its two sizes that finds a place clear of every control. It is
// laid out by frame rather than by constraints so that it can go anywhere on the canvas, and
// it measures itself first: its stack knows how wide the buttons it holds really are.
- (void)placeBar {
    CGRect safe = [self safeRect];
    NSArray<NSValue *> *controls = [self controlFramesExcept:nil];
    CGRect spot = CGRectZero;
    for (int compact = 0; compact < 2; compact++) {
        // Compact is the same bar with the sentence gone and the long button shortened. The
        // sentence is a courtesy; the buttons are not.
        UIButtonConfiguration *rc = _resetAll.configuration;
        rc.title = compact ? @"Layouts" : @"Layouts";
        _resetAll.configuration = rc;
        _hint.hidden = compact || _selected != nil || _zoneSelected;
        CGSize fit = [_barStack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
        CGFloat cost;
        spot = PlacePanel(CGSizeMake(fit.width + 20, fit.height + 16), safe, NO, @[], controls, &cost);
        if (cost == 0) break;
    }
    _bar.frame = spot;
}

// The inspector keeps clear of the control it is editing as a hard rule, and of the rest as
// far as there is room; either way not of the bar. It used to sit at the bottom centre unless
// the control being edited was there, and cover whatever else was.
- (void)placeInspector {
    _inspector.hidden = !_selected && !_zoneSelected;
    if (!_selected && !_zoneSelected) return;
    CGRect safe = [self safeRect];
    BOOL wide = safe.size.height < 520;            // a phone held sideways: two columns, not one
    _inspStack.axis = wide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    _inspStack.spacing = wide ? 20 : 8;
    _inspStack.distribution = wide ? UIStackViewDistributionFillEqually : UIStackViewDistributionFill;
    _inspStack.alignment = wide ? UIStackViewAlignmentTop : UIStackViewAlignmentFill;
    NSArray<NSValue *> *hard = _selected
        ? @[ [NSValue valueWithCGRect:_selected.frame], [NSValue valueWithCGRect:_bar.frame] ]
        : @[ [NSValue valueWithCGRect:_bar.frame] ];
    NSArray<NSValue *> *soft = [self controlFramesExcept:_selected];
    // On a short screen the widest panel is the shortest, and the narrower ones are what fit
    // between the controls; take the first width that finds a clear place, else the one that
    // covers least.
    CGFloat widths[] = { wide ? 700 : 430, 520, 400 };
    CGRect best = CGRectZero; CGFloat bestCost = CGFLOAT_MAX;
    for (int i = 0; i < (wide ? 3 : 1); i++) {
        CGFloat w = MIN(safe.size.width - 32, widths[i]);
        CGSize fit = [_inspStack systemLayoutSizeFittingSize:CGSizeMake(w - 32, UILayoutFittingCompressedSize.height)
                              withHorizontalFittingPriority:UILayoutPriorityRequired
                                    verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
        CGFloat cost;
        CGRect r = PlacePanel(CGSizeMake(w, fit.height + 24), safe, YES, hard, soft, &cost);
        if (cost < bestCost) { bestCost = cost; best = r; }
        if (cost == 0) break;
    }
    _inspector.frame = best;
}

// ---- selection and inspector --------------------------------------------------------------
- (void)select:(FNVEditorDisc *)d {
    _zoneSelected = NO;
    _selected = d;
    _hint.hidden = d != nil;
    if (d) [self refreshInspector];
    [self layoutDiscs];
    [self placeChrome];
}

- (void)selectZone {
    _selected = nil;
    _zoneSelected = YES;
    _hint.hidden = YES;
    [self refreshInspector];
    [self layoutDiscs];
    [self placeChrome];
}

- (void)refreshInspector {
    FNVLayoutSet set = [self currentSet];
    NSString *here = set == FNVLayoutSetPlay ? @"Gameplay" : @"Menus";
    if (_zoneSelected) {
        _inspTitle.text = @"Stick Zone";
        _inspSub.text = @"touch area";
        _opacityButton.hidden=YES;
        _sizeSlider.enabled = NO;
        _sizeSlider.value = 1.0;
        _sizeValue.text = @"\u2014";
        _shownLabel.text = [NSString stringWithFormat:@"Show in %@", here];
        _shown.on = YES;
        _shown.enabled = NO;
        _inspNote.text = [NSString stringWithFormat:@"The shaded area is where a touch takes hold of the stick; anywhere else turns the camera. Drag this zone separately from the stick ring. Gameplay and Menus each keep their own position. You are editing %@.", here];
        _inspNote.hidden = NO;
        UIButtonConfiguration *rc = _resetOne.configuration;
        rc.title = [NSString stringWithFormat:@"Reset in %@", here];
        _resetOne.configuration = rc;
        _resetOne.enabled = [FNVLayoutStore.shared isStickZoneModifiedInSet:set];
        return;
    }

    const FNVControl *c = _selected.control;
    FNVControlOverride o = [FNVLayoutStore.shared overrideForControl:c inSet:set];
    BOOL anchored = FNVControlIsAnchored(c), essential = FNVControlIsEssential(c);
    BOOL both = FNVControlInSet(c, FNVLayoutSetPlay) && FNVControlInSet(c, FNVLayoutSetMenu);

    _opacityButton.hidden=NO;
    CGFloat alpha=[FNVLayoutStore.shared opacityForControl:c inSet:set];
    UIButtonConfiguration *ac=_opacityButton.configuration;
    ac.title=[NSString stringWithFormat:@"Opacity %.0f%%",alpha*100];_opacityButton.configuration=ac;
    NSMutableArray *choices=[NSMutableArray array];
    __weak typeof(self) weak=self;
    for(NSNumber *value in @[@0.25,@0.50,@0.75,@1.0]){
        UIAction *action=[UIAction actionWithTitle:[NSString stringWithFormat:@"%.0f%%",value.doubleValue*100]
            image:nil identifier:nil handler:^(UIAction *unused){
                typeof(self) strong=weak;if(!strong||!strong->_selected)return;
                [FNVLayoutStore.shared setOpacity:value.doubleValue forControl:strong->_selected.control inSet:[strong currentSet]];
                [strong refreshInspector];[strong layoutDiscs];[strong placeChrome];
            }];
        action.state=fabs(alpha-value.doubleValue)<0.005?UIMenuElementStateOn:UIMenuElementStateOff;
        [choices addObject:action];
    }
    _opacityButton.menu=[UIMenu menuWithTitle:@"Button opacity" children:choices];
    BOOL stick = c->kind == FNVControlStick;
    _inspTitle.text = [self captionFor:c];
    _inspSub.text = stick ? @"movement"
                  : c->modes == FNVModeDrawn ? @"with the weapon drawn"
                  : c->modes == FNVModeMenu ? @"in menus, not on the main menu" : @"";
    CGFloat lo, hi; FNVControlSizeRange(c, &lo, &hi);
    _sizeSlider.enabled = YES;
    _sizeSlider.minimumValue = (float)lo; _sizeSlider.maximumValue = (float)hi;
    _sizeSlider.value = (float)o.size;
    _sizeValue.text = [NSString stringWithFormat:@"%.0f%%", o.size * 100];
    _shownLabel.text = [NSString stringWithFormat:@"Show in %@", here];
    _shown.on = !o.hidden || essential;
    _shown.enabled = !essential;

    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    if (stick) [notes addObject:@"The shaded area is where a touch takes hold of the stick, and it moves separately from the stick ring. Drag either one on its own. A touch anywhere else turns the camera."];
    if (anchored) [notes addObject:@"Starts beside the game's own tab icon and follows the picture while it is there. Drag it anywhere; Reset puts it back on the icon."];
    if (essential) [notes addObject:stick ? @"Always shown: the character cannot walk without it."
                                          : @"Always shown: it is the only way to accept and go back on the main menu."];
    if (both) [notes addObject:stick ? [NSString stringWithFormat:@"Gameplay and Menus each keep their own position and size. You are editing %@.", here]
                                     : [NSString stringWithFormat:@"The same button appears in both layouts, with its own position, size and visibility in each. You are editing %@.", here]];
    _inspNote.text = [notes componentsJoinedByString:@" "];
    _inspNote.hidden = notes.count == 0;

    // A control in one layout only has one copy, so "this button" is unambiguous; one in both
    // needs to say which copy goes back, or a player resets Back and wonders why Menu did not.
    UIButtonConfiguration *rc = _resetOne.configuration;
    rc.title = both ? [NSString stringWithFormat:@"Reset in %@", here] : @"Reset This Button";
    _resetOne.configuration = rc;
    _resetOne.enabled = [FNVLayoutStore.shared isModifiedControl:c inSet:set];
}

- (void)setChanged {
    [self select:nil];      // the selected control may not exist in the other layout
}

- (void)tapDisc:(UITapGestureRecognizer *)g { [self select:(FNVEditorDisc *)g.view]; }
- (void)tapZone:(UITapGestureRecognizer *)g { [self selectZone]; }
- (void)tapBackground:(UITapGestureRecognizer *)g { [self select:nil]; }

// Taps on the bar, the panel, the controls and the stick zone are theirs; only the empty canvas deselects.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t {
    for (UIView *v = t.view; v && v != self.view; v = v.superview)
        if (v == _bar || v == _inspector || v == _zone || [v isKindOfClass:FNVEditorDisc.class]) return NO;
    return YES;
}

// ---- editing ------------------------------------------------------------------------------
// While a control is being dragged the panels step aside, and when it is let go they find
// their place again around where it landed. The drag used to be held off the top bar instead,
// which kept the bar's strip empty of anything the player put there but did nothing for a
// control that started under it, and took that strip away from the player on a small screen.
- (void)setChromeAway:(BOOL)away {
    _dragging = away;
    [UIView animateWithDuration:0.12 animations:^{
        self->_bar.alpha = self->_inspector.alpha = away ? 0 : 1;
    }];
    if (!away) [self placeChrome];
}

- (void)pan:(UIPanGestureRecognizer *)g {
    FNVEditorDisc *d = (FNVEditorDisc *)g.view;
    if (g.state == UIGestureRecognizerStateBegan) {
        [self setChromeAway:YES];
        [self select:d]; _dragStart = d.center;
    }
    if (g.state != UIGestureRecognizerStateChanged && g.state != UIGestureRecognizerStateBegan) {
        if (g.state == UIGestureRecognizerStateEnded) [FNVLayoutStore.shared flush];
        if (_dragging) [self setChromeAway:NO];
        return;
    }
    const FNVControl *c = d.control;
    CGPoint t = [g translationInView:self.view];
    CGPoint p = CGPointMake(_dragStart.x + t.x, _dragStart.y + t.y);
    CGRect safe = [self safeRect];
    FNVLayoutSet set = [self currentSet];
    FNVControlOverride o = [FNVLayoutStore.shared overrideForControl:c inSet:set];
    o.hasPosition = YES;
    o.fx = safe.size.width > 0 ? (p.x - CGRectGetMinX(safe)) / safe.size.width : 0.5;
    o.fy = safe.size.height > 0 ? (p.y - CGRectGetMinY(safe)) / safe.size.height : 0.5;
    [FNVLayoutStore.shared setOverride:o forControl:c inSet:set];
    [self layoutDiscs];
    _resetOne.enabled = YES;
}

- (void)panZone:(UIPanGestureRecognizer *)g {
    FNVLayoutSet set = [self currentSet];
    CGRect b = self.view.bounds;
    if (g.state == UIGestureRecognizerStateBegan) {
        [self setChromeAway:YES];
        [self selectZone];
        FNVStickZoneOverride zo = [FNVLayoutStore.shared stickZoneOverrideInSet:set];
        _zoneDragStart = CGPointMake((zo.hasPosition ? zo.fx : FNV_STICK_ZONE_FRACTION * 0.5) * b.size.width,
                                     (zo.hasPosition ? zo.fy : 0.5) * b.size.height);
    }
    if (g.state != UIGestureRecognizerStateChanged && g.state != UIGestureRecognizerStateBegan) {
        if (g.state == UIGestureRecognizerStateEnded) [FNVLayoutStore.shared flush];
        if (_dragging) [self setChromeAway:NO];
        return;
    }
    CGPoint t = [g translationInView:self.view];
    CGPoint p = CGPointMake(_zoneDragStart.x + t.x, _zoneDragStart.y + t.y);
    FNVStickZoneOverride o = {
        YES,
        b.size.width > 0 ? p.x / b.size.width : FNV_STICK_ZONE_FRACTION * 0.5,
        b.size.height > 0 ? p.y / b.size.height : 0.5
    };
    [FNVLayoutStore.shared setStickZoneOverride:o inSet:set];
    [self layoutDiscs];
    _resetOne.enabled = [FNVLayoutStore.shared isStickZoneModifiedInSet:set];
}

- (void)sizeMoved {
    if (!_selected) return;
    double v = round(_sizeSlider.value / 0.05) * 0.05;
    const FNVControl *c = _selected.control;
    FNVLayoutSet set = [self currentSet];
    FNVControlOverride o = [FNVLayoutStore.shared overrideForControl:c inSet:set];
    o.size = v;
    [FNVLayoutStore.shared setOverride:o forControl:c inSet:set];
    _sizeValue.text = [NSString stringWithFormat:@"%.0f%%", v * 100];
    _resetOne.enabled = [FNVLayoutStore.shared isModifiedControl:c inSet:set];
    [self layoutDiscs];
}

- (void)shownToggled {
    if (!_selected) return;
    const FNVControl *c = _selected.control;
    FNVLayoutSet set = [self currentSet];
    FNVControlOverride o = [FNVLayoutStore.shared overrideForControl:c inSet:set];
    o.hidden = !_shown.on;
    [FNVLayoutStore.shared setOverride:o forControl:c inSet:set];
    _resetOne.enabled = [FNVLayoutStore.shared isModifiedControl:c inSet:set];
    [self layoutDiscs];
}

- (void)resetOne {
    if (_zoneSelected) {
        [FNVLayoutStore.shared resetStickZoneInSet:[self currentSet]];
        [self refreshInspector];
        [self layoutDiscs];
        [self placeChrome];
        return;
    }
    if (!_selected) return;
    [FNVLayoutStore.shared resetControl:_selected.control inSet:[self currentSet]];
    [self refreshInspector];
    [self layoutDiscs];
    [self placeChrome];
}

- (void)refreshAfterLayoutChange {
    if (_selected || _zoneSelected) [self refreshInspector];
    [self layoutDiscs]; [self placeChrome];
}

- (void)confirmPreset:(NSString *)name {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Use %@ layout?",name]
        message:@"Replaces the Gameplay layout only. Menu controls are kept. Copy your current layout first to keep a backup." preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Apply" style:UIAlertActionStyleDefault handler:^(UIAlertAction *unused){
        [FNVLayoutStore.shared applyGameplayPreset:name];[self refreshAfterLayoutChange];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)importLayout {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"Import layout JSON"
        message:@"Paste a layout copied from Skyrim_iOS. Imported controls replace their current settings." preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f){f.placeholder=@"Layout JSON";f.autocorrectionType=UITextAutocorrectionTypeNo;f.autocapitalizationType=UITextAutocapitalizationTypeNone;}];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert=a;
    [a addAction:[UIAlertAction actionWithTitle:@"Import" style:UIAlertActionStyleDefault handler:^(UIAlertAction *unused){
        if([FNVLayoutStore.shared importLayoutJSON:weakAlert.textFields.firstObject.text]){
            [self refreshAfterLayoutChange];
        }else{
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertController *error=[UIAlertController alertControllerWithTitle:@"Invalid layout"
                    message:@"No settings were changed. Copy a valid Skyrim_iOS layout and try again." preferredStyle:UIAlertControllerStyleAlert];
                [error addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:error animated:YES completion:nil];
            });
        }
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)showLayoutActions {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"Control layouts"
        message:@"Orange outlines mark overlapping controls." preferredStyle:UIAlertControllerStyleActionSheet];
    for(NSString *name in @[@"Mobile",@"Tablet",@"Exploration"]){
        [a addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *unused){[self confirmPreset:name];}]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"Copy layout JSON" style:UIAlertActionStyleDefault handler:^(UIAlertAction *unused){
        NSString *json=[FNVLayoutStore.shared exportLayoutInSpace:[self space]];
        if(json)UIPasteboard.generalPasteboard.string=json;
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Import layout JSON" style:UIAlertActionStyleDefault handler:^(UIAlertAction *unused){[self importLayout];}]];
    [a addAction:[UIAlertAction actionWithTitle:@"Reset to Defaults" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *unused){[self confirmResetAll];}]];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView=_resetAll;
    a.popoverPresentationController.sourceRect=_resetAll.bounds;
    [self presentViewController:a animated:YES completion:nil];
}

- (void)confirmResetAll {
    NSString *profile = FNVLayoutStore.shared.profileName;
    NSString *where = profile.length
        ? [NSString stringWithFormat:@"Every button goes back to the built-in layout for the %@, and hidden buttons come back. This covers both Gameplay and Menus.", profile]
        : @"Every button goes back to its original position and size, and hidden buttons come back. This covers both Gameplay and Menus.";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Reset layout to defaults?"
        message:where
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [FNVLayoutStore.shared resetAll];
        if (self->_selected || self->_zoneSelected) [self refreshInspector];
        [self layoutDiscs];
        [self placeChrome];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)done {
    [FNVLayoutStore.shared flush];
    if (self.onDone) self.onDone();
}
@end
