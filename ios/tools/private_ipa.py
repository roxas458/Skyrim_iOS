#!/usr/bin/env python3
"""Local-only unsigned IPA packaging. No game generation, download or signing."""
import argparse
import json
import os
import pathlib
import plistlib
import stat
import struct
import tempfile
import zipfile

import game_manifest as gm

VERSION = "0.9.8"
BUILD = "17"
APP_NAME = "SkyrimIOSGame.app"
EXE = "SkyrimIOSGame"
BUNDLE_ID = "org.skyrimport.ios"
PREFIX = "Payload/" + APP_NAME + "/"
OPTIONAL = ("low.ini", "medium.ini", "high.ini", "ultra.ini", "VeryHigh.ini", "Skyrim_default.ini")


def plain(path, directory=False):
    st = path.lstat()
    if (path.is_symlink() or getattr(st, "st_file_attributes", 0) & 0x400
            or not (stat.S_ISDIR(st.st_mode) if directory else stat.S_ISREG(st.st_mode))):
        raise ValueError(f"Unsupported linked or special path: {path.name}")
    return path


def walk(root, prefix="", depth=0):
    plain(root, True)
    if depth > 64:
        raise ValueError("Directory nesting exceeds limit")
    names = set()
    for path in sorted(root.iterdir(), key=lambda p: p.name.casefold()):
        name = path.name
        key = name.casefold()
        if (key in names or "\\" in name or ":" in name or name in (".", "..")
                or name.endswith((".", " ")) or any(ord(c) < 32 for c in name)):
            raise ValueError(f"Ambiguous or unsupported filename: {name}")
        names.add(key)
        st = path.lstat()
        if stat.S_ISDIR(st.st_mode):
            yield from walk(plain(path, True), prefix+name+"/", depth+1)
        else:
            yield plain(path), prefix+name


def verify_macho(executable):
    """Thin little-endian ARM64 MH_EXECUTE, with LC_BUILD_VERSION platform iOS."""
    plain(executable)
    with executable.open("rb") as f:
        header = f.read(32)
        if len(header) != 32:
            raise ValueError("Truncated Mach-O header")
        magic, cpu, _, kind, ncmds, size, _, _ = struct.unpack("<8I", header)
        if (magic, cpu, kind) != (0xfeedfacf, 0x0100000c, 2):
            raise ValueError("Expected thin ARM64 Mach-O executable")
        if not 0 < ncmds <= 65536 or not 8 <= size <= 16*1024*1024:
            raise ValueError("Invalid Mach-O load commands")
        data = f.read(size)
        if len(data) != size:
            raise ValueError("Truncated Mach-O load commands")
    off = 0
    platforms = []
    for _ in range(ncmds):
        if off+8 > size:
            raise ValueError("Truncated load command")
        cmd, length = struct.unpack_from("<II", data, off)
        if length < 8 or length % 8 or off+length > size:
            raise ValueError("Invalid load command length")
        if cmd == 0x32:
            if length < 24:
                raise ValueError("Invalid LC_BUILD_VERSION")
            platforms.append(struct.unpack_from("<I", data, off+8)[0])
        off += length
    if off != size or platforms != [2]:
        raise ValueError("Expected iPhoneOS device platform, not simulator")


def app_files(app):
    plain(app, True)
    if app.name != APP_NAME:
        raise ValueError("Expected private SkyrimIOSGame.app, not a diagnostic target")
    p = plain(app/"Info.plist")
    info = plistlib.loads(p.read_bytes())
    for key, expected in {
        "CFBundleIdentifier": BUNDLE_ID, "CFBundleExecutable": EXE,
        "CFBundleShortVersionString": VERSION, "CFBundleVersion": BUILD,
        "CFBundlePackageType": "APPL",
    }.items():
        if info.get(key) != expected:
            raise ValueError(f"Unexpected private app metadata: {key}")
    verify_macho(app/EXE)
    if any((app/name).exists() or (app/name).is_symlink()
           for name in ("Game", "_CodeSignature", "embedded.mobileprovision")):
        raise ValueError("Expected unbundled unsigned private build")
    result = list(walk(app))
    for _, rel in result:
        if (rel.split("/")[0].casefold() in ("game", "_codesignature", "embedded.mobileprovision")
                or pathlib.PurePosixPath(rel).suffix.lower() in (".exe", ".dll", ".bsa", ".esm", ".esp", ".c", ".h")):
            raise ValueError(f"Unexpected input in native app: {rel}")
    return result


def file_hashes(files):
    return {rel: gm.digest(path) for path, rel in files}


def game_files(root):
    plain(root, True)
    for name in ("TESV.exe.unpacked.exe", "TESV_unpacked.exe"):
        if (root/name).exists() or (root/name).is_symlink():
            raise ValueError("All-in-one packaging requires the matching canonical TESV.exe")
    paths = [plain(root/name) for name in ("TESV.exe",)+gm.DLLS]
    profile = gm.compatibility_profile(paths)
    gm.check_assets(root)
    result = [(p,p.name) for p in paths]
    result += list(walk(root/"Data", "Data/"))
    # Canonicalize INI case for the existing iOS importer.
    top = {}
    for p in root.iterdir():
        if p.name.casefold() in top:
            raise ValueError(f"Case-colliding installation entry: {p.name}")
        top[p.name.casefold()] = p
    for name in OPTIONAL:
        p = top.get(name.casefold())
        if p is not None:
            result.append((plain(p),name))
    return result, profile


def receipt(app, root, gen, record, out):
    inputs = gm.verify_snapshot(root, gen, record)
    _, profile = game_files(root)
    if profile != inputs["profile"]:
        raise ValueError("Package inputs do not match recorded build inputs")
    result = {"schema": 1, "version": VERSION, "build": BUILD,
              "profile": profile, "app_files": file_hashes(app_files(app))}
    out.parent.mkdir(parents=True, exist_ok=True)
    # A local receipt is evidence of input identity, not proof of game execution.
    out.write_text(json.dumps(result, indent=2, sort_keys=True)+"\n", encoding="utf-8")


def add_file(z, path, archive, executable=False):
    # Windows file permissions do not preserve Unix executable bits. Explicitly
    # mark the main Mach-O executable as executable in the ZIP central directory.
    info = zipfile.ZipInfo(archive)
    info.create_system = 3
    info.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
    info.compress_type = zipfile.ZIP_DEFLATED
    info.file_size = path.stat().st_size
    with path.open("rb") as src, z.open(info, "w", force_zip64=info.file_size >= 2**31) as dst:
        while True:
            chunk = src.read(1024*1024)
            if not chunk:
                break
            dst.write(chunk)


def pack(app, root, record, out):
    if out.suffix.lower() != ".ipa" or out.exists():
        raise ValueError("Choose a new .ipa output path")
    plain(record)
    expected = json.loads(record.read_text(encoding="utf-8"))
    native = app_files(app)
    resources, profile = game_files(root)
    if (expected.get("schema") != 1 or expected.get("version") != VERSION
            or expected.get("build") != BUILD or expected.get("profile") != profile
            or expected.get("app_files") != file_hashes(native)):
        raise ValueError("App or game modules do not match the local build receipt")
    out = out.resolve()
    if app.resolve() in out.parents or root.resolve() in out.parents:
        raise ValueError("Output must be outside the app and game directories")
    out.parent.mkdir(parents=True, exist_ok=True)
    fd, tempname = tempfile.mkstemp(prefix=".skyrim-", suffix=".tmp", dir=out.parent)
    os.close(fd)
    temp = pathlib.Path(tempname)
    try:
        with zipfile.ZipFile(temp, "w", allowZip64=True) as z:
            for path, rel in native:
                add_file(z,path,PREFIX+rel,rel==EXE)
            for path, rel in resources:
                add_file(z,path,PREFIX+"Game/"+rel)
        with zipfile.ZipFile(temp) as z:
            if z.testzip() is not None:
                raise ValueError("ZIP CRC validation failed")
            # Verify archived app/module hashes, not just the original source paths.
            import hashlib
            def archived_hash(name):
                h = hashlib.sha256()
                with z.open(name) as f:
                    for chunk in iter(lambda: f.read(1024*1024), b""):
                        h.update(chunk)
                return h.hexdigest()
            for rel, digest in expected["app_files"].items():
                if archived_hash(PREFIX+rel) != digest:
                    raise ValueError("App changed during packaging")
            for value in profile["modules"].values():
                if archived_hash(PREFIX+"Game/"+value["filename"]) != value["sha256"]:
                    raise ValueError("Game module changed during packaging")
        # Exclusive destination creation avoids replacing an existing IPA.
        with out.open("xb") as dst:
            try:
                with temp.open("rb") as src:
                    import shutil
                    shutil.copyfileobj(src,dst,1024*1024)
            except BaseException:
                dst.close()
                out.unlink()
                raise
    finally:
        temp.unlink(missing_ok=True)
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("receipt","pack"):
        p = sub.add_parser(name)
        for arg in ("app","game-dir","record","out"):
            p.add_argument("--"+arg, required=True,type=pathlib.Path)
        if name == "receipt":
            p.add_argument("--gen-dir",required=True,type=pathlib.Path)
        else:
            p.add_argument("--authorized-inputs",action="store_true",required=True,
                           help="Confirm rights to use all local files; never distribute the IPA")
    a=parser.parse_args()
    try:
        if a.command=="receipt":
            receipt(a.app,a.game_dir,a.gen_dir,a.record,a.out)
            print("Local receipt created; not proof of gameplay.")
        else:
            print("Unsigned private IPA:",pack(a.app,a.game_dir,a.record,a.out))
            print("Local signing and real-device validation are still required.")
    except (OSError,ValueError,TypeError,KeyError,zipfile.BadZipFile,struct.error) as error:
        parser.exit(1,f"Private IPA: {error}\n")


if __name__=="__main__":
    main()
