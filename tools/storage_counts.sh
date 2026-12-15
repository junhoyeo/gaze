#!/usr/bin/env bash
# Counts the vault's stored records across growing histories (VAULT-SPEC D8 and
# section 7): positions by the right they keep, scale records, price
# checkpoints and pool snapshots, issuer records and router share balances, for
# one to eight closed markets and zero to thirty-two depletion rounds. It uses
# the measurement file tools/storage_counts_test.gno from the working tree
# for every run. Only the router and its dependencies come from the selected
# revision, or the working tree for ".". The counts are records, never bytes.
# The MONEY lines give the collateral and the shares every account ends with.
# With two arguments it runs both, prints both outputs and fails unless their
# MONEY lines are identical. "." names the working tree. The regular suite does
# not run this measurement.
#
#   tools/storage_counts.sh [rev]
#   tools/storage_counts.sh <rev> <rev>
set -euo pipefail
cd "$(dirname "$0")/.."
: "${GNOROOT:?set GNOROOT to a gnolang/gno checkout}"

if [ "$#" -eq 2 ]; then
	first="$(tools/storage_counts.sh "$1")" || { printf '%s\n' "$first" >&2; exit 1; }
	second="$(tools/storage_counts.sh "$2")" || { printf '%s\n' "$second" >&2; exit 1; }
	printf '== %s\n%s\n== %s\n%s\n' "$1" "$first" "$2" "$second"
	if ! diff <(grep '^MONEY' <<<"$first") <(grep '^MONEY' <<<"$second"); then
		echo "MONEY lines differ between $1 and $2" >&2
		exit 1
	fi
	echo "MONEY lines identical between $1 and $2: $(grep -c '^MONEY' <<<"$second")"
	exit 0
fi

rev="${1:-.}"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
if [ "$rev" != "." ]; then
	git archive "$rev" p r gnowork.toml | tar -x -C "$scratch"
else
	cp -R p r gnowork.toml "$scratch/"
fi
# Older revisions archive other module paths: gno.land/{p,r}/gauge before the
# gaze rename, and gno.land/{p,r}/gaze before the move to the deployer's
# namespace. Normalize the archive to the current module paths so the current
# measurement file compiles against it and both revisions of a comparison
# derive identical market and share ids.
namespace="$(sed -n 's|^module = "gno.land/r/\(.*\)/gaze/router"$|\1|p' r/gaze/router/gnomod.toml)"
: "${namespace:?cannot read the namespace from r/gaze/router/gnomod.toml}"
if [ -d "$scratch/r/gauge" ]; then
	mv "$scratch/r/gauge" "$scratch/r/gaze"
	mv "$scratch/p/gauge" "$scratch/p/gaze"
	grep -rl gauge "$scratch" | xargs sed -i.bak 's/gauge/gaze/g'
fi
archived="$(grep -rlE 'gno\.land/[pr]/gaze/' "$scratch" || true)"
if [ -n "$archived" ]; then
	printf '%s\n' "$archived" | xargs sed -i.bak -E "s#gno\.land/([pr])/gaze/#gno.land/\1/$namespace/gaze/#g"
fi
find "$scratch" -name '*.bak' -delete

cp tools/storage_counts_test.gno "$scratch/r/gaze/router/"

status=0
(cd "$scratch" && gno test ./r/gaze/router -run '^TestStorageCounts' -v) >"$scratch/run.log" 2>&1 || status=$?
grep -E '^(STORAGE|MONEY)' "$scratch/run.log" || true
if [ "$status" -ne 0 ]; then
	grep -v '^--- GAS' "$scratch/run.log" | tail -n 40
	exit "$status"
fi
if ! grep -q '^MONEY ' "$scratch/run.log" || ! grep -q '^STORAGE ' "$scratch/run.log"; then
	echo "missing account balances or storage measurements for $rev" >&2
	exit 1
fi
