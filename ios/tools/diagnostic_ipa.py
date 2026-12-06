#!/usr/bin/env python3
"""Package an unsigned public diagnostic app. No game inputs are accepted."""
import argparse
import pathlib
import plistlib
import stat
import zipfile

ROOT = "Payload/SkyrimIOS.app/"
IDENTIFIER = "org.skyrimport.ios.diagnostic"
FORBIDDEN = {".exe", ".dll", ".esm", ".esp", ".bsa", ".bik", ".ipa", ".c", ".h"}
PRIVATE_DIRS = {"data", "game", "gen", "analysis", "_codesignature"}


def validate_path(relative):
    if (relative.suffix.lower() in FORBIDDEN or
        any(x.lower() in PRIVATE_DIRS for x in relative.parts) or
        relative.name.lower() in {"embedded.mobileprovision", "inputs.json", "ipa-receipt.json"}):
        raise ValueError(f"Unexpected private or signed content: {relative}")


def pack(payload, out, *, graphics=False):
    app_name = "SkyrimIOSIntegration" if graphics else "SkyrimIOS"
    identifier = "org.skyrimport.ios.integration" if graphics else IDENTIFIER
    archive_root = f"Payload/{app_name}.app/"
    if payload.is_symlink() or not payload.is_dir():
        raise ValueError("Expected a regular Payload directory")
    app = payload / (app_name + ".app")
    if list(payload.iterdir()) != [app] or app.is_symlink() or not app.is_dir():
        raise ValueError("Expected only the selected public diagnostic app")
    files = []
    for path in sorted(app.rglob("*")):
        relative = path.relative_to(app)
        validate_path(relative)
        if path.is_symlink() or not (path.is_dir() or path.is_file()):
            raise ValueError(f"Unexpected linked or special path: {relative}")
        if path.is_file():
            files.append(path)
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if (info.get("CFBundleIdentifier") != identifier or
        info.get("CFBundleExecutable") != app_name):
        raise ValueError("Not the isolated diagnostic bundle")
    executable = app / app_name
    if not executable.is_file() or not (executable.stat().st_mode & stat.S_IXUSR):
        raise ValueError("Missing executable diagnostic")
    if out.suffix.lower() != ".ipa":
        raise ValueError("Expected an IPA output path")
    # Exclusive creation; clean up only the archive created by this invocation.
    with out.open("xb") as target:
        try:
            with zipfile.ZipFile(target,"w",compression=zipfile.ZIP_DEFLATED,allowZip64=True) as archive:
                for path in files:
                    archive.write(path,archive_root+path.relative_to(app).as_posix())
            target.flush()
            with zipfile.ZipFile(out) as archive:
                expected={archive_root+p.relative_to(app).as_posix() for p in files}
                if set(archive.namelist()) != expected or archive.testzip() is not None:
                    raise ValueError("Diagnostic archive verification failed")
                if not (archive.getinfo(archive_root+app_name).external_attr >> 16 & stat.S_IXUSR):
                    raise ValueError("Executable permission lost")
        except BaseException:
            target.close()
            out.unlink()
            raise


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest="action",required=True)
    p=sub.add_parser("pack")
    p.add_argument("--payload",type=pathlib.Path,required=True)
    p.add_argument("--out",type=pathlib.Path,required=True)
    p.add_argument("--graphics",action="store_true",help="Select the independent graphics fixture")
    args=parser.parse_args()
    try:
        pack(args.payload,args.out,graphics=args.graphics)
    except (OSError,ValueError,plistlib.InvalidFileException,zipfile.BadZipFile) as error:
        parser.exit(1,f"Diagnostic packaging: {error}\n")
    print("PASS: public diagnostic IPA archive and executable permissions verified")


if __name__=="__main__":
    main()
