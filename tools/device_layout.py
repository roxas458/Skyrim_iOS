"""Read the control layout off a connected iPad and print it as a profile entry.

    python3 tools/device_layout.py            # whatever iPad is plugged in
    python3 tools/device_layout.py --json     # the same thing as JSON, for FNV_LAYOUT_PROFILE

The movement stick is a control like the rest (id "stick": its position is where the ring
rests, its size multiplies the Movement stick radius setting), so it comes out of the device
and goes into a profile the same way, with no change to the file it reads.

The layout lives in the app's own preferences inside its container, which afcclient can read
over USB, so getting a profile out of a device needs nothing from the person holding it and no
button in the app: plug it in and run this. Paste the printed block into the table in
ios/FNVLayoutProfiles.m.

What comes back is the player's own overrides. If that device already matched a profile, those
overrides are the DIFFERENCE from it -- pass the profile as --base <file.json> and the two are
merged, field by field, the device's own values winning, which is what the app itself does.

Needs libimobiledevice: brew install libimobiledevice ideviceinstaller
"""
import argparse, json, plistlib, re, subprocess, sys, tempfile
from pathlib import Path

SETS = ('play', 'menu')
FIELDS = ('x', 'y', 'size', 'hide', 'opacity')
# The order controls appear in kFNVControls, so a pasted block reads like the table does.
ORDER = ['stick', 'primary', 'lhand', 'weapon', 'jump', 'sneak', 'pov', 'shout', 'sprint',
         'tabl', 'tabr', 'xbutton', 'journal', 'stats', 'interact', 'favorites']


def run(cmd):
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode:
        sys.exit(f"{' '.join(cmd)}:\n{out.stderr.strip() or out.stdout.strip()}")
    return out.stdout


def bundle_id():
    # Sideloadly appends the signing team to the identifier, so the one in build_ios.py is a
    # prefix of what is actually installed rather than the whole of it.
    for line in run(['ideviceinstaller', 'list', '--user']).splitlines():
        if line.startswith('dev.fnvshim.'):
            return line.split(',')[0].strip()
    sys.exit('no dev.fnvshim.* app on the device')


def device_defaults(app):
    with tempfile.TemporaryDirectory() as temp:
        local = Path(temp) / 'prefs.plist'
        run(['afcclient', '--container', app, 'get',
             f'Library/Preferences/{app}.plist', str(local)])
        return plistlib.loads(local.read_bytes())


def merge(base, over):
    """One field at a time, the device winning, the way FNVLayoutStore reads the two."""
    out = {cid: {s: dict(f) for s, f in sets.items()} for cid, sets in base.items()}
    for cid, sets in over.items():
        for s, fields in sets.items():
            got = out.setdefault(cid, {}).setdefault(s, {})
            if 'x' in fields:
                got['x'], got['y'] = fields['x'], fields['y']
            for key in ('size', 'hide', 'opacity'):
                if key in fields:
                    got[key] = fields[key]
    return out


def objc(model, name, layout):
    width = max((len(cid) for cid in layout), default=0)
    lines = [f'            @{{ @"models": @[@"{model}"],',
             f'               @"name": @"{name}",',
             '               @"layout": @{']
    for cid in sorted(layout, key=lambda c: ORDER.index(c) if c in ORDER else len(ORDER)):
        parts = []
        for s in SETS:
            fields = layout[cid].get(s)
            if not fields:
                continue
            inner = ', '.join(
                f'@"{k}": @{"YES" if fields[k] is True else "NO" if fields[k] is False else round(fields[k], 4)}'
                for k in FIELDS if k in fields)
            parts.append(f'@"{s}": @{{ {inner} }}')
        lines.append(f'                    @"{cid}":{" " * (width - len(cid))} @{{ ' + ', '.join(parts) + ' },')
    lines += ['               } },']
    return '\n'.join(lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--base', type=Path, help='profile JSON the device is already layered on')
    ap.add_argument('--json', action='store_true', help='print JSON for FNV_LAYOUT_PROFILE')
    ap.add_argument('--name', help='what to call the profile (default: the model identifier)')
    args = ap.parse_args()

    model = run(['ideviceinfo', '-k', 'ProductType']).strip()
    app = bundle_id()
    defaults = device_defaults(app)
    layout = defaults.get('fnv.layout.overrides.v2')
    if layout is None and 'fnv.layout.overrides.v1' in defaults:
        # The shape before layouts were kept apart: one position for both of them.
        layout = {}
        for cid, old in defaults['fnv.layout.overrides.v1'].items():
            shared = {k: old[k] for k in ('x', 'y', 'size') if k in old}
            for s, flag in zip(SETS, ('hidePlay', 'hideMenu')):
                entry = dict(shared)
                if old.get(flag):
                    entry['hide'] = True
                if entry:
                    layout.setdefault(cid, {})[s] = entry
    if not layout:
        sys.exit(f'{model} has no layout stored: nothing has been moved on it yet')
    if args.base:
        layout = merge(json.loads(args.base.read_text())['layout'], layout)

    name = args.name or model
    if args.json:
        print(json.dumps({'models': [model], 'name': name, 'layout': layout}, indent=1, sort_keys=True))
    else:
        print(f'// {model}, {len(layout)} control(s), read off the device')
        print(objc(model, name, layout))


if __name__ == '__main__':
    main()
