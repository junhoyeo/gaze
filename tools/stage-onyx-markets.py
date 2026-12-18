#!/usr/bin/env python3
"""Stage only the markets presentation realm for the existing Onyx v2 ABI."""
import argparse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'r/gaze/markets'
REALM_ROOT = '/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/'

# Keep the v2 presentation independent of the unified router and pmrouter ABI.
V2_ACTIONS = '''package markets

func executionPage(section, rest string) string { return "" }
func individualLink(raw string) string          { return "" }
func individualMarketLink(id string) string     { return "" }

func configureWallet(d *walletDraft, pkg string) bool {
	return d.configure(pkg, "BuyWithPolicy", "SellWithSweep", 10000000)
}

func tradeLinks(id string) string {
	return "- " + actionForm("Buy YES", "router", "BuyWithPolicy", id, "&allowVaultMint=false&buyYes=true") + "\\n" +
		"- " + actionForm("Buy NO", "router", "BuyWithPolicy", id, "&allowVaultMint=false&buyYes=false") + "\\n" +
		"- " + actionForm("Sell shares", "router", "SellWithSweep", id, "") + "\\n\\n"
}
'''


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
    (out / 'actions.gno').write_text(V2_ACTIONS)
    print(out.resolve())


if __name__ == '__main__':
    main()
