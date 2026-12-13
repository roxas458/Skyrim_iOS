"""Portable regressions for incremental host builds, using a local C compiler."""
import errno
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
from ios_object_cache import ObjectCache, digest


class CacheTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        base = Path(work.name) / 'Work #1 $test'
        base.mkdir()
        self.source = base / 'temporary.c'
        self.header = base / 'version.h'
        self.depfile = base / 'unit.d'
        self.object = base / 'unit.o'
        self.cache = base / 'cache'
        self.cache.mkdir()
        self.source.write_text('#include "version.h"\nint version(void) { return VERSION; }\n')
        self.header.write_text('#define VERSION 1\n')
        self.key = digest(self.source)
        subprocess.run(['cc', '-MMD', '-MT', 'object', '-MF', self.depfile,
                        '-c', self.source, '-o', self.object], check=True)

    def store(self):
        return Path(ObjectCache(self.cache).store(self.key, self.depfile, self.object, self.source))

    def lookup(self):
        return ObjectCache(self.cache).lookup(self.key)

    def test_temporary_source_and_header_changes(self):
        old = self.cache / 'foreign.o'
        old.write_bytes(b'other project')
        marker = self.cache / 'manifest.json'
        marker.write_text('{}')
        saved = self.store()
        self.assertNotEqual(saved, self.object)
        self.source.unlink()
        self.assertEqual(self.lookup(), str(saved))
        self.header.write_text('#define VERSION 2\n')
        self.assertIsNone(self.lookup())
        self.header.unlink()
        self.assertIsNone(self.lookup())
        self.assertEqual(old.read_bytes(), b'other project')
        self.assertTrue(marker.exists())

    def test_damaged_records_and_object(self):
        record = self.cache / (self.key + '.json')
        for bad in ['{', '[]', '{"entries":null}', '{"entries":[{"deps":[]}, 1, null]}']:
            record.write_text(bad)
            self.assertIsNone(self.lookup())
        saved = self.store()
        valid = record.read_text()
        saved.write_bytes(b'truncated')
        self.assertIsNone(self.lookup())
        record.write_text(json.dumps({'entries': [
            dict(json.loads(valid)['entries'][0], object=str(saved), osha=digest(saved))
        ]}))
        self.assertIsNone(self.lookup())

    def test_cross_volume_cache(self):
        replace = os.replace

        def cross_volume(source, dest):
            if source == self.object:
                raise OSError(errno.EXDEV, 'different volumes')
            return replace(source, dest)

        with patch('ios_object_cache.os.replace', side_effect=cross_volume):
            saved = self.store()
        self.assertEqual(saved.read_bytes(), self.object.read_bytes())
        self.assertEqual(self.lookup(), str(saved))

    def test_broken_depfile_cannot_create_empty_hit(self):
        self.depfile.write_text('broken rule')
        self.assertEqual(self.store(), self.object)
        self.assertIsNone(self.lookup())


if __name__ == '__main__':
    unittest.main()
