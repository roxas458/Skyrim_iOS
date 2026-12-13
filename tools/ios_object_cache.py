"""Incremental Clang object cache used by the iOS and Catalyst builders."""
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tempfile


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


def read_deps(depfile, compiled_source):
    """Decode the single -MMD -MT object rule, retaining symlink spellings."""
    rule = depfile.read_text().replace('\\\n', ' ')
    target, _, rest = rule.partition(':')
    if target != 'object' or '\n' in rest.strip():
        raise ValueError(f'Unexpected dependency rule in {depfile}')
    # Clang makefiles quote whitespace, # and $, including for app paths
    # such as "$HOME/Work #1/Game Project".
    paths = set()
    for word in re.findall(r'(?:\\.|[^\s\\])+', rest):
        token = re.sub(r'\\([\s#\\])', r'\1', word).replace('$$', '$')
        paths.add(os.path.abspath(token))
    # Instrumented sources are temporary and already hashed into the key.
    source = os.path.abspath(compiled_source)
    if source not in paths:
        raise ValueError(f'Missing source in {depfile}')
    paths.remove(source)
    return sorted(paths)


def _object_name(key, deps):
    data = json.dumps([key, deps], sort_keys=True).encode()
    return hashlib.sha256(data).hexdigest() + '.o'


def _publish_object(built, obj):
    try:
        os.replace(built, obj)
    except OSError as error:
        if error.errno != errno.EXDEV:
            raise
        # The private cache may live on a different volume. A partial copy
        # must never be visible to a linker using that cache.
        with tempfile.TemporaryDirectory(dir=obj.parent) as staging:
            pending = Path(staging) / obj.name
            shutil.copyfile(built, pending)
            os.replace(pending, obj)


class ObjectCache:
    def __init__(self, path):
        self.path = path
        self.path.mkdir(parents=True, exist_ok=True)
        self.hashes = {}

    def _entries(self, key):
        try:
            entries = json.loads((self.path / (key + '.json')).read_text())['entries']
        except (OSError, ValueError, TypeError, KeyError):
            return
        if not isinstance(entries, list):
            return
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            deps = entry.get('deps')
            if not isinstance(deps, dict) or entry.get('object') != _object_name(key, deps):
                continue
            if all(os.path.isabs(path) and isinstance(value, str) and len(value) == 64
                   for path, value in deps.items()):
                yield entry

    def _hash(self, path):
        if path not in self.hashes:
            self.hashes[path] = digest(Path(path))
        return self.hashes[path]

    def lookup(self, key):
        for entry in self._entries(key):
            try:
                if all(self._hash(p) == want for p, want in entry['deps'].items()):
                    obj = self.path / entry['object']
                    if obj.is_file() and not obj.is_symlink() and digest(obj) == entry.get('osha'):
                        return str(obj)
            except (OSError, ValueError):
                continue  # Missing header, unreadable object or damaged record. Recompile.

    def store(self, key, depfile, built, compiled_source):
        try:
            deps = {p: self._hash(p) for p in read_deps(depfile, compiled_source)}
        except (OSError, ValueError) as error:
            print(f'object cache: skipping {compiled_source}: {error}', flush=True)
            return str(built)
        obj = self.path / _object_name(key, deps)
        _publish_object(built, obj)
        entry = {'deps': deps, 'object': obj.name, 'osha': digest(obj)}
        previous = [e for e in self._entries(key) if e['object'] != obj.name]
        record = self.path / (key + '.json')
        with tempfile.TemporaryDirectory(dir=self.path) as staging:
            pending = Path(staging) / record.name
            pending.write_text(json.dumps({'entries': [entry] + previous[:5]}))
            os.replace(pending, record)
        return str(obj)
