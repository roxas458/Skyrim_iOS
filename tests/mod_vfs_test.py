"""Build and run the portable Mod Organizer VFS regression."""
from pathlib import Path
import subprocess
import tempfile

from native_test_toolchain import COMPILER, ROOT


def main():
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        for file in ("root/dAtA/untouched.txt", "root/dAtA/Textures/a.dds",
                     "first/Textures/a.dds", "first/A.esp", "first/fomod/ModuleConfig.xml",
                     "second/textures/A.dds", "second/B.esp"):
            target = base / file
            target.parent.mkdir(parents=True, exist_ok=True)
            target.touch()
        (base / "second/linked").symlink_to("../root/dAtA/untouched.txt")
        (base / "second/cycle").symlink_to(".", target_is_directory=True)
        (base / "alias").symlink_to("first", target_is_directory=True)
        exe = base / "test"
        subprocess.run([*COMPILER, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-I", ROOT / "upstream/recomp/host",
                        ROOT / "tests/mod_vfs_test.c", "-o", exe], check=True)
        subprocess.run([exe], cwd=base, check=True, timeout=30)


if __name__ == "__main__":
    main()
