"""Shared local-devnet configuration; no remote deployment or wallet keys."""
import hashlib
import json
import os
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
