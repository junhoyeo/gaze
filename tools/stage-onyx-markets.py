#!/usr/bin/env python3
"""Stage only the markets presentation realm for the existing Onyx v2 ABI."""
import argparse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'r/gaze/markets'
REALM_ROOT = '/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='new directory for the publishable package')
    out = parser.parse_args().out
    files = ('gnomod.toml', 'markets.gno', 'settlement.gno', 'portfolio.gno', 'book.gno', 'vault.gno', 'adena.gno')
    contents = {name: (SOURCE / name).read_text() for name in files}
    if any(REALM_ROOT not in source for source in contents.values()):
        raise SystemExit('unexpected markets realm prefix; review the path mapping')
    out.mkdir(parents=True)
    for name, source in contents.items():
        (out / name).write_text(source.replace(REALM_ROOT, REALM_ROOT + 'v2/'))
    print(out.resolve())


if __name__ == '__main__':
    main()
