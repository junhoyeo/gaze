#!/usr/bin/env bash
#
# Live demonstration of the cross chain state oracle.
#
# The script fetches real proofs from public JSON-RPC nodes, writes them into a
# throwaway Gno package under live/, and runs the whole settlement path against
# the live bytes: header attestation, storage proof verification, two block price
# average, and market resolution. When a gnodev node is listening it also asks the
# node for the realm views and for one verification through vm/qeval.
#
# Requirements: python3 with pycryptodome, the gno tool, and GNOROOT pointing at a
# gnolang/gno checkout.
#
#   export GNOROOT=/path/to/gnolang/gno
#   tools/demo_state_oracle.sh
#
# Environment overrides: ETH_RPC, POL_RPC, GAP_SECONDS, NODE_RPC, SKIP_NODE.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

: "${GNOROOT:?set GNOROOT to a gnolang/gno checkout}"
if ! command -v gno >/dev/null 2>&1; then
	echo "gno is not on PATH" >&2
	exit 1
fi

ETH_RPC="${ETH_RPC:-https://ethereum-rpc.publicnode.com}"
POL_RPC="${POL_RPC:-https://polygon-bor-rpc.publicnode.com}"
GAP_SECONDS="${GAP_SECONDS:-45}"
NODE_RPC="${NODE_RPC:-http://127.0.0.1:26657}"

PAIR="0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc"
POOL="0x45dDa9cb7c25131DF268515131f647d726f50608"

SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== fetching live proofs"
python3 tools/fetch_eth_proof.py \
	--rpc "$POL_RPC" --chain-id 137 --address "$POOL" \
	--slot 0x4 --slot 0x6 --attest --attest-seed "$SEED" \
	--out "$WORK/polygon.json" --gno-out "$WORK/polygon.gno" \
	--gno-package live --gno-var livePolygonPool --qeval-out "$WORK/verify.qeval"

python3 tools/fetch_eth_proof.py \
	--rpc "$ETH_RPC" --chain-id 1 --address "$PAIR" \
	--slot 0x8 --slot 0x9 --slot 0xa \
	--blocks 2 --gap-seconds "$GAP_SECONDS" --require-change --attest --attest-seed "$SEED" \
	--out "$WORK/pair.json" --gno-out "$WORK/pair.gno" \
	--gno-package live --gno-var liveEthereumPair

echo
echo "== assembling the live package under live/"
mkdir -p live
printf 'module = "gno.land/r/gauge/live"\ngno = "0.9"\n' >live/gnomod.toml
printf '// Package live holds the fixtures of one demo run.\npackage live\n' >live/doc.gno
python3 - "$WORK" <<'PY'
import sys

work = sys.argv[1]


def split(path):
    text = open(path, encoding="utf-8").read()
    index = text.index("\nvar ")
    return text[:index].rstrip(), text[index + 1 :].rstrip()


head, body = split(work + "/polygon.gno")
parts = [head, "", body]
for name in ["pair.gno"]:
    _, extra = split(work + "/" + name)
    parts += ["", extra]
open("live/fixtures_test.gno", "w", encoding="utf-8").write("\n".join(parts) + "\n")
PY
cp tools/demo_live_test.gno live/live_test.gno

echo
echo "== running the settlement path against the live proofs"
gno test ./live -v 2>&1 | grep -v "GAS:" | sed '/^$/d'

if [ "${SKIP_NODE:-0}" = "1" ]; then
	exit 0
fi

echo
echo "== asking the node at $NODE_RPC"
NODE_STARTED=0
if ! curl -sf -m 3 "$NODE_RPC/status" >/dev/null; then
	if command -v gnodev >/dev/null 2>&1; then
		echo "starting gnodev for the node checks"
		gnodev local --no-web --no-watch . >"$WORK/gnodev.log" 2>&1 &
		NODE_PID=$!
		NODE_STARTED=1
		for _ in $(seq 1 40); do
			curl -sf -m 2 "$NODE_RPC/status" >/dev/null && break
			sleep 2
		done
	fi
fi
if ! curl -sf -m 3 "$NODE_RPC/status" >/dev/null; then
	echo "no node is listening at $NODE_RPC, so the node checks are skipped."
	echo "start one with: gnodev local --no-web ."
	exit 0
fi

for realm in shares amm pamm pm router orderbook pmrouter resolver gaspm stateoracle; do
	expr="gno.land/r/gauge/$realm.Render(\"\")"
	data="$(printf '%s' "$expr" | base64 -w0)"
	answer="$(curl -sf -m 30 "$NODE_RPC/abci_query?path=%22vm/qeval%22&data=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$data")" || true)"
	echo "   $realm: $(printf '%s' "$answer" | python3 -c '
import base64, json, sys
try:
    body = json.load(sys.stdin)["result"]["response"]
    raw = body.get("ResponseBase", {}).get("Data")
    text = base64.b64decode(raw).decode(errors="replace") if raw else json.dumps(body)
    print(text.strip().replace("\n", " | ")[:160])
except Exception as error:
    print("no answer:", error)
')"
done

echo
echo "== verifying one live slot through the node"
data="$(base64 -w0 <"$WORK/verify.qeval")"
answer="$(curl -sf -m 60 "$NODE_RPC/abci_query?path=%22vm/qeval%22&data=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$data")" || true)"
printf '%s' "$answer" | python3 -c '
import base64, json, sys
try:
    body = json.load(sys.stdin)["result"]["response"]
    raw = body.get("ResponseBase", {}).get("Data")
    print("   VerifyHex ->", base64.b64decode(raw).decode(errors="replace").strip() if raw else json.dumps(body)[:300])
except Exception as error:
    print("   no answer:", error)
'

if [ "$NODE_STARTED" = "1" ]; then
	kill "$NODE_PID" 2>/dev/null || true
fi
