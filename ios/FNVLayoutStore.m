#import "FNVLayoutStore.h"
#import "FNVLayoutProfiles.h"
#include "FNVDisplay.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

NSNotificationName const FNVLayoutDidChangeNotification = @"FNVLayoutDidChange";

// v2: id -> set name -> {x, y, size, hide}. v1 was id -> {x, y, size, hidePlay, hideMenu},
// one position and size shared by both layouts; it is read once and folded into both sets, so
// a player who had moved things keeps them where they were and can now move each layout's copy
// on its own. Only the keys that differ from the default are ever written, at either level: an
// empty set is dropped, and a control with no sets left is dropped.
static NSString *const kOverridesKey = @"fnv.layout.overrides.v2";
static NSString *const kLegacyKey = @"fnv.layout.overrides.v1";
static NSString *const kSetPlay = @"play", *const kSetMenu = @"menu";
static NSString *const kKeyX = @"x", *const kKeyY = @"y", *const kKeySize = @"size";
static NSString *const kKeyHide = @"hide";
static NSString *const kKeyOpacity = @"opacity";
static NSString *const kStickZoneKey = @"stickZone";
static NSString *const kLegacyHidePlay = @"hidePlay", *const kLegacyHideMenu = @"hideMenu";

static const CGFloat kSizeLo = 0.5, kSizeHi = 2.0;

static NSString *SetKey(FNVLayoutSet set) { return set == FNVLayoutSetMenu ? kSetMenu : kSetPlay; }

// ---- which control belongs where ----------------------------------------------------------
// A conversation is placed from the Menus layout: the two buttons it shows are Accept and
// Back, which is what that layout is for, and a player who moved them in menus meant there.
FNVLayoutSet FNVLayoutSetForMode(uint8_t mode) {
    return (mode & (FNVModeMenu | FNVModeJournal | FNVModeFrontend | FNVModeDialogue))
               ? FNVLayoutSetMenu : FNVLayoutSetPlay;
}

BOOL FNVControlInSet(const FNVControl *c, FNVLayoutSet set) {
    uint8_t mask = set == FNVLayoutSetPlay
                       ? FNVModePlay
                       : (FNVModeMenu | FNVModeJournal | FNVModeFrontend | FNVModeDialogue);
    return (c->modes & mask) != 0;
}

BOOL FNVControlIsAnchored(const FNVControl *c) { return c->fx > 0; }

// Anything the frontend shows is a way through the intro videos or out of a sub-screen.
BOOL FNVControlIsEssential(const FNVControl *c) { return (c->modes & FNVModeFrontend) != 0; }

// Half to double the table's size, for every control. The anchored ones used to be held to a
// narrower range so they could not swallow the glyph they sit on; now that they can be dragged
// off it, a limit justified by the glyph would be a limit on buttons no longer next to one.
// The hook stays per control for the next one that needs it.
void FNVControlSizeRange(const FNVControl *c, CGFloat *lo, CGFloat *hi) {
    if (lo) *lo = kSizeLo;
    if (hi) *hi = kSizeHi;
    // The stick's size multiplies a radius the player already sets from 40 to 110 pt in
    // Settings, so a second full 0.5-2x on top would reach 20 pt, a ring smaller than the
    // thumb dot drawn inside it (23 pt), and 220 pt, most of an iPad's height. This keeps
    // the product between 28 and 176 pt.
    if (c && c->kind == FNVControlStick) {
        if (lo) *lo = 0.7;
        if (hi) *hi = 1.6;
    }
}

// ---- placement ----------------------------------------------------------------------------
CGRect FNVLayoutImageRect(CGRect b) {
    unsigned ow = fnv_output_width(), oh = fnv_output_height();
    if (!ow || !oh || b.size.width <= 0 || b.size.height <= 0) return b;
    CGFloat aspect = (CGFloat)ow / (CGFloat)oh;
    CGFloat iw = b.size.width, ih = iw / aspect;
    if (ih > b.size.height) { ih = b.size.height; iw = ih * aspect; }
    return CGRectMake(b.origin.x + (b.size.width - iw) / 2,
                      b.origin.y + (b.size.height - ih) / 2, iw, ih);
}

// The expressions that used to live in layoutSubviews, moved here unchanged so the editor can
// ask for them too: bottom-right-relative points scaled by the global size, or a fraction of
// the picture for the controls that start on the game's own glyphs.
CGPoint FNVLayoutDefaultCenter(const FNVControl *c, FNVLayoutSpace sp) {
    // The stick rests up and in from the bottom-LEFT corner, and does not follow the control
    // size: where the overlay always put it.
    if (c->kind == FNVControlStick)
        return CGPointMake(CGRectGetMinX(sp.safe) + c->ax, CGRectGetMaxY(sp.safe) - c->ay);
    if (c->fx > 0)
        return CGPointMake(CGRectGetMinX(sp.image) + sp.image.size.width * c->fx,
                           CGRectGetMinY(sp.image) + sp.image.size.height * c->fy);
    return CGPointMake(CGRectGetMaxX(sp.safe) - c->ax * sp.scale,
                       CGRectGetMaxY(sp.safe) - c->ay * sp.scale);
}

static CGFloat Clamp(CGFloat v, CGFloat lo, CGFloat hi) { return v < lo ? lo : (v > hi ? hi : v); }

// Keep a disc of radius r wholly inside `safe`. If the area is smaller than the disc (a
// window being dragged very small) the disc is centred instead of being pushed out of range.
static CGPoint KeepInside(CGPoint p, CGFloat r, CGRect safe) {
    CGFloat minX = CGRectGetMinX(safe) + r, maxX = CGRectGetMaxX(safe) - r;
    CGFloat minY = CGRectGetMinY(safe) + r, maxY = CGRectGetMaxY(safe) - r;
    p.x = minX > maxX ? CGRectGetMidX(safe) : Clamp(p.x, minX, maxX);
    p.y = minY > maxY ? CGRectGetMidY(safe) : Clamp(p.y, minY, maxY);
    return p;
}

FNVPlacement FNVLayoutResolve(const FNVControl *c, FNVLayoutSet set, FNVLayoutSpace sp) {
    FNVControlOverride o = [FNVLayoutStore.shared overrideForControl:c inSet:set];
    CGFloat lo, hi; FNVControlSizeRange(c, &lo, &hi);
    FNVPlacement out;
    // A button is its table radius at the global control size. The stick is the Movement
    // stick radius setting, which the caller passes in; the table's radius is only what it
    // falls back to when the caller has no setting to give.
    out.radius = c->kind == FNVControlStick
                     ? (sp.stickRadius > 0 ? sp.stickRadius : c->radius) * Clamp(o.size, lo, hi)
                     : c->radius * sp.scale * Clamp(o.size, lo, hi);
    out.hidden = !FNVControlIsEssential(c) && o.hidden;
    if (o.hasPosition) {
        out.center = KeepInside(CGPointMake(CGRectGetMinX(sp.safe) + sp.safe.size.width * o.fx,
                                            CGRectGetMinY(sp.safe) + sp.safe.size.height * o.fy),
                                out.radius, sp.safe);
    } else if (FNVControlIsAnchored(c)) {
        // Still on its glyph: anchored to the picture, not to the safe area, and not clamped,
        // because it belongs on the mark even if that is partly outside a very small window.
        out.center = FNVLayoutDefaultCenter(c, sp);
    } else {
        // Defaults are clamped too. On the iPad this changes nothing, every table entry is
        // inside it; on a small Mac window the controls at 650 pt from the bottom used to
        // land above the top edge, out of reach.
        out.center = KeepInside(FNVLayoutDefaultCenter(c, sp), out.radius, sp.safe);
    }
    return out;
}

const FNVControl *FNVLayoutStickControl(void) {
    for (NSUInteger i = 0; i < kFNVControlCount; i++)
        if (kFNVControls[i].kind == FNVControlStick) return &kFNVControls[i];
    return NULL;
}

CGRect FNVLayoutStickZone(const FNVControl *c, FNVLayoutSet set, FNVLayoutSpace sp, CGRect bounds) {
    (void)c; (void)sp;
    CGRect zone = CGRectMake(bounds.origin.x, bounds.origin.y,
                             bounds.size.width * FNV_STICK_ZONE_FRACTION, bounds.size.height);
    FNVStickZoneOverride o = [FNVLayoutStore.shared stickZoneOverrideInSet:set];
    if (!o.hasPosition) return zone;
    CGFloat zw = bounds.size.width * FNV_STICK_ZONE_FRACTION;
    CGFloat zh = bounds.size.height;
    CGFloat cx = bounds.origin.x + Clamp(o.fx, 0, 1) * bounds.size.width;
    CGFloat cy = bounds.origin.y + Clamp(o.fy, 0, 1) * bounds.size.height;
    return CGRectIntersection(CGRectMake(cx - zw * 0.5, cy - zh * 0.5, zw, zh), bounds);
}

// ---- the store ----------------------------------------------------------------------------
static FNVControlOverride DefaultOverride(void) {
    return (FNVControlOverride){ NO, 0, 0, 1.0, NO };
}

@implementation FNVLayoutStore {
    // id string -> set name -> {x, y, size, hide}: what the player changed, and only that.
    NSMutableDictionary<NSString *, NSDictionary *> *_entries;
    // The same shape, from FNVLayoutProfiles: this device's built-in layout, under the
    // player's. Read-only, and never written back to defaults.
    NSDictionary<NSString *, NSDictionary *> *_profile;
    BOOL _flushScheduled;
}

+ (instancetype)shared {
    static FNVLayoutStore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [FNVLayoutStore new]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (!self) return self;
    _entries = [NSMutableDictionary dictionary];
    // Defaults can hold anything if a previous build or a hand edit wrote it, so every value
    // is checked rather than trusted: wrong types and non-finite numbers are dropped, not
    // propagated into a frame.
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    id raw = [ud objectForKey:kOverridesKey];
    if ([raw isKindOfClass:NSDictionary.class]) {
        [(NSDictionary *)raw enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if (![k isKindOfClass:NSString.class]) return;
            NSDictionary *clean = [FNVLayoutStore sanitisedControl:v];
            if (clean.count) _entries[k] = clean;
        }];
    } else if ((raw = [ud objectForKey:kLegacyKey]) && [raw isKindOfClass:NSDictionary.class]) {
        [(NSDictionary *)raw enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if (![k isKindOfClass:NSString.class]) return;
            NSDictionary *clean = [FNVLayoutStore migratedFromV1:v];
            if (clean.count) _entries[k] = clean;
        }];
        if (_entries.count) [ud setObject:_entries forKey:kOverridesKey];
        [ud removeObjectForKey:kLegacyKey];
    }
    // Sanitised like anything else: a profile is hand-written source, which is exactly where
    // a 2.0 in a 0..1 field comes from.
    NSMutableDictionary *prof = [NSMutableDictionary dictionary];
    [FNVLayoutProfileForThisDevice() enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
        if (![k isKindOfClass:NSString.class]) return;
        NSDictionary *clean = [FNVLayoutStore sanitisedControl:v];
        if (clean.count) prof[k] = clean;
    }];
    _profile = prof;
    // Said out loud once at startup, because the one link in this that cannot be tested from
    // here is whether a device reports the model identifier a profile is keyed to. On the
    // device that is a line in the log; without it, a profile that never matched looks exactly
    // like a profile that matched and was overridden.
    NSString *model = FNVDeviceModelIdentifier();
    if (_profile.count)
        fprintf(stderr, "[layout] %s: built-in layout \"%s\", %u control(s)\n",
                model.UTF8String, FNVLayoutProfileNameForThisDevice().UTF8String,
                (unsigned)_profile.count);
    else
        fprintf(stderr, "[layout] %s: no built-in layout, using the table\n", model.UTF8String);

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(flush)
        name:UIApplicationWillResignActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(flush)
        name:UIApplicationWillTerminateNotification object:nil];
    return self;
}

// One layout's fields. A position needs both halves to mean anything, so half of one is
// dropped rather than completed with a guess.
+ (NSDictionary *)sanitisedSet:(id)v {
    if (![v isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *d = v;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSNumber *x = d[kKeyX], *y = d[kKeyY], *z = d[kKeySize];
    if ([x isKindOfClass:NSNumber.class] && [y isKindOfClass:NSNumber.class] &&
        isfinite(x.doubleValue) && isfinite(y.doubleValue)) {
        out[kKeyX] = @(Clamp(x.doubleValue, 0, 1));
        out[kKeyY] = @(Clamp(y.doubleValue, 0, 1));
    }
    if ([z isKindOfClass:NSNumber.class] && isfinite(z.doubleValue))
        out[kKeySize] = @(Clamp(z.doubleValue, kSizeLo, kSizeHi));
    // Kept even when false: with a device profile underneath, "shown" is a real decision that
    // has to outweigh a profile that hides this control, and absence means "no opinion".
    if ([d[kKeyHide] isKindOfClass:NSNumber.class]) out[kKeyHide] = @([d[kKeyHide] boolValue]);
    NSNumber *alpha=d[kKeyOpacity];
    if ([alpha isKindOfClass:NSNumber.class] && isfinite(alpha.doubleValue)) out[kKeyOpacity]=@(Clamp(alpha.doubleValue,0.25,1));
    return out;
}

+ (NSDictionary *)sanitisedControl:(id)v {
    if (![v isKindOfClass:NSDictionary.class]) return @{};
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *set in @[kSetPlay, kSetMenu]) {
        NSDictionary *clean = [self sanitisedSet:((NSDictionary *)v)[set]];
        if (clean.count) out[set] = clean;
    }
    return out;
}

// v1's single position and size applied to both layouts; its two hide flags were already per
// layout. Nothing is invented: a control with nothing but hidePlay comes back with one set.
+ (NSDictionary *)migratedFromV1:(id)v {
    if (![v isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *old = v;
    NSMutableDictionary *shared = [[self sanitisedSet:old] mutableCopy];
    [shared removeObjectForKey:kKeyHide];        // v1 never wrote one at this level
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *legacyHide[] = { kLegacyHidePlay, kLegacyHideMenu };
    NSString *sets[] = { kSetPlay, kSetMenu };
    for (int i = 0; i < 2; i++) {
        NSMutableDictionary *e = [shared mutableCopy];
        id h = old[legacyHide[i]];
        if ([h isKindOfClass:NSNumber.class] && [h boolValue]) e[kKeyHide] = @YES;
        if (e.count) out[sets[i]] = e;
    }
    return out;
}

// The device profile's entry and the player's, one dictionary, the player's field winning
// wherever they both have one. A field the player has no opinion about follows the profile,
// and a profile with nothing for this control leaves the table's own numbers in place.
- (NSDictionary *)entryForKey:(NSString *)key inSet:(FNVLayoutSet)set {
    NSString *sk = SetKey(set);
    NSDictionary *base = _profile[key][sk], *top = _entries[key][sk];
    if (!base.count) return top ?: @{};
    if (!top.count) return base;
    NSMutableDictionary *out = [base mutableCopy];
    if (top[kKeyX]) { out[kKeyX] = top[kKeyX]; out[kKeyY] = top[kKeyY]; }
    if (top[kKeySize]) out[kKeySize] = top[kKeySize];
    if (top[kKeyHide]) out[kKeyHide] = top[kKeyHide];
    if (top[kKeyOpacity]) out[kKeyOpacity] = top[kKeyOpacity];
    return out;
}

- (NSDictionary *)entryForControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    return [self entryForKey:@(c->id) inSet:set];
}

- (void)storeSetEntry:(NSDictionary *)e forKey:(NSString *)key inSet:(FNVLayoutSet)set {
    NSString *sk = SetKey(set);
    NSDictionary *control = _entries[key];
    if ([e isEqualToDictionary:(control[sk] ?: @{})]) return;   // nothing to write, nothing to clear
    NSMutableDictionary *merged = [(control ?: @{}) mutableCopy];
    if (e.count) merged[sk] = e; else [merged removeObjectForKey:sk];
    if (merged.count) _entries[key] = merged; else [_entries removeObjectForKey:key];
    [self changed];
}

- (void)resetKey:(NSString *)key inSet:(FNVLayoutSet)set {
    NSString *sk = SetKey(set);
    NSDictionary *control = _entries[key];
    if (!control[sk]) return;
    NSMutableDictionary *merged = [control mutableCopy];
    [merged removeObjectForKey:sk];
    if (merged.count) _entries[key] = merged; else [_entries removeObjectForKey:key];
    [self changed];
}

- (FNVControlOverride)overrideForControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    FNVControlOverride o = DefaultOverride();
    NSDictionary *e = [self entryForControl:c inSet:set];
    if (!e.count) return o;
    if (e[kKeyX]) { o.hasPosition = YES; o.fx = [e[kKeyX] doubleValue]; o.fy = [e[kKeyY] doubleValue]; }
    if (e[kKeySize]) o.size = [e[kKeySize] doubleValue];
    o.hidden = [e[kKeyHide] boolValue];
    return o;
}

// What is stored is the difference from what this device would do on its own -- the profile
// where there is one, the table where there is not. So a player who drags a button back to
// exactly where the profile had it stops overriding it, and a player who shows a button the
// profile hides stores that decision rather than being quietly overruled by it.
- (void)setOverride:(FNVControlOverride)o forControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    NSDictionary *base = _profile[@(c->id)][SetKey(set)];
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    // An essential control never carries a hidden flag, even if the caller supplies one: the
    // resolver ignores it anyway, and leaving it out keeps a stale value from coming alive if
    // the table later takes that control out of the frontend.
    if (o.hasPosition && isfinite(o.fx) && isfinite(o.fy)) {
        CGFloat fx = Clamp(o.fx, 0, 1), fy = Clamp(o.fy, 0, 1);
        BOOL same = base[kKeyX] && fabs(fx - [base[kKeyX] doubleValue]) < 0.0005 &&
                                   fabs(fy - [base[kKeyY] doubleValue]) < 0.0005;
        if (!same) { e[kKeyX] = @(fx); e[kKeyY] = @(fy); }
    }
    CGFloat lo, hi; FNVControlSizeRange(c, &lo, &hi);
    CGFloat size = isfinite(o.size) ? Clamp(o.size, lo, hi) : 1.0;
    CGFloat baseSize = base[kKeySize] ? [base[kKeySize] doubleValue] : 1.0;
    if (fabs(size - baseSize) > 0.005) e[kKeySize] = @(size);
    if (!FNVControlIsEssential(c) && o.hidden != [base[kKeyHide] boolValue]) e[kKeyHide] = @(o.hidden);

    // A position/size/visibility edit must not erase the opacity edit.
    NSNumber *alpha = _entries[@(c->id)][SetKey(set)][kKeyOpacity];
    if (alpha) e[kKeyOpacity] = alpha;
    [self storeSetEntry:e forKey:@(c->id) inSet:set];
}

// Reset means "no opinion", so the entry goes away and whatever is underneath -- the device
// profile, or the table -- comes back. Writing the table's own values instead would store an
// override saying "size 1.0, shown", which on a device with a profile is a different layout
// from the one the player asked to go back to.
- (void)resetControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    [self resetKey:@(c->id) inSet:set];
}

- (FNVStickZoneOverride)stickZoneOverrideInSet:(FNVLayoutSet)set {
    FNVStickZoneOverride o = { NO, 0, 0 };
    NSDictionary *e = [self entryForKey:kStickZoneKey inSet:set];
    if (e[kKeyX] && e[kKeyY]) {
        o.hasPosition = YES;
        o.fx = [e[kKeyX] doubleValue];
        o.fy = [e[kKeyY] doubleValue];
    }
    return o;
}

- (void)setStickZoneOverride:(FNVStickZoneOverride)o inSet:(FNVLayoutSet)set {
    NSDictionary *base = _profile[kStickZoneKey][SetKey(set)];
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    if (o.hasPosition && isfinite(o.fx) && isfinite(o.fy)) {
        CGFloat fx = Clamp(o.fx, 0, 1), fy = Clamp(o.fy, 0, 1);
        BOOL same = base[kKeyX] && fabs(fx - [base[kKeyX] doubleValue]) < 0.0005 &&
                                   fabs(fy - [base[kKeyY] doubleValue]) < 0.0005;
        if (!same) { e[kKeyX] = @(fx); e[kKeyY] = @(fy); }
    }
    [self storeSetEntry:e forKey:kStickZoneKey inSet:set];
}

- (void)resetStickZoneInSet:(FNVLayoutSet)set {
    [self resetKey:kStickZoneKey inSet:set];
}

- (BOOL)isStickZoneModifiedInSet:(FNVLayoutSet)set {
    return _entries[kStickZoneKey][SetKey(set)] != nil;
}

- (CGFloat)opacityForControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    NSNumber *alpha=[self entryForControl:c inSet:set][kKeyOpacity];
    return alpha ? Clamp(alpha.doubleValue,0.25,1) : 1;
}
- (void)setOpacity:(CGFloat)value forControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    if (!isfinite(value)) return;
    NSString *key=@(c->id), *sk=SetKey(set);
    NSMutableDictionary *e=[(_entries[key][sk] ?: @{}) mutableCopy];
    NSNumber *base=_profile[key][sk][kKeyOpacity];
    value=Clamp(value,0.25,1);
    if (fabs(value-(base?base.doubleValue:1))<0.005) [e removeObjectForKey:kKeyOpacity];
    else e[kKeyOpacity]=@(value);
    [self storeSetEntry:e forKey:key inSet:set];
}

- (NSString *)exportLayoutInSpace:(FNVLayoutSpace)space {
    if (space.safe.size.width<=0 || space.safe.size.height<=0) return nil;
    NSMutableDictionary *layout=[NSMutableDictionary dictionary];
    for (NSUInteger i=0;i<kFNVControlCount;i++) {
        const FNVControl *c=&kFNVControls[i];
        NSMutableDictionary *sets=[NSMutableDictionary dictionary];
        for (NSInteger n=0;n<2;n++) {
            FNVLayoutSet set=(FNVLayoutSet)n;
            if (!FNVControlInSet(c,set)) continue;
            FNVControlOverride o=[self overrideForControl:c inSet:set];
            // Export resolved defaults as well as edited positions; the file can
            // therefore be used on another device with a different default profile.
            CGPoint point=o.hasPosition ? CGPointMake(space.safe.origin.x+o.fx*space.safe.size.width,
                                                       space.safe.origin.y+o.fy*space.safe.size.height)
                                       : FNVLayoutDefaultCenter(c,space);
            sets[SetKey(set)]=@{@"x":@(Clamp((point.x-space.safe.origin.x)/space.safe.size.width,0,1)),
                @"y":@(Clamp((point.y-space.safe.origin.y)/space.safe.size.height,0,1)),
                @"size":@(o.size), @"hide":@(!FNVControlIsEssential(c)&&o.hidden),
                @"opacity":@([self opacityForControl:c inSet:set])};
        }
        layout[@(c->id)]=sets;
    }
    NSMutableDictionary *zones=[NSMutableDictionary dictionary];
    for(NSInteger n=0;n<2;n++){
        FNVStickZoneOverride z=[self stickZoneOverrideInSet:(FNVLayoutSet)n];
        zones[SetKey((FNVLayoutSet)n)]=@{@"x":@(z.hasPosition?z.fx:FNV_STICK_ZONE_FRACTION*0.5),
                                        @"y":@(z.hasPosition?z.fy:0.5)};
    }
    layout[kStickZoneKey]=zones;
    NSData *data=[NSJSONSerialization dataWithJSONObject:@{@"version":@1,@"layout":layout}
                                                options:NSJSONWritingSortedKeys error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

- (BOOL)importLayoutJSON:(NSString *)json {
    if (![json isKindOfClass:NSString.class] || json.length>65536) return NO;
    NSData *data=[json dataUsingEncoding:NSUTF8StringEncoding];
    id root=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![root isKindOfClass:NSDictionary.class] || ![root[@"version"] isEqual:@1] ||
        ![root[@"layout"] isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *incoming=root[@"layout"];
    if (!incoming.count || incoming.count>kFNVControlCount+1) return NO;
    NSMutableDictionary *next=[_entries mutableCopy];
    for (NSString *key in incoming) {
        const FNVControl *c=NULL;
        BOOL zone=[key isEqualToString:kStickZoneKey];
        for(NSUInteger i=0;i<kFNVControlCount;i++) if([key isEqualToString:@(kFNVControls[i].id)]){c=&kFNVControls[i];break;}
        if (!zone&&!c) return NO;
        id raw=incoming[key];
        if (![raw isKindOfClass:NSDictionary.class] || ![raw count]) return NO;
        NSMutableDictionary *sets=[(next[key] ?: @{}) mutableCopy];
        for(NSString *sk in raw){
            if (![sk isEqual:kSetPlay]&&![sk isEqual:kSetMenu]) return NO;
            FNVLayoutSet set=[sk isEqual:kSetMenu]?FNVLayoutSetMenu:FNVLayoutSetPlay;
            if(c&&!FNVControlInSet(c,set))return NO;
            id fields=raw[sk];
            if(![fields isKindOfClass:NSDictionary.class]||[fields count]!=(zone?2:5))return NO;
            NSArray *keys=zone?@[kKeyX,kKeyY]:@[kKeyX,kKeyY,kKeySize,kKeyHide,kKeyOpacity];
            for(NSString *k in keys){
                id v=fields[k];
                if(![v isKindOfClass:NSNumber.class]||!isfinite([v doubleValue]))return NO;
            }
            if([fields[kKeyX] doubleValue]<0||[fields[kKeyX] doubleValue]>1||
               [fields[kKeyY] doubleValue]<0||[fields[kKeyY] doubleValue]>1)return NO;
            NSMutableDictionary *clean=[[[self class] sanitisedSet:fields] mutableCopy];
            if(c){
                CGFloat lo,hi;FNVControlSizeRange(c,&lo,&hi);
                clean[kKeySize]=@(Clamp([clean[kKeySize] doubleValue],lo,hi));
                if(FNVControlIsEssential(c))clean[kKeyHide]=@NO;
            }
            sets[sk]=clean;
        }
        next[key]=sets;
    }
    // Commit once, after the entire document has validated. Invalid data cannot
    // partially overwrite a user's layout.
    _entries=next;[self changed];[self flush];return YES;
}

- (BOOL)applyGameplayPreset:(NSString *)name {
    BOOL tablet=[name isEqualToString:@"Tablet"];
    BOOL minimal=[name isEqualToString:@"Exploration"];
    if(!tablet&&!minimal&&![name isEqualToString:@"Mobile"])return NO;
    NSDictionary *phone=FNVLayoutProfileForModel(@"iPhone15,4");
    if(!phone)return NO;
    NSMutableDictionary *next=[_entries mutableCopy];
    for(NSUInteger i=0;i<kFNVControlCount;i++){
        const FNVControl *c=&kFNVControls[i];
        if(!FNVControlInSet(c,FNVLayoutSetPlay))continue;
        NSString *key=@(c->id);
        NSMutableDictionary *fields=[(phone[key][kSetPlay] ?: @{}) mutableCopy];
        // Tablet keeps the same logical groups but positions the movement and
        // actions further inboard for a larger grip.
        if(tablet&&fields[kKeyX]){
            double x=[fields[kKeyX] doubleValue];
            fields[kKeyX]=@(x<0.4?0.04+x: x>0.6?x-0.04:x);
        }
        fields[kKeySize]=@1;fields[kKeyOpacity]=@1;
        fields[kKeyHide]=@(minimal&&(!strcmp(c->id,"pov")||!strcmp(c->id,"shout")||!strcmp(c->id,"favorites")));
        NSMutableDictionary *sets=[(next[key] ?: @{}) mutableCopy];
        sets[kSetPlay]=fields;next[key]=sets;
    }
    NSMutableDictionary *zone=[(next[kStickZoneKey] ?: @{}) mutableCopy];
    zone[kSetPlay]=@{kKeyX:@0.2,kKeyY:@0.5};next[kStickZoneKey]=zone;
    _entries=next;[self changed];[self flush];return YES;
}

- (void)resetAll {
    if (!_entries.count) return;
    [_entries removeAllObjects];
    [self changed];
}

- (BOOL)hasAnyOverrides { return _entries.count > 0; }

- (BOOL)isModifiedControl:(const FNVControl *)c inSet:(FNVLayoutSet)set {
    return _entries[@(c->id)][SetKey(set)] != nil;
}

- (NSString *)profileName {
    return _profile.count ? FNVLayoutProfileNameForThisDevice() : nil;
}

- (void)changed {
    [NSNotificationCenter.defaultCenter postNotificationName:FNVLayoutDidChangeNotification object:self];
    if (_flushScheduled) return;
    _flushScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self flush]; });
}

- (void)flush {
    _flushScheduled = NO;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (_entries.count) [ud setObject:_entries forKey:kOverridesKey];
    else [ud removeObjectForKey:kOverridesKey];
}
@end
