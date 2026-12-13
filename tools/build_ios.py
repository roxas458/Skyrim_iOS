#!/usr/bin/env python3
"""Build an unsigned device IPA with the installed Xcode iPhoneOS SDK."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import struct
import tempfile
import zipfile
from state_probes import normalize,instrument
from native_codecs import validate as validate_codecs
import hybrid_input
import skse_hooks
import build_skse_plugin_pack
from app_identity import app_identity, validate_build_number

ROOT = Path(__file__).resolve().parents[1]
R = ROOT / 'upstream/recomp'
H = R / 'host'
I = ROOT / 'ios'
def run(cmd):
    subprocess.run(cmd, check=True)
def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(1<<20), b''):
            h.update(block)
    return h.hexdigest()

def check_game_inputs(args):
    """Report independent setup errors together, before starting the compiler."""
    errors = []
    if not args.exe or not args.exe.is_file():
        errors.append("missing --exe (TESV.exe used for this translation)")
    else:
        try:
            skse_hooks.verify_exe(args.exe)
        except (ValueError, IndexError, OSError, struct.error) as error:
            errors.append(f"TESV.exe is incompatible with the required SKSE hooks ({error})")
    generated = args.generated
    if not generated or not generated.is_dir():
        errors.append("missing --generated directory containing table.c, stubs.c and tu_*.c")
    else:
        units = sorted(generated.glob("tu_*.c"))
        for path in [generated/"table.c", generated/"stubs.c", *units]:
            if not path.is_file() or not path.stat().st_size:
                errors.append(f"missing or empty translation file {path.name}")
        if not units:
            errors.append("no generated tu_*.c files")
        # The default local build stores translations by executable digest.
        # A manually supplied directory without this convention is also valid.
        label = generated.resolve().parent.name
        if label.startswith("translate-") and args.exe and args.exe.is_file():
            suffix = label[len("translate-"):]
            if len(suffix) == 12 and suffix.lower() != digest(args.exe)[:12]:
                errors.append("generated cache directory belongs to a different executable")
        if args.check_only and units:
            found = set()
            for unit in units:
                try:
                    _, hooks = skse_hooks.instrument(unit.read_bytes())
                    found.update(hooks)
                except (OSError, ValueError) as error:
                    errors.append(f"{unit.name}: {error}")
            missing = skse_hooks.REQUIRED_HOOKS - found
            if missing:
                errors.append(f"missing generated SKSE sites: {sorted(missing)}")
            print(f"Checked {len(units)} translation units and found {len(found)} SKSE sites.")
    codec = None
    if not args.codec_prefix:
        errors.append("missing --codec-prefix for Ogg/Vorbis")
    else:
        try:
            codec = validate_codecs(args.codec_prefix, "catalyst" if args.catalyst else "ios")
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            errors.append(f"invalid Ogg/Vorbis build: {error}")
    return errors, codec


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('target', choices=['probe','game','host-check'])
    p.add_argument('--check-only',action='store_true',help='validate game inputs without compiling or requiring Xcode')
    p.add_argument('--generated', type=Path, help='full-game emit.py output')
    p.add_argument('--exe', type=Path, help='exact executable used to generate these units')
    p.add_argument('--out', type=Path, default=Path('build'))
    p.add_argument('--jobs', type=int, default=min(os.cpu_count() or 2, 6))
    p.add_argument('--cache',type=Path,help='private verified object cache; compiler, SDK, flags, headers and content keyed')
    p.add_argument('--state-probes',default='[]',help='bounded numeric entry/receiver-field diagnostic specification')
    p.add_argument('--codec-prefix',type=Path,help='verified pinned iOS Ogg/Vorbis static libraries')
    p.add_argument('--ffmpeg-prefix',type=Path,help='static iOS FFmpeg for xWMA decoding (default: deps/ffmpeg-ios)')
    p.add_argument('--catalyst',action='store_true',
                   help='build the same UIKit app for macOS (Mac Catalyst) so the touch layout can be\n'
                        'tried in a window without reinstalling on the device; trackpad clicks arrive as touches')
    p.add_argument('--hybrid-input',default='[]',help='verified camera-only call-site profile')
    # Measurement flags that rt.h already defines but nothing could pass: RT_NO_TSO,
    # RT_TSO_RELAXED_LOADS, RT_TSO_RELAXED_STORES. They go into the cache key with every other
    # flag, so a variant build and the ordinary one keep their own objects side by side.
    p.add_argument('--define',action='append',default=[],metavar='NAME[=VALUE]',
                   help='extra -D passed to every unit; for measurement builds, not for release')
    # The translated units were built at -O1 for years because nobody had measured the
    # alternative. Six interleaved runs put the frame median at 30.6 ms against 28.1 for -O2, so
    # -O2 is the default now; the flag is in the cache key like any other, so variants coexist.
    p.add_argument('--opt',default='-O2',help='optimisation level for every unit (default -O2)')
    p.add_argument('--version', default=os.environ.get('GITHUB_RUN_NUMBER', '1'), help='positive numeric build number')
    trace = p.add_mutually_exclusive_group()
    trace.add_argument('--call-trace', dest='call_trace', action='store_true', help='enable per-function diagnostic tracing')
    trace.add_argument('--no-call-trace', dest='call_trace', action='store_false', help='disable per-function tracing (default)')
    p.set_defaults(call_trace=False)
    args = p.parse_args()
    try:
        build_number = validate_build_number(args.version)
    except ValueError as exc:
        p.error(str(exc))
    if any(d.split('=', 1)[0] == 'RT_CALLTRACE' for d in args.define):
        p.error('Use --call-trace instead of --define RT_CALLTRACE')
    if args.jobs < 1:
        p.error('--jobs must be positive')
    matched_hybrid=set()
    matched_probes=set()
    matched_skse=set()
    probe = args.target == 'probe'
    host_check = args.target == 'host-check'
    if args.check_only and args.target != 'game':
        p.error('--check-only requires the game target')
    if args.target == 'game':
        errors, codec = check_game_inputs(args)
    else:
        errors = []
        codec = validate_codecs(args.codec_prefix,'catalyst' if args.catalyst else 'ios') if args.codec_prefix else None
    # Skyrim keeps music and much of its voice audio in xWMA, which needs a real decoder;
    # without it those voices submit and fail, and the game plays silent.
    ffmpeg=args.ffmpeg_prefix or (ROOT/'deps/ffmpeg-ios')
    if not (ffmpeg/'lib/libavcodec.a').is_file():
        ffmpeg=None
        if args.target=='game': print('WARNING: no iOS FFmpeg - xWMA music and voices will be silent',flush=True)
    else:
        print(f'FFmpeg xWMA decoding enabled: {ffmpeg}',flush=True)
    if ffmpeg:
        for relative in ('lib/libavutil.a', 'lib/libswresample.a', 'include/libavcodec/avcodec.h',
                         'include/libavutil/channel_layout.h', 'include/libavutil/mem.h',
                         'include/libavutil/opt.h', 'include/libswresample/swresample.h'):
            if not (ffmpeg/relative).is_file():
                errors.append('incomplete FFmpeg build, missing ' + relative)
    if errors:
        p.error("input validation failed\n  - " + "\n  - ".join(errors))
    probes=normalize(args.state_probes)
    hybrid=hybrid_input.normalize(args.hybrid_input,args.exe)
    if args.check_only:
        print("PASS: game input checks only. Compilation, linking and device startup remain untested.")
        return
    if not shutil.which('xcrun'): p.exit(1,'Apple build required: install Xcode and select it with xcode-select.\n')
    host_sdk = 'macosx' if args.catalyst else 'iphoneos'
    sdk = subprocess.check_output(['xcrun','--sdk',host_sdk,'--show-sdk-path'],text=True).strip()
    cc = subprocess.check_output(['xcrun','--sdk',host_sdk,'--find','clang'],text=True).strip()
    # The cache key used to include every header under upstream/recomp and ios/, so editing any
    # one of them rebuilt all 435 translation units -- a one-line change to a touch control cost
    # seventeen minutes. What a unit actually depends on is what clang writes to a .d file, so
    # that is what is recorded instead; see cache_lookup below.
    config=hashlib.sha256(subprocess.check_output([cc,'--version'])+sdk.encode()).digest()
    if args.cache:
        args.cache.mkdir(parents=True,exist_ok=True)
        # The old scheme's objects are keyed differently and can never be hit again; its
        # manifest is how we recognise one and clear it out rather than leaving gigabytes of
        # unreachable .o files behind.
        if (args.cache/'manifest.json').exists():
            for stale in args.cache.glob('*.o'):stale.unlink(missing_ok=True)
            (args.cache/'manifest.json').unlink(missing_ok=True)
            print('object cache: cleared, the key has changed',flush=True)
    identity = app_identity(args.target)
    name = identity['name']
    sources = [I/'FNVApp.m',I/'FNVGameplayTouchView.m',I/'FNVPad.c',I/'FNVDisplay.c',H/'d3d9_metal.m']
    sources += [I/f for f in ('FNVSettings.m','FNVGameGraphics.m','FNVSettingsCoordinator.m','FNVSettingsViewController.m','FNVLayoutStore.m','FNVLayoutEditorController.m','FNVLayoutProfiles.m')]
    if probe:
        sources += [I/'FNVProbe.c', I/'ProbeRuntime.c']
        sources += [H/(s+'.c') for s in ['d3d9','dinput','com','gheap','input','sm2msl','bc_to_astc','astc_cache']]
    else:
        sources += [I/f for f in (
            'FNVLauncherViewController.m',
            'FNVSaveManagerViewController.m',
            'FNVSaveStore.c',
            'FNVShaderPrewarm.m',
            'mods/FNVModArchive.m',
            'mods/FNVFomodParser.m',
            'mods/FNVModManager.m',
            'mods/FNVNexusAPI.m',
            'mods/FNVFomodWizardViewController.m',
            'mods/FNVModOrganizerViewController.m',
            'steam/FNVProtobuf.c',
            'steam/FNVSteamVDF.c',
            'steam/FNVLzmaDec.c',
            'steam/FNVSteamChunk.m',
            'steam/FNVSteamStubUnpacker.c',
            'steam/FNVSteamClient.m',
            'steam/FNVSteamDownloader.m',
            'steam/FNVSteamAuthStore.m',
            'steam/FNVSteamCloud.m',
        )]
        sources += [I/'FNVAudioMixer.c',I/'FNVNativeMedia.m',I/'FNVNativeVideo.m']
        # fallback.c is the Unicorn-based interpreter for functions the static recompiler
        # could not translate. Unicorn is a dynamic translator and needs JIT memory, which
        # iOS does not grant, so it is left out; rt_dispatch.c's weak rt_fallback traps instead.
        sources += [f for f in H.glob('*.c') if f.name not in ('d3d9_null.c', 'fallback.c')]
        if (H / 'skse').is_dir():
            sources += sorted((H / 'skse').glob('*.c'))
        sources += [H/'dshow.m',R/'rt_dispatch.c']
        if not host_check:
            sources += [args.generated/'table.c',args.generated/'stubs.c']
            sources += sorted(args.generated.glob('tu_*.c'))
    args.out.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out) as temp:
        tmp=Path(temp)
        # Catalyst keeps UIKit in the SDK's iOSSupport tree while everything else comes from the
        # ordinary macOS frameworks, so both search paths are needed.
        if args.catalyst:
            app=tmp/(name+'.app'); bindir=app/'Contents'/'MacOS'; plist=app/'Contents'/'Info.plist'
            bindir.mkdir(parents=True)
            base=[cc,'-target','arm64-apple-ios18.0-macabi','-isysroot',sdk,
                  '-iframework',sdk+'/System/iOSSupport/System/Library/Frameworks',
                  '-isystem',sdk+'/System/iOSSupport/usr/include']
        else:
            app=tmp/'Payload'/(name+'.app'); bindir=app; plist=app/'Info.plist'
            app.mkdir(parents=True)
            base=[cc,'-target','arm64-apple-ios18.0','-isysroot',sdk]
        # Everything the build itself owns. Headers outside these -- the SDK, the toolchain --
        # are pinned by the compiler version and SDK path in `config`, exactly as they were
        # before, and are left out so a unit is not re-hashed against thousands of them.
        dep_roots=[d.resolve() for d in [ROOT,args.generated,codec,ffmpeg] if d]
        hashes={}
        def filehash(path):
            if path not in hashes:
                try:hashes[path]=digest(Path(path))
                except OSError:hashes[path]=''      # gone: never matches, so never a false hit
            return hashes[path]
        def read_deps(depfile, compiled_source):
            # A make rule: "out.o: a.c b.h \<newline> c.h", spaces in paths escaped.
            text=depfile.read_text().replace('\\\n',' ')
            _,_,rest=text.partition(':')
            found=set()
            for token in rest.replace('\\ ','\0').split():
                path=Path(token.replace('\0',' ')).resolve()
                # Source content is already part of the cache key. Instrumented
                # temporary source files vanish after every build.
                if path == compiled_source.resolve(): continue
                if any(root==path or root in path.parents for root in dep_roots):found.add(str(path))
            return sorted(found)
        def cache_lookup(key):
            record=args.cache/(key+'.json')
            if not record.exists():return None
            try:entries=json.loads(record.read_text())['entries']
            except Exception:return None
            for entry in entries:
                if all(filehash(path)==want for path,want in entry['deps'].items()):
                    obj=args.cache/entry['object']
                    # The object is verified, not just assumed present: a cache that lies is
                    # worse than one that misses, and a truncated .o fails at link time with
                    # nothing pointing back to here.
                    if obj.exists() and digest(obj)==entry['osha']:return str(obj)
            return None
        def cache_store(key,depfile,built,compiled_source):
            deps={path:filehash(path) for path in read_deps(depfile,compiled_source)}
            stamp=hashlib.sha256((key+''.join(f'{p}:{h}' for p,h in sorted(deps.items()))).encode()).hexdigest()
            obj=args.cache/(stamp+'.o')
            os.replace(built,obj)
            entry={'deps':deps,'object':obj.name,'osha':digest(obj)}
            record=args.cache/(key+'.json')
            entries=[]
            if record.exists():
                try:entries=[e for e in json.loads(record.read_text())['entries'] if e['object']!=obj.name]
                except Exception:entries=[]
            # A handful of header states per unit, so flipping between two branches stays warm
            # without the cache growing without bound.
            # Write atomically on the cache filesystem, so an interrupted build
            # cannot leave a partial JSON record or expose it to another reader.
            with tempfile.NamedTemporaryFile(mode='w', dir=args.cache, delete=False) as handle:
                pending=Path(handle.name)
                json.dump({'entries':[entry]+entries[:5]}, handle)
            try:
                os.replace(pending, record)
            finally:
                pending.unlink(missing_ok=True)
            return str(obj)

        def compile_one(item):
            idx,source=item
            out=tmp/f'{idx}.o'
            content=source.read_bytes();matched=set()
            skse_found=set()
            if probes and args.generated and source.parent.resolve()==args.generated.resolve():
                content,matched=instrument(content,probes)
                matched_probes.update(matched)
            if hybrid and args.generated and source.parent.resolve()==args.generated.resolve():
                content,found=hybrid_input.instrument(content,hybrid);matched.update(found);matched_hybrid.update(found)
            if args.target=='game' and args.generated and source.parent.resolve()==args.generated.resolve():
                content,skse_found=skse_hooks.instrument(content,enabled=True)
                matched_skse.update(skse_found)
            compiled_source=source
            if matched or skse_found:
                compiled_source=tmp/('probe-'+source.name);compiled_source.write_bytes(content)
            flags=[args.opt,'-I',str(H),'-I',str(H/'skse'),'-I',str(R),'-I',str(I),'-I',str(I/'steam'),'-I',str(I/'mods')]
            if codec:flags+=['-DFNV_HAVE_VORBIS','-I',str(codec/'include')]
            if ffmpeg and source.name=='xaudio2.c':flags+=['-DSKYRIM_HAVE_FFMPEG','-I',str(ffmpeg/'include')]
            if source.suffix=='.m': flags.append('-fobjc-arc')
            for d in args.define: flags.append('-D'+d)
            if probe: flags.append('-DFNV_PROBE')
            elif args.call_trace: flags.append('-DRT_CALLTRACE')
            key=hashlib.sha256(config+json.dumps(base+flags).encode()+str(source.resolve()).encode()+content).hexdigest()
            if args.cache:
                hit=cache_lookup(key)
                if hit:return hit,True
            depfile=tmp/f'{idx}.d'
            run(base + flags + (['-MD','-MF',str(depfile)] if args.cache else []) +
                ['-c',str(compiled_source),'-o',str(out)])
            if args.cache:return cache_store(key,depfile,out,compiled_source),False
            return str(out),False
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            compiled=list(pool.map(compile_one, enumerate(sources)))
        objects=[path for path,_ in compiled]
        if probes and set(probes)!=matched_probes:raise ValueError('Requested diagnostic entries absent from generated source')
        if set(hybrid)!=matched_hybrid:raise ValueError('Requested hybrid camera sites absent from generated source')
        if args.target=='game' and matched_skse!=skse_hooks.REQUIRED_HOOKS:
            raise ValueError(f'Missing SKSE hook sites: expected {sorted(skse_hooks.REQUIRED_HOOKS)}, matched {sorted(matched_skse)}')
        print(f'iOS objects: {sum(reused for _,reused in compiled)} reused, {sum(not reused for _,reused in compiled)} compiled',flush=True)
        if host_check:
            print(f'PASS: compiled {len(objects)} public game-host sources; no game inputs or package')
            return
        frameworks=['Foundation','UIKit','GameController','Metal','MetalFX','QuartzCore','CoreGraphics','CoreImage','AVFoundation','CoreVideo','CoreMedia','ImageIO','UniformTypeIdentifiers','Security']
        if not probe: frameworks.append('WebKit')
        libraries=[str(codec/'lib'/('lib'+n+'.a')) for n in ['vorbisfile','vorbis','ogg']] if codec else []
        if ffmpeg:libraries+=[str(ffmpeg/'lib'/('lib'+n+'.a')) for n in ['avcodec','swresample','avutil']]
        extra_libs=['-lz'] + ([] if probe else ['-larchive'])
        run(base+objects+libraries+extra_libs+[v for f in frameworks for v in ('-framework',f)]+['-o',str(bindir/name)])
        bg=I/'Assets'/'LauncherBackground.jpg'
        if not probe and bg.is_file():
            res_dir=(app/'Contents'/'Resources') if args.catalyst else app
            res_dir.mkdir(parents=True,exist_ok=True)
            shutil.copy2(bg,res_dir/'LauncherBackground.jpg')
        if not probe:
            res_dir=(app/'Contents'/'Resources') if args.catalyst else app
            res_dir.mkdir(parents=True,exist_ok=True)
            build_skse_plugin_pack.build_pack_zip(res_dir/'SKSEPluginPack.zip')
        icon_info={}
        icon_png=I/'Assets'/'AppIcon.png'
        if not probe and icon_png.is_file():
            if args.catalyst:
                res_dir=app/'Contents'/'Resources'
                res_dir.mkdir(parents=True,exist_ok=True)
                iconset=tmp/'AppIcon.iconset'
                iconset.mkdir(parents=True,exist_ok=True)
                srgb='/System/Library/ColorSync/Profiles/sRGB Profile.icc'
                for px,fname in [(16,'icon_16x16.png'),(32,'icon_16x16@2x.png'),(32,'icon_32x32.png'),(64,'icon_32x32@2x.png'),(128,'icon_128x128.png'),(256,'icon_128x128@2x.png'),(256,'icon_256x256.png'),(512,'icon_256x256@2x.png'),(512,'icon_512x512.png'),(1024,'icon_512x512@2x.png')]:
                    run(['sips','--matchTo',srgb,'-s','format','png','--resampleHeightWidth',str(px),str(px),str(icon_png),'--out',str(iconset/fname)])
                run(['iconutil','-c','icns',str(iconset),'-o',str(res_dir/'AppIcon.icns')])
                icon_info['CFBundleIconFile']='AppIcon'
            else:
                xcassets=tmp/'Assets.xcassets'
                appiconset=xcassets/'AppIcon.appiconset'
                appiconset.mkdir(parents=True,exist_ok=True)
                (xcassets/'Contents.json').write_text(json.dumps({'info':{'author':'xcode','version':1}},indent=2))
                (appiconset/'Contents.json').write_text(json.dumps({'images':[{'filename':'AppIcon.png','idiom':'universal','platform':'ios','size':'1024x1024'}],'info':{'author':'xcode','version':1}},indent=2))
                shutil.copy2(icon_png,appiconset/'AppIcon.png')
                partial=tmp/'assetcatalog_generated_info.plist'
                run(['xcrun','actool','--compile',str(app),'--platform','iphoneos','--minimum-deployment-target','18.0','--target-device','iphone','--target-device','ipad','--app-icon','AppIcon','--output-partial-info-plist',str(partial),str(xcassets)])
                icon_info=plistlib.loads(partial.read_bytes())
        if codec:shutil.copytree(codec/'licenses',app/'Licenses')
        info=dict(CFBundleDevelopmentRegion='en',CFBundleExecutable=name,CFBundleName=name,CFBundleDisplayName=name,
                  CFBundleIdentifier=identity['bundle_id'],CFBundlePackageType='APPL',CFBundleVersion=build_number,
                  CFBundleShortVersionString=identity['bundle_version'],FNVDevelopmentVersion=identity['version'],CFBundleInfoDictionaryVersion='6.0',MinimumOSVersion='18.0',
                  CFBundleSupportedPlatforms=['iPhoneOS'],UIDeviceFamily=[1,2],LSRequiresIPhoneOS=True,
                  GCSupportedGameControllers=[{'ProfileName':'ExtendedGamepad'}],
                  UIFileSharingEnabled=True,LSSupportsOpeningDocumentsInPlace=True,UILaunchScreen={},
                  UISupportedInterfaceOrientations=['UIInterfaceOrientationLandscapeLeft','UIInterfaceOrientationLandscapeRight'],
                  # iPadOS 26+ traps apps that use the pre-scene UIApplicationDelegate lifecycle
                  # without a scene manifest (EXC_BREAKPOINT in
                  # ___UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption). A minimal
                  # manifest gives UIKit a default scene while the delegate keeps owning the window.
                  UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes': False,
                      'UISceneConfigurations': {'UIWindowSceneSessionRoleApplication': [
                          {'UISceneConfigurationName': 'Default Configuration',
                           'UISceneDelegateClassName': 'App'}]}})
        if not probe:
            info['FNVExecutableSHA256']=digest(args.exe)
            info['CFBundleURLTypes']=[{'CFBundleURLName':'dev.fnvshim.skygame.nxm','CFBundleURLSchemes':['nxm']}]
        info['FNVGuestCallTraceEnabled']=bool(args.call_trace and not probe)
        info['FNVCompilerOptimization']=args.opt
        info.update(icon_info)
        info['FNVHybridCameraSites']=[hex(site) for site in sorted(hybrid)]
        try:
            info['FNVBuildSourceCommit']=subprocess.check_output(['git','rev-parse','HEAD'],cwd=ROOT,text=True,stderr=subprocess.DEVNULL).strip()
        except (OSError, subprocess.CalledProcessError):
            pass
        if args.catalyst:
            info['CFBundleSupportedPlatforms']=['MacOSX']
            info['LSMinimumSystemVersion']='14.0'
            info.pop('LSRequiresIPhoneOS',None)
        plist.write_bytes(plistlib.dumps(info))
        if args.catalyst:
            out_app=args.out/(name+'.app')
            shutil.rmtree(out_app,ignore_errors=True)
            shutil.copytree(app,out_app,symlinks=True)
            subprocess.run(['codesign','--force','--sign','-','--deep',str(out_app)],check=False)
            print(out_app.resolve())
            return
        ipa=args.out/(name+'.ipa')
        with zipfile.ZipFile(tmp/ipa.name,'w',zipfile.ZIP_DEFLATED) as z:
            for f in app.rglob('*'):
                if f.is_file():z.write(f,f.relative_to(tmp))
        os.replace(tmp/ipa.name,ipa)
        print(ipa.resolve())
if __name__=='__main__': main()
