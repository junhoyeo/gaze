#!/usr/bin/env bash
#
# Live demonstration of the cross chain state oracle.
#
# The script fetches real proofs from public JSON-RPC nodes and settles markets
# from them twice. First it writes the captures into a throwaway Gno package under
# live/ and runs the settlement path with `gno test`. Then it sends the same path to
# a gnodev node as three `gnokey maketx run` transactions, so the markets persist
# in the node, and reads the realm views back from the node.
#
# Requirements: python3 with pycryptodome, the gno, gnodev, and gnokey tools, and
# GNOROOT pointing at a gnolang/gno checkout.
#
#   export GNOROOT=/path/to/gnolang/gno
#   tools/demo_state_oracle.sh
#
# Environment overrides: ETH_RPC, POL_RPC, GAP_SECONDS, NODE_RPC, SKIP_NODE.
#
# The node part needs a node that it starts itself. A node that is already
# listening at NODE_RPC is refused, because its state is not the state that the
# transactions expect.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

: "${GNOROOT:?set GNOROOT to a gnolang/gno checkout}"
for tool in gno gnodev gnokey; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "$tool is not on PATH" >&2
		exit 1
	fi
done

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
echo "== assembling the live package under live/ and the node transactions"
mkdir -p live
printf 'module = "gno.land/r/gauge/live"\ngno = "0.9"\n' >live/gnomod.toml
printf '// Package live holds the fixtures of one demo run.\npackage live\n' >live/doc.gno
python3 tools/demo_assemble.py "$WORK"
cp tools/demo_live_test.gno live/live_test.gno

echo
echo "== running the settlement path against the live proofs"
gno test ./live -v 2>&1 | grep -v "GAS:" | sed '/^$/d'

if [ "${SKIP_NODE:-0}" = "1" ]; then
	exit 0
fi

echo
echo "== settling the same markets in a gnodev node at $NODE_RPC"
if curl -sf -m 3 "$NODE_RPC/status" >/dev/null; then
	echo "a node is already listening at $NODE_RPC; stop it or set SKIP_NODE=1" >&2
	exit 1
fi
gnodev local --no-web --no-watch . >"$WORK/gnodev.log" 2>&1 &
NODE_PID=$!
trap 'kill "$NODE_PID" 2>/dev/null || true; rm -rf "$WORK"' EXIT
for _ in $(seq 1 60); do
	curl -sf -m 2 "$NODE_RPC/status" >/dev/null && break
	sleep 2
done
if ! curl -sf -m 3 "$NODE_RPC/status" >/dev/null; then
	echo "gnodev did not start; its log follows" >&2
	cat "$WORK/gnodev.log" >&2
	exit 1
fi

# gnodev funds its default deployer from the integration test mnemonic. A key
# home under the work directory keeps the demo key out of the user keybase.
DEPLOYER_MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
printf '%s\n\n' "$DEPLOYER_MNEMONIC" |
	gnokey add --recover --insecure-password-stdin --home "$WORK/keys" --force demo >/dev/null 2>&1

for tx in headers_and_storage average_from_proofs average_from_record; do
	echo "   $tx"
	printf '\n' | gnokey maketx run --home "$WORK/keys" --insecure-password-stdin \
		-gas-fee 100000000ugnot -gas-wanted 9000000000 -chainid dev -remote "$NODE_RPC" \
		demo "$WORK/node/$tx.gno" 2>&1 | grep -E '^(headers|storage market|average market|GAS USED|OK!)|panic|Error' |
		sed 's/^/      /'
done

echo
echo "== reading the realm views from the node"
for realm in pamm resolver stateoracle; do
	expr="gno.land/r/gauge/$realm.Render(\"\")"
	data="$(printf '%s' "$expr" | base64 | tr -d '\n')"
	query="$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$data")"
	curl -sf -m 60 "$NODE_RPC/abci_query?path=%22vm/qeval%22&data=$query" | python3 -c '
import ast, base64, json, sys
body = json.load(sys.stdin)["result"]["response"]
raw = body.get("ResponseBase", {}).get("Data")
text = base64.b64decode(raw).decode(errors="replace") if raw else json.dumps(body)
if text.startswith("("):
    text = ast.literal_eval(text[1 : text.rindex(" string)")])
for line in text.strip().splitlines():
    print("   " + line)
'
	echo
done

echo "== verifying one live slot through the node"
data="$(base64 <"$WORK/verify.qeval" | tr -d '\n')"
query="$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$data")"
curl -sf -m 60 "$NODE_RPC/abci_query?path=%22vm/qeval%22&data=$query" | python3 -c '
import base64, json, sys
body = json.load(sys.stdin)["result"]["response"]
raw = body.get("ResponseBase", {}).get("Data")
print("   VerifyHex ->", base64.b64decode(raw).decode(errors="replace").strip() if raw else json.dumps(body)[:300])
'
