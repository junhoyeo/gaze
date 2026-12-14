#!/usr/bin/env python3
"""Run protocol tests with the dependencies from the same pinned Gno tree."""
import os
import shutil
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from common import ROOT, BUILD, environment, toolchain

jobs = int(os.environ.get('GNO_TEST_JOBS', '1'))
if not 1 <= jobs <= 16:
    raise ValueError('GNO_TEST_JOBS must be an integer between 1 and 16')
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
    # A multi-package Gno test process retains VM/package caches between
    # modules. Isolate modules so a long suite releases those objects rather
    # than making peak memory depend on every earlier module in the run.
    packages = sorted('./' + str(path.parent.relative_to(work))
                      for path in work.rglob('gnomod.toml'))
    env = environment()
    env.setdefault('GOMEMLIMIT', '768MiB')

    def check(package):
        result = subprocess.run([str(BUILD/'bin/gno'), 'test', '-p', '1', package],
                                cwd=work, env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return package, result.returncode, result.stdout

    failures = []
    with ThreadPoolExecutor(max_workers=jobs) as executor:
        pending = [executor.submit(check, package) for package in packages]
        for task in as_completed(pending):
            package, status, output = task.result()
            print(output, end='' if output.endswith('\n') else '\n', flush=True)
            if status:
                failures.append((package, status))
    if failures:
        raise SystemExit('failed or interrupted package processes: ' + repr(failures))
