"""Run the actual discovery and lifting tools on independent tiny PE32 fixtures.

This test takes no user inputs and writes only to a temporary directory.
"""
import json
import pathlib
import struct
import sys
import tempfile

from pe_fixture import synthetic_pe

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
from generation_runner import translate_module, ROLES, BASES
import game_manifest as gm


def test_pe(index):
    data = bytearray(synthetic_pe(dll=index != 0))
    opt = 0x98
    sec = opt+224
    base = int(BASES[index],16) if BASES[index] else 0x400000
    struct.pack_into("<I",data,opt+28,base)
    data[sec:sec+8] = b".text\0\0\0"
    struct.pack_into("<I",data,sec+8,16)
    struct.pack_into("<I",data,sec+36,0x60000020)
    # Independent trivial x86 function: return a small integer.
    data[0x200:0x210] = b"\xb8"+struct.pack("<I",42+index)+b"\xc3"+b"\xcc"*10
    # Valid import name/thunks so the actual PE reader can exercise its IAT path.
    struct.pack_into("<II",data,0x270,0x1090,0)
    struct.pack_into("<II",data,0x280,0x1090,0)
    data[0x290:0x29f] = b"\0\0GetTickCount\0"
    return bytes(data)


def main():
    import capstone
    import pefile
    print("Python:",sys.version.split()[0])
    print("Capstone:",capstone.__version__)
    print("pefile:",pefile.__version__)
    with tempfile.TemporaryDirectory(prefix="skyrim-generation-smoke-") as tmp:
        root=pathlib.Path(tmp)
        analysis=root/"analysis"; analysis.mkdir()
        gen=root/"gen"; gen.mkdir()
        for index,role in enumerate(ROLES):
            path=root/f"{role}.pe"
            path.write_bytes(test_pe(index))
            translate_module(path,role,analysis,gen,timeout=120,buckets=2)
            result=json.loads((analysis/f"{role}.json").read_text())
            base=int(BASES[index],16) if BASES[index] else 0x400000
            addr=base+0x1000
            assert hex(addr) in result["functions"], f"{role}: entry not discovered"
            table=(gen/f"{role}_table.c").read_text()
            assert f"f_{addr:X}" in table, f"{role}: entry not lifted"
            print(f"PASS: {role} discovery + lifting")
        gm.check_generated(gen)
        print("PASS: four synthetic module source sets generated; no game code processed.")


if __name__=="__main__":
    main()
