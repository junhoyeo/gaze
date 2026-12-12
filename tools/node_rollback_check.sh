#!/usr/bin/env bash
#
# Node level rollback check for the router.
#
# The paid router entry points run their effects first and call
# runtime.AssertOriginCall at the end of their body. They rely on the chain to
# revert the whole message, including the coins it sent, when the call aborts.
# Unit tests cannot show this, because revive keeps the effects of the aborted
# call, so this script asks a real node.
#
# It starts its own gnodev, recovers the gnodev deployer key into a temporary key
# home, and sends real transactions on chain id dev. Every failing transaction is
# broadcast without simulation, so it is included in a block and pays its fee.
#
#   1. Setup: a MsgRun script bootstraps a router market with no seed. This is
#      also the positive control for realm state: the market count goes up.
#   2. A MsgCall that sends coins to a router entry point and then aborts (the
#      router credits the send before execution) leaves the router balance, the
#      caller balance apart from the fee, and the router Render unchanged.
#   3. A MsgRun script that bootstraps a second market, sends coins on, and then
#      panics leaves the same three values unchanged.
#   4. A MsgRun script that calls router.Buy with -send is refused, with the same
#      three values unchanged.
#   5. A MsgCall of router.Buy with -send fails before execution, because the
#      VM cannot pass a *uint256.Uint argument from a MsgCall. This step records
#      that limit: no paid router entry point can be paid on a real node yet, so
#      the paid Buy with an unreachable minSharesOut and its positive control
#      cannot run.
#   6. Positive control for coins: a MsgCall that pays wugnot.Deposit moves
#      exactly the send into that realm. No router entry point both reads a
#      MsgCall send and takes only primitive arguments.
#
# The script exits non-zero on any mismatch.
#
# Requirements: gnodev and gnokey on PATH, python3, and GNOROOT pointing at a
# gnolang/gno checkout.
#
#   export GNOROOT=/path/to/gnolang/gno
#   tools/node_rollback_check.sh
#
# Environment overrides: NODE_PORT (default 26657).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

: "${GNOROOT:?set GNOROOT to a gnolang/gno checkout}"
for tool in gnodev gnokey python3; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "$tool is not on PATH" >&2
		exit 1
	fi
done

NODE_PORT="${NODE_PORT:-26657}"
NODE_ADDR="127.0.0.1:$NODE_PORT"
CHAIN_ID="dev"
DEPLOYER="g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5"
MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
FEE=1000000
SEND=250000

if python3 -c 'import socket, sys; s = socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)' "$NODE_PORT"; then
	echo "port $NODE_PORT is already in use; set NODE_PORT to a free port" >&2
	exit 1
fi

WORK="$(mktemp -d)"
NODE_PID=""
cleanup() {
	if [ -n "$NODE_PID" ]; then
		kill "$NODE_PID" 2>/dev/null || true
		wait "$NODE_PID" 2>/dev/null || true
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT

echo "== starting gnodev on $NODE_ADDR"
# wugnot is preloaded: a lazy load during the run is a deployer transaction that
# would race the sequence numbers of the check's own transactions.
gnodev local --no-web --no-watch -node-rpc-listener "$NODE_ADDR" -paths gno.land/r/gnoland/wugnot . >"$WORK/gnodev.log" 2>&1 &
NODE_PID=$!
for _ in $(seq 1 60); do
	curl -sf -m 2 "http://$NODE_ADDR/status" >/dev/null && break
	if ! kill -0 "$NODE_PID" 2>/dev/null; then
		echo "gnodev exited:" >&2
		tail -20 "$WORK/gnodev.log" >&2
		exit 1
	fi
	sleep 1
done
curl -sf -m 2 "http://$NODE_ADDR/status" >/dev/null || {
	echo "gnodev did not answer on $NODE_ADDR" >&2
	exit 1
}

KEYS="$WORK/keys"
printf '%s\n\n\n' "$MNEMONIC" | gnokey add --recover --insecure-password-stdin -home "$KEYS" deployer >/dev/null 2>&1
TX_FLAGS=(-home "$KEYS" -remote "$NODE_ADDR" -chainid "$CHAIN_ID" -gas-fee "${FEE}ugnot"
	-gas-wanted 50000000 -broadcast -insecure-password-stdin)

FAILURES=0

# qeval EXPR prints the data line of a vm/qeval query.
qeval() {
	gnokey query vm/qeval -remote "$NODE_ADDR" -data "$1" | sed -n 's/^data: //p'
}

# balance ADDR prints the ugnot balance of an address.
balance() {
	gnokey query bank/balances/"$1" -remote "$NODE_ADDR" | sed -n 's/^data: //p' |
		python3 -c 'import re, sys; m = re.search(r"(\d+)ugnot", sys.stdin.read()); print(m.group(1) if m else 0)'
}

render() {
	qeval 'gno.land/r/gauge/router.Render("")'
}

# tx LABEL WANT ARGS... broadcasts a transaction without simulation and checks
# that it succeeded (WANT=ok) or failed with an error containing WANT.
tx() {
	local label="$1" want="$2"
	shift 2
	local out
	out="$(echo '' | gnokey maketx "$@" 2>&1 || true)"
	printf '%s\n' "$out" >"$WORK/last.out"
	local height
	height="$(printf '%s\n' "$out" | sed -n 's/^HEIGHT: *//p' | head -1)"
	if [ "$want" = "ok" ]; then
		if printf '%s\n' "$out" | grep -q '^OK!'; then
			echo "   $label: included at height $height, succeeded"
			return
		fi
		echo "   MISMATCH $label: expected success" >&2
	else
		if ! printf '%s\n' "$out" | grep -q '^OK!' && printf '%s\n' "$out" | grep -qF "$want"; then
			if [ -z "$height" ] || [ "$height" = "0" ]; then
				echo "   MISMATCH $label: the failure was not included in a block" >&2
			else
				echo "   $label: included at height $height, failed with \"$want\""
				return
			fi
		else
			echo "   MISMATCH $label: expected a failure containing \"$want\"" >&2
		fi
	fi
	printf '%s\n' "$out" | grep -v '^\s*/' | head -20 >&2
	FAILURES=$((FAILURES + 1))
}

# compare LABEL WANT GOT
compare() {
	if [ "$2" = "$3" ]; then
		echo "   $1: $3 (expected $2) ok"
	else
		echo "   MISMATCH $1: got $3, expected $2" >&2
		FAILURES=$((FAILURES + 1))
	fi
}

# snapshot records the router balance, the caller balance and the router view.
snapshot() {
	ROUTER_BAL="$(balance "$ROUTER")"
	CALLER_BAL="$(balance "$DEPLOYER")"
	VIEW="$(render)"
}

# unchanged LABEL checks the snapshot values after a failed transaction that
# paid the flat fee.
unchanged() {
	local router_before="$ROUTER_BAL" caller_before="$CALLER_BAL" view_before="$VIEW"
	snapshot
	compare "$1: router ugnot" "$router_before" "$ROUTER_BAL"
	compare "$1: caller ugnot" "$((caller_before - FEE))" "$CALLER_BAL"
	if [ "$view_before" = "$VIEW" ]; then
		echo "   $1: router Render unchanged ok"
	else
		echo "   MISMATCH $1: router Render changed" >&2
		echo "     before: $view_before" >&2
		echo "     after:  $VIEW" >&2
		FAILURES=$((FAILURES + 1))
	fi
}

# pkgaddr PATH prints the address the chain derives for a package path.
pkgaddr() {
	python3 - "$1" <<'PY'
import hashlib, sys

CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def polymod(values):
    gen = [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
    chk = 1
    for v in values:
        top = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ v
        for i in range(5):
            chk ^= gen[i] if (top >> i) & 1 else 0
    return chk


data, acc, bits = [], 0, 0
for byte in hashlib.sha256(("pkgPath:" + sys.argv[1]).encode()).digest()[:20]:
    acc, bits = acc << 8 | byte, bits + 8
    while bits >= 5:
        bits -= 5
        data.append(acc >> bits & 31)
if bits:
    data.append(acc << (5 - bits) & 31)
hrp = "g"
mod = polymod([ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp] + data + [0] * 6) ^ 1
print(hrp + "1" + "".join(CHARSET[d] for d in data + [mod >> 5 * (5 - i) & 31 for i in range(6)]))
PY
}

ROUTER="$(pkgaddr gno.land/r/gauge/router)"
WUGNOT="$(pkgaddr gno.land/r/gnoland/wugnot)"
echo "   router address: $ROUTER"
echo "   caller address: $DEPLOYER"

mkdir -p "$WORK/boot" "$WORK/panic" "$WORK/buy"
cat >"$WORK/boot/boot.gno" <<EOF
package main

import (
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/router"
)

func main(cur realm) {
	id, _ := router.BootstrapMarket(cross(cur), "Rollback check", address("$DEPLOYER"), 9999999999, false, "30", uint256.Zero(), address(""))
	println(id)
}
EOF

echo
echo "== 1. setup: bootstrap a market through MsgRun"
snapshot
markets_before="$(printf '%s' "$VIEW" | sed -n 's/.*bootstrapped markets: \([0-9]*\).*/\1/p')"
tx "bootstrap" ok run "${TX_FLAGS[@]}" deployer "$WORK/boot/boot.gno"
MARKET="$(grep -Eo '^[0-9a-f]{64}$' "$WORK/last.out" | head -1)"
echo "   market: $MARKET"
snapshot
compare "bootstrapped markets" "$((markets_before + 1))" \
	"$(printf '%s' "$VIEW" | sed -n 's/.*bootstrapped markets: \([0-9]*\).*/\1/p')"

echo
echo "== 2. MsgCall that sends ${SEND}ugnot to the router and aborts"
tx "UpdateTwap on an unknown market" "market is not bootstrapped" \
	call -pkgpath gno.land/r/gauge/router -func UpdateTwap -args no-such-market \
	-send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer
unchanged "aborted MsgCall"

cat >"$WORK/panic/panic.gno" <<EOF
package main

import (
	"chain"
	"chain/banker"

	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/router"
)

func main(cur realm) {
	router.BootstrapMarket(cross(cur), "Rolled back", address("$DEPLOYER"), 9999999999, false, "30", uint256.Zero(), address(""))
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(cur.Address(),
		address("$ROUTER"), chain.NewCoins(chain.NewCoin("ugnot", $SEND)))
	panic("abort after the effects")
}
EOF

echo
echo "== 3. MsgRun that bootstraps a market, pays the router and panics"
tx "bootstrap then panic" "abort after the effects" \
	run -max-send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer "$WORK/panic/panic.gno"
unchanged "panicking MsgRun"

cat >"$WORK/buy/buy.gno" <<EOF
package main

import (
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/router"
)

func main(cur realm) {
	out, source := router.Buy(cross(cur), "$MARKET", true, uint256.NewUint($SEND), uint256.Zero(), address(""))
	println(out.String(), source)
}
EOF

echo
echo "== 4. MsgRun script that pays router.Buy with -send ${SEND}ugnot"
tx "script payer" "collateral can only be paid by a direct user call" \
	run -send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer "$WORK/buy/buy.gno"
unchanged "script payer"

echo
echo "== 5. MsgCall of router.Buy with -send ${SEND}ugnot"
tx "paid Buy" "unexpected type in contract arg" \
	call -pkgpath gno.land/r/gauge/router -func Buy -args "$MARKET" -args true \
	-args "$SEND" -args 0 -args "$DEPLOYER" \
	-send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer
unchanged "paid Buy"
echo "   no paid router entry point can take a MsgCall payment on this node, so the"
echo "   paid Buy with an unreachable minSharesOut and its positive control cannot run"

echo
echo "== 6. positive control: MsgCall that pays wugnot.Deposit with ${SEND}ugnot"
# No router entry point both reads a MsgCall send and takes only primitive
# arguments, and the VM refuses a send that the called function never reads, so
# the coin control uses the wugnot realm of the examples.
wugnot_before="$(balance "$WUGNOT")"
caller_before="$(balance "$DEPLOYER")"
tx "wugnot Deposit" ok \
	call -pkgpath gno.land/r/gnoland/wugnot -func Deposit \
	-send "${SEND}ugnot" "${TX_FLAGS[@]}" deployer
storage_fee="$(sed -n 's/^STORAGE FEE: *\([0-9]*\)ugnot.*/\1/p' "$WORK/last.out")"
compare "wugnot ugnot" "$((wugnot_before + SEND))" "$(balance "$WUGNOT")"
compare "caller ugnot" "$((caller_before - SEND - FEE - ${storage_fee:-0}))" "$(balance "$DEPLOYER")"

echo
if [ "$FAILURES" -ne 0 ]; then
	echo "FAIL: $FAILURES mismatches" >&2
	exit 1
fi
echo "PASS: every failed transaction left the router and the caller unchanged apart from the fee"
