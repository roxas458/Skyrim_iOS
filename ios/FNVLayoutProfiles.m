#import "FNVLayoutProfiles.h"
#include <sys/sysctl.h>

// Each entry: the models it covers, a name for the settings screen, and the layout itself in
// the same shape the store writes -- control id, then "play" or "menu", then any of
// x, y (centre as a fraction of the safe area), size (multiplier), hide.
//
// To add one: arrange the controls on the device, plug it in, and run
// `python3 tools/device_layout.py`, which reads the layout out of the app's own preferences
// over USB and prints an entry to paste here. Nothing is needed from the person holding the
// iPad and there is no button in the app for it; a layout worth shipping is one somebody
// arrived at by playing, and that is already sitting in their container.
static NSArray<NSDictionary *> *AllProfiles(void) {
    static NSArray *profiles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        profiles = @[
            // Taken off the iPad this was built on, from the arrangement its owner had
            // actually settled into after playing with it -- not from anybody's idea of where
            // buttons ought to go. iPad15,7 and iPad15,8 are the Wi-Fi and cellular halves of
            // the same machine: same screen, same safe area, same thumbs.
            //
            // Everything moves left and down from the table's positions, towards the hand
            // rather than the corner, and the two journal tabs come off the game's own glyphs
            // and down to where they can be reached -- which is what the editor was changed
            // for. The menu entries are independent of the play ones, so Back sits where it
            // is convenient to read a menu and the Menu button where it is convenient to
            // fight; that was the other thing the editor was changed for, and this profile is
            // the first thing that uses both.
            @{ @"models": @[@"iPad15,7", @"iPad15,8"],
               @"name": @"iPad (A16)",
               @"layout": @{
                    @"primary": @{ @"play": @{ @"x": @0.8331, @"y": @0.7539 } },
                    @"weapon":  @{ @"play": @{ @"x": @0.797,  @"y": @0.9355 } },
                    @"jump":    @{ @"play": @{ @"x": @0.7784, @"y": @0.6055 } },
                    @"sneak":   @{ @"play": @{ @"x": @0.7169, @"y": @0.6986 } },
                    @"tabl":    @{ @"menu": @{ @"x": @0.1467, @"y": @0.144  } },
                    @"tabr":    @{ @"menu": @{ @"x": @0.8545, @"y": @0.1433 } },
                    @"journal": @{ @"menu": @{ @"x": @0.9271, @"y": @0.224  } },
                    @"stats":   @{ @"menu": @{ @"x": @0.9208, @"y": @0.7044 } },
               } },
            // Native Mobile layout for iPhones, designed for landscape safe areas.
            // Menu positions retain the upstream profile; explicit player overrides win.
            @{ @"models": @[],
               @"modelPrefixes": @[@"iPhone"],
               @"name": @"iPhone",
               @"layout": @{
                    @"stick":     @{ @"play": @{ @"x": @0.1222, @"y": @0.7364 }, @"menu": @{ @"x": @0.1067, @"y": @0.7364 } },
                    @"stickZone": @{ @"menu": @{ @"x": @0.2,    @"y": @0.5051 } },
                    @"primary":   @{ @"play": @{ @"x": @0.91, @"y": @0.77 }, @"menu": @{ @"x": @0.757, @"y": @0.8606 } },
                    @"lhand":     @{ @"play": @{ @"x": @0.76, @"y": @0.82 } },
                    @"jump":      @{ @"play": @{ @"x": @0.32, @"y": @0.80 } },
                    @"sneak":     @{ @"play": @{ @"x": @0.29, @"y": @0.53 } },
                    @"sprint":    @{ @"play": @{ @"x": @0.17, @"y": @0.36 } },
                    @"weapon":    @{ @"play": @{ @"x": @0.91, @"y": @0.33 } },
                    @"shout":     @{ @"play": @{ @"x": @0.77, @"y": @0.43 } },
                    @"interact":  @{ @"play": @{ @"x": @0.91, @"y": @0.54 } },
                    @"favorites": @{ @"play": @{ @"x": @0.66, @"y": @0.11 } },
                    @"pov":       @{ @"play": @{ @"x": @0.76, @"y": @0.11 } },
                    @"tabl":      @{ @"menu": @{ @"x": @0.0508, @"y": @0.3094 } },
                    @"tabr":      @{ @"menu": @{ @"x": @0.9359, @"y": @0.3076 } },
                    @"xbutton":   @{ @"menu": @{ @"x": @0.7033, @"y": @0.6474 } },
                    @"journal":   @{ @"play": @{ @"x": @0.88, @"y": @0.11 }, @"menu": @{ @"x": @0.8383, @"y": @0.2216 } },
                    @"stats":     @{ @"play": @{ @"x": @0.08, @"y": @0.11 }, @"menu": @{ @"x": @0.7832, @"y": @0.555  } },
               } },
        ];
    });
    return profiles;
}

NSString *FNVDeviceModelIdentifier(void) {
    static NSString *model;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // On iOS hw.machine is the model ("iPad15,7") and hw.model is the board. Under Catalyst
        // the process is running on macOS, where that is the other way round.
#if TARGET_OS_MACCATALYST
        const char *name = "hw.model";
#else
        const char *name = "hw.machine";
#endif
        size_t n = 0;
        if (sysctlbyname(name, NULL, &n, NULL, 0) != 0 || n == 0 || n > 256) { model = @""; return; }
        char *buf = calloc(1, n + 1);
        if (!buf) { model = @""; return; }
        model = sysctlbyname(name, buf, &n, NULL, 0) == 0 ? @(buf) : @"";
        free(buf);
    });
    return model;
}

static NSDictionary *ProfileForModel(NSString *model) {
    if (!model.length) return nil;
    for (NSDictionary *p in AllProfiles())
        for (NSString *m in (NSArray *)p[@"models"])
            if ([m isEqualToString:model]) return p;
    for (NSDictionary *p in AllProfiles())
        for (NSString *pfx in (NSArray *)p[@"modelPrefixes"])
            if ([model hasPrefix:pfx]) return p;
    return nil;
}

NSDictionary *FNVLayoutProfileForModel(NSString *model) { return ProfileForModel(model)[@"layout"]; }
NSString *FNVLayoutProfileNameForModel(NSString *model) { return ProfileForModel(model)[@"name"]; }

static NSDictionary *MatchedProfile(void) {
    static NSDictionary *found;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ found = ProfileForModel(FNVDeviceModelIdentifier()); });
    return found;
}

// FNV_LAYOUT_PROFILE=<path to a .json file>: use that profile instead of whatever this model
// matches. A profile is only worth shipping once somebody has played with it, and rebuilding
// the app to try one -- on a Mac that is not even the device it is for -- is the kind of loop
// that stops a profile from ever being tried. The file is what `tools/device_layout.py --json`
// prints; `models` in it is ignored, since naming the file is already the choice.
//
// Not cached: it is read once per store, and a test that wants a different profile should not
// have to be the first thing in the process to ask.
static NSDictionary *EnvProfile(void) {
    const char *path = getenv("FNV_LAYOUT_PROFILE");
    if (!path || !*path) return nil;
    NSData *d = [NSData dataWithContentsOfFile:@(path)];
    if (!d) { NSLog(@"[layout] FNV_LAYOUT_PROFILE: cannot read %s", path); return nil; }
    NSError *e = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:&e];
    if (![obj isKindOfClass:NSDictionary.class]) {
        NSLog(@"[layout] FNV_LAYOUT_PROFILE: %@", e.localizedDescription ?: @"not a JSON object");
        return nil;
    }
    return obj;
}

NSDictionary *FNVLayoutProfileForThisDevice(void) {
    NSDictionary *env = EnvProfile();
    if (env) return [env[@"layout"] isKindOfClass:NSDictionary.class] ? env[@"layout"] : nil;
    return MatchedProfile()[@"layout"];
}

NSString *FNVLayoutProfileNameForThisDevice(void) {
    NSDictionary *env = EnvProfile();
    if (env) return [env[@"name"] isKindOfClass:NSString.class] ? env[@"name"] : @"profile from FNV_LAYOUT_PROFILE";
    return MatchedProfile()[@"name"];
}
