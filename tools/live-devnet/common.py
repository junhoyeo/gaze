"""Shared local-devnet configuration; no remote deployment or wallet keys."""
import hashlib
import json
import os
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = Path(os.environ.get('GAZE_BUILD_DIR', ROOT/'build/live')).resolve()

def toolchain():
    data = json.loads((BUILD/'toolchain.json').read_text())
    expected = (ROOT/'.gno-version').read_text().strip()
    if data['gnoRevision'] != expected:
        raise ValueError('toolchain revision differs from .gno-version; rebuild all three binaries')
    for name in ('gno', 'gnodev', 'gnokey'):
        actual = hashlib.sha256((BUILD/'bin'/name).read_bytes()).hexdigest()
        if actual != data['binaries'][name]:
            raise ValueError(name+' checksum differs from the pinned build manifest')
    return data

def environment():
    data = toolchain()
    env = dict(os.environ)
    env['GNOROOT'] = data['source']
    env['GNOHOME'] = str(BUILD/'node-home')
    return env


def package_path(directory):
    with (directory / 'gnomod.toml').open('rb') as mod:
        return tomllib.load(mod)['module']


def realm_path(name):
    return package_path(ROOT / 'r' / 'gaze' / name)


def source_digest(root, check_source=None):
    """Hash local relative paths while checking the node's actual module paths."""
    digest = hashlib.sha256()
    for kind in ('p', 'r'):
        base = root / kind / 'gaze'
        sources = sorted(f for f in base.rglob('*.gno')
                         if not f.name.endswith(('_test.gno', '_filetest.gno')))
        if not sources:
            raise ValueError(f'no production sources under {base}')
        for file in sources:
            relative = file.relative_to(root).as_posix()
            data = file.read_bytes()
            if check_source is not None:
                check_source(package_path(file.parent) + '/' + file.name, relative, data)
            digest.update(relative.encode() + b'\0' + hashlib.sha256(data).digest())
    return digest.hexdigest()
