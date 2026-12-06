"""Independent minimal PE32 fixture; never contains original game code."""
import struct


def synthetic_pe(dll=False, version=(1, 9, 32, 0), lang=1033):
    data = bytearray(0x600)
    def put(fmt, off, *values):
        struct.pack_into(fmt, data, off, *values)
    data[:2] = b"MZ"
    put("<I", 60, 0x80)
    data[0x80:0x84] = b"PE\0\0"
    put("<HHIIIHH", 0x84, 0x14c, 1, 0, 0, 0, 224, 0x2102 if dll else 0x102)
    opt = 0x98
    put("<H", opt, 0x10b)
    put("<I", opt+16, 0x1000)
    put("<I", opt+28, 0x400000)
    put("<II", opt+32, 0x1000, 0x200)
    put("<II", opt+56, 0x2000, 0x200)
    put("<I", opt+92, 16)
    sec = opt+224
    data[sec:sec+8] = b".test\0\0\0"
    put("<IIII", sec+8, 0x400, 0x1000, 0x400, 0x200)
    data[0x200] = 0xc3
    put("<II", opt+104, 0x1020, 40)
    put("<IIIII", 0x220, 0x1070, 0, 0, 0x1050, 0x1080)
    data[0x250:0x25d] = b"KERNEL32.dll\0"
    if version is not None:
        put("<II", opt+112, 0x1100, 0x180)
        for pos, ident, target in ((0x300, 16, 0x80000020),
                                   (0x320, 1, 0x80000040),
                                   (0x340, lang, 0x60)):
            put("<HH", pos+12, 0, 1)
            put("<II", pos+16, ident, target)
        key = "VS_VERSION_INFO\0".encode("utf-16le")
        value_off = (6 + len(key) + 3) & ~3
        total = value_off + 52
        put("<IIII", 0x360, 0x1180, total, 0, 0)
        put("<HHH", 0x380, total, 52, 0)
        data[0x386:0x386+len(key)] = key
        a,b,c,d = version
        put("<IIII", 0x380+value_off, 0xfeef04bd, 0x10000, a<<16|b, c<<16|d)
    return bytes(data)
