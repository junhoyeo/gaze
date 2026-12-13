#!/usr/bin/env bash
# Counts the vault's stored records across growing histories (VAULT-SPEC D8 and
# section 7): positions by the right they keep, scale records, price
# checkpoints and pool snapshots, issuer records and router share balances, for
# one to eight closed markets and zero to thirty-two depletion rounds. It runs
# tools/storage_counts_test.gno inside a private copy of the router package,
# taken from the working tree or from the revision given as the first argument,
# and prints the measurement lines. The counts are stored entries, never bytes.
# The regular suite does not run this measurement.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${GNOROOT:?set GNOROOT to a gnolang/gno checkout}"

rev="${1:-}"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
if [ -n "$rev" ]; then
	git archive "$rev" p r gnowork.toml | tar -x -C "$scratch"
else
	cp -R p r gnowork.toml "$scratch/"
fi
cp tools/storage_counts_test.gno "$scratch/r/gauge/router/"

status=0
(cd "$scratch" && gno test ./r/gauge/router -run '^TestStorageCounts' -v) >"$scratch/run.log" 2>&1 || status=$?
grep '^STORAGE' "$scratch/run.log" || true
if [ "$status" -ne 0 ]; then
	tail -n 40 "$scratch/run.log"
fi
exit "$status"
