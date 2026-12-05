#!/usr/bin/env python3
"""Find the correct static MoltenVK slice; never use a simulator slice on device."""
import argparse
import pathlib
import plistlib
import sys

def select(package, sdk):
    package = pathlib.Path(package).resolve()
    framework = package / "static" / "MoltenVK.xcframework"
    with (framework / "Info.plist").open("rb") as f:
        info = plistlib.load(f)
    variant = "simulator" if sdk == "iphonesimulator" else None
    matches = [item for item in info["AvailableLibraries"]
               if item.get("SupportedPlatform") == "ios"
               and item.get("SupportedPlatformVariant") == variant
               and "arm64" in item.get("SupportedArchitectures", [])]
    if len(matches) != 1:
        raise ValueError(f"Expected exactly one arm64 {sdk} slice, got {len(matches)}")
    item = matches[0]
    root = framework / item["LibraryIdentifier"] / item["LibraryPath"]
    binary = root / root.stem if root.suffix == ".framework" else root
    include = package / "include"
    if not binary.is_file() or not (include / "vulkan" / "vulkan.h").is_file():
        raise ValueError("Missing MoltenVK static binary or Vulkan headers")
    return str(binary), str(include)

if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("package")
    p.add_argument("sdk", choices=["iphoneos", "iphonesimulator"])
    p.add_argument("field", choices=["library", "include"])
    args = p.parse_args()
    try:
        paths = select(args.package, args.sdk)
        print(paths[0 if args.field == "library" else 1])
    except (OSError, KeyError, ValueError) as e:
        sys.exit(f"MoltenVK selection failed: {e}")
