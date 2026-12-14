#!/usr/bin/env python3
"""Run protocol tests with the dependencies from the same pinned Gno tree."""
import shutil
import subprocess
import tempfile
from pathlib import Path
from common import ROOT, BUILD, environment, toolchain

data = toolchain()
with tempfile.TemporaryDirectory(prefix='gaze-pinned-suite-') as directory:
    work = Path(directory)
    for name in ('p', 'r', 'tools'):
        shutil.copytree(ROOT/name, work/name)
    shutil.copyfile(ROOT/'gnowork.toml', work/'gnowork.toml')
    # avl's own tests import ufmt. Include it from the same source revision so
    # a fresh GNOHOME never fills this dependency from an unrelated live node.
    for relative in ('p/nt/avl/v0', 'p/nt/testutils/v0', 'p/nt/ufmt/v0', 'p/onbloc/uint256/v0'):
        shutil.copytree(Path(data['source'])/'examples/gno.land'/relative, work/relative)
    subprocess.run([str(BUILD/'bin/gno'), 'test', '-p', '4', './...'],
                   cwd=work, env=environment(), check=True)
