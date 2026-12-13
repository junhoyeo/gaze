#!/usr/bin/env bash
# Run from a clean checkout. Use a private copy for both generated fixtures:
# a failed comparison must never replace the small test in the checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${GNOROOT:?set GNOROOT to a gnolang/gno checkout}"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
fixture=r/gauge/router/vaultside_model_test.gno
model=tools/vault_side_model.py
mkdir -p "$scratch/tools"
cp -R p r gnowork.toml "$scratch/"
cp "$model" "$scratch/$model"

echo '== regenerate and compare the compact fixture'
(cd "$scratch" && python3 "$model")
cmp "$fixture" "$scratch/$fixture"

echo '== replay the same histories with additional claims'
python3 "$model" --timing

echo '== compare the full model histories with Gno in the private copy'
python3 "$model" --full "$scratch/$fixture"
(cd "$scratch" && gno test ./r/gauge/router -run '^TestVaultSideModel$')

echo '== run the regular suite, including the compact fixture'
gno test ./...

echo '== check real transactions on a new local dev chain'
tools/node_rollback_check.sh
