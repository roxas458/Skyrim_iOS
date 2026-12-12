"""No device, game or external texture data required."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as work:
    binary = Path(work) / 'astc-pool'
    subprocess.run(['cc', '-O2', '-pthread', str(root/'tests/astc_pool_test.c'),
                    str(root/'upstream/recomp/host/bc_to_astc.c'), '-lm', '-lz', '-o', str(binary)], check=True)
    subprocess.run([str(binary), work], timeout=30, check=True)
