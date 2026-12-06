"""Bounded, read-only PE32 inspection for local compatibility preflight."""
import struct

MAX_FILE = 256 * 1024 * 1024
TARGET_VERSION = (1, 9, 32, 0)


class PE32:
    def __init__(self, path):
        self.name = path.name
        if path.is_symlink() or not path.is_file():
            self.fail("expected regular local file")
        with path.open("rb") as f:
            self.data = f.read(MAX_FILE + 1)
        if len(self.data) > MAX_FILE:
            self.fail("module exceeds inspection size limit")
        if self.take(0, 2) != b"MZ":
            self.fail("missing DOS signature")
        pe = self.u32(60)
        if pe < 64 or self.take(pe, 4) != b"PE\0\0":
            self.fail("invalid PE signature")
        machine, count, _, _, _, optsize, flags = self.unpack("<HHIIIHH", pe + 4)
        if machine != 0x14c or not 1 <= count <= 96 or not flags & 2:
            self.fail("expected executable x86 PE image")
        self.dll = bool(flags & 0x2000)
        opt = pe + 24
        self.take(opt, optsize)
        if optsize < 96 or self.u16(opt) != 0x10b:
            self.fail("expected PE32 optional header")
        self.entry = self.u32(opt + 16)
        self.image_base = self.u32(opt + 28)
        self.image_size = self.u32(opt + 56)
        self.headers = self.u32(opt + 60)
        n = self.u32(opt + 92)
        if n > 16 or 96 + 8 * n > optsize:
            self.fail("invalid data directory count")
        table = opt + optsize
        if not table + count * 40 <= self.headers <= len(self.data):
            self.fail("invalid header size")
        if self.image_size < self.headers:
            self.fail("invalid virtual image size")
        self.dirs = [self.unpack("<II", opt + 96 + 8*i) for i in range(n)]
        self.sections = []
        raw_ranges, virtual_ranges = [], []
        for i in range(count):
            off = table + 40*i
            name = self.take(off, 8).split(b"\0", 1)[0].decode("ascii", "replace")
            vs, va, rs, rp = self.unpack("<IIII", off + 8)
            extent = max(vs, rs)
            if extent:
                if va < self.headers or va + extent > self.image_size:
                    self.fail("section outside virtual image")
                virtual_ranges.append((va, va + extent))
            if rs:
                if rp < self.headers:
                    self.fail("section overlaps headers")
                self.take(rp, rs)
                raw_ranges.append((rp, rp + rs))
            self.sections.append((name, va, vs, rp, rs))
        for ranges in (raw_ranges, virtual_ranges):
            ordered = sorted(ranges)
            if any(a[1] > b[0] for a, b in zip(ordered, ordered[1:])):
                self.fail("overlapping sections")
        if self.entry:
            self.rva(self.entry, 1)
        elif not self.dll:
            self.fail("missing executable entry point")

    def fail(self, message):
        raise ValueError(f"{self.name}: {message}")

    def take(self, off, size):
        if off < 0 or size < 0 or off + size > len(self.data):
            self.fail("truncated or out-of-range file data")
        return self.data[off:off+size]

    def unpack(self, fmt, off):
        return struct.unpack(fmt, self.take(off, struct.calcsize(fmt)))

    def u16(self, off):
        return self.unpack("<H", off)[0]

    def u32(self, off):
        return self.unpack("<I", off)[0]

    def rva(self, addr, size):
        if addr < 0 or size < 1:
            self.fail("invalid RVA range")
        if addr + size <= self.headers:
            return addr
        for _, va, _, rp, rs in self.sections:
            if va <= addr and addr + size <= va + rs:
                return rp + addr - va
        self.fail(f"unmapped file RVA 0x{addr:x}")

    def directory(self, index):
        addr, size = self.dirs[index] if index < len(self.dirs) else (0, 0)
        if bool(addr) != bool(size):
            self.fail(f"incomplete directory {index}")
        return addr, size

    def cstring(self, addr):
        result = bytearray()
        for i in range(1024):
            value = self.take(self.rva(addr + i, 1), 1)
            if value == b"\0":
                if not result:
                    self.fail("empty import name")
                try:
                    return result.decode("ascii")
                except UnicodeError:
                    self.fail("non-ASCII import name")
            result.extend(value)
        self.fail("unterminated import name")

    def imports(self):
        addr, size = self.directory(1)
        if not addr:
            return []
        if size < 20 or size > 20 * 4096:
            self.fail("invalid import descriptor size")
        self.rva(addr, size)
        names = set()
        for i in range(size // 20):
            fields = self.unpack("<IIIII", self.rva(addr + i*20, 20))
            if not any(fields):
                return sorted(names)
            original, _, _, name, first = fields
            if not name or not first:
                self.fail("invalid import descriptor")
            self.rva(first, 4)
            if original:
                self.rva(original, 4)
            names.add(self.cstring(name).lower())
        self.fail("missing import descriptor terminator")

    def versions(self):
        base, size = self.directory(2)
        if not base:
            return []
        if size < 16 or size > MAX_FILE:
            self.fail("invalid resource directory")
        def loc(rel, length):
            if rel < 0 or rel + length > size:
                self.fail("resource outside directory")
            return self.rva(base + rel, length)
        def entries(rel):
            off = loc(rel, 16)
            named, ids = self.unpack("<HH", off + 12)
            if named + ids > 4096:
                self.fail("too many resource entries")
            if named + ids == 0:
                return []
            off = loc(rel + 16, (named + ids)*8)
            return [self.unpack("<II", off+i*8) for i in range(named+ids)]
        results = []
        for kind, branch in entries(0):
            if kind != 16:
                continue
            if not branch & 0x80000000:
                self.fail("invalid version resource type")
            for _, language_dir in entries(branch & 0x7fffffff):
                if not language_dir & 0x80000000:
                    self.fail("invalid version resource name")
                for lang, leaf in entries(language_dir & 0x7fffffff):
                    if lang & 0x80000000 or leaf & 0x80000000:
                        self.fail("invalid version resource language")
                    addr, length, _, _ = self.unpack("<IIII", loc(leaf, 16))
                    if not 6 <= length <= 65536:
                        self.fail("invalid version resource length")
                    block = self.take(self.rva(addr, length), length)
                    total, value_len, value_type = struct.unpack_from("<HHH", block)
                    key = "VS_VERSION_INFO\0".encode("utf-16le")
                    value_off = (6 + len(key) + 3) & ~3
                    if (total > length or value_type != 0 or value_len < 52
                            or value_off + value_len > total
                            or block[6:6+len(key)] != key):
                        self.fail("malformed VS_VERSION_INFO")
                    signature, _, ms, ls = struct.unpack_from("<IIII", block, value_off)
                    if signature != 0xfeef04bd:
                        self.fail("invalid VS_FIXEDFILEINFO signature")
                    results.append({"language_id": lang,
                                    "file_version": [ms >> 16, ms & 65535, ls >> 16, ls & 65535]})
                    if len(results) > 256:
                        self.fail("too many version resources")
        return sorted(results, key=lambda x: (x["language_id"], x["file_version"]))

    def report(self):
        return {"architecture": "x86", "format": "PE32", "dll": self.dll,
                "entry_rva": self.entry, "image_base": self.image_base,
                "image_size": self.image_size,
                "sections": [s[0] for s in self.sections],
                "imports": self.imports(), "versions": self.versions()}
