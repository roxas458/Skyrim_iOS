"""Shared identity for the iOS packager and package validator."""
import re

VERSION = "0.4.0.1"

def app_identity(target):
    if target not in ("game", "probe", "host-check"):
        raise ValueError(f"Unknown iOS target: {target}")
    return {
        "name": "FNVShimProbe" if target == "probe" else "Skyrim_iOS",
        # Keep upstream identifiers until a tested data migration is available.
        "bundle_id": "dev.fnvshim." + target,
        "version": VERSION,
        "bundle_version": ".".join(VERSION.split(".")[:3]),
    }

def validate_build_number(value):
    if not isinstance(value, str) or not re.fullmatch(r"[1-9][0-9]{0,9}", value):
        raise ValueError("Build number must be a positive decimal integer")
    if int(value) > 2147483647:
        raise ValueError("Build number exceeds signed 32-bit range")
    return value
