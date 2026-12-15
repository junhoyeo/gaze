#!/usr/bin/env bash
#
# Node level check of wallet entry points, payments and rollback.
#
# Every paid entry point takes only MsgCall arguments: amounts are int64 and
# market bounds are decimal strings. A user pays with one MsgCall that sends
# exactly the amount. The router's paid entry points run their effects first
# and call runtime.AssertOriginCall at the end of their body, so they rely on
# the chain to revert the whole message, including the coins it sent, when the
# call aborts. Unit tests cannot show this, because revive keeps the effects of
# the aborted call, so this script asks a real node.
#
# It starts its own gnodev, recovers the gnodev deployer key into a temporary key
# home, and sends real transactions on chain id dev. Every failing transaction is
# broadcast without simulation, so it is included in a block and pays its fee.
#
#   1. A MsgCall of router.BootstrapMarket seeds a market with the exact -send:
#      the market count goes up and the market realm receives the seed.
#   2. A MsgCall that sends coins to a router entry point and then aborts leaves
#      the router balance, the caller balance apart from the fee, and the
#      router Render unchanged.
#   3. A MsgRun script that bootstraps a second market, sends coins on, and then
#      panics leaves the same three values unchanged.
#   4. A MsgRun script that calls router.Buy with -send is refused, with the same
#      three values unchanged: a script's coins never leave its caller.
#   5. Two MsgCalls of router.MintAndVault deposit into both vault sides. A
#      side sells only once the market's pool has held liquidity on both sides
#      for a full 1800 second window and the least reserve over that window
#      covers the side's offer (VAULT-SPEC D7). The pool is younger than that,
#      so the vault offers nothing yet. No router checkpoint is needed for a
#      quote: the checkpoints feed only the informational router.TwapPriceBps.
#   6. A paid MsgCall of router.Buy whose minSharesOut is one share more than
#      the buy delivers fails, with the same three values unchanged.
#      router.QuoteBuy reports the shares the buy delivers, none of them from
#      the vault.
#   7. The same Buy with a minSharesOut equal to what it delivers succeeds. The
#      AMM fills the buy and the vault's YES side keeps its shares.
#   8. One paid entry point of every other realm is called by MsgCall with the
#      exact -send, and the realm's balance or position changes by exactly the
#      amount: orderbook.CreateBidPool, pmrouter.MakeOrder, pamm.Split,
#      pm.BuyYes, resolver.CreateNumericMarketAndSeed and
#      gaspm.CreateMarketAndBuy. After the last call the market realm's free
#      reserve is zero.
#  8b. Orders fill at their exact prices on both books. The signer is the
#      maker and the taker. A pmrouter.MakeOrder bid of 12 coins for 20 YES
#      shares heads the live index. pmrouter.QuoteOrderFills prices a sale of 3
#      shares at 1 coin with limitPriceBps 6000 and stops at the bid for 6001.
#      pmrouter.FillOrdersThenSwap with the quoted arguments pays exactly that,
#      with nothing from the AMM. One more share, which pays nothing on a fresh
#      bid, then pays 1 through pmrouter.FillOrder, because the bid carries the
#      part of a coin it still owes. The maker claims the 4 shares, and
#      CancelOrder returns the other 10 coins and removes the bid from the
#      index. On the pooled book, orderbook.MintAndPool offers 5 YES shares at
#      4000 bps, and orderbook.FillAsk buys 1 of them for 1 coin, which leaves
#      a credit: orderbook.QuoteFillAsk prices one more share at 0 and four at
#      1, and orderbook.SweepAsks buys the four for 1 and refunds the other
#      coin it was sent. The empty level leaves the index, and its provider
#      claims 2 coins, the price of all five shares.
#   9. A MsgCall of pm.CreateMarket whose resolver argument is "ugnot" fails:
#      the chain passes an address argument as a string that nothing checks, so
#      the realm must refuse it.
#  10. A fresh market that its resolver, the signer, may close early gets two
#      paid MsgCalls of router.MintAndVault, a YES deposit for an address that
#      no key signs for and a NO deposit for the signer, and a paid
#      router.FundBudget. The resolver closes it through pamm. The first
#      router.SettleRebalanceBudget allocates the budget and reports zero
#      pairs, and no share moves. The script waits for new chain seconds and
#      requires bootstrap <= YES deposit < NO deposit < close, all within a
#      minute, so the two sides supply the vault for different times. L, the
#      scores, the pots and each provider's reward match the values this
#      script computes from those block times (VAULT-SPEC D6). Rewards are zero
#      while trading. From the close on, RewardOf and PositionOf preview the
#      exact reward, the inactive provider's included, while IncentiveState and
#      BudgetOf show the unfrozen budget until the settlement freezes it with
#      the same rewards. A repeated settlement allocates nothing. The resolver
#      resolves YES, and
#      router.FinalizeMarket finalizes the market with both deposits still in
#      place: router.IsFinalized reads true, the treasury receives nothing
#      because every share and every unit of the budget has an owner, the
#      router keeps the inactive provider's winning shares, both positions keep
#      their shares and rewards, and each withdrawal cooldown is still the six
#      hours its deposit set. A repeated FinalizeMarket moves no coin and emits
#      no second MarketFinalized event.
#  11. A fresh market with a NO deposit for the signer and a paid budget is
#      closed at a later chain second than the deposit and resolved NO, then
#      finalized before any settlement. The reward is zero while trading and
#      previewed in full after the close, while IncentiveState and BudgetOf
#      stay unfrozen. Finalization freezes the budget itself with the same
#      reward, and the deposit keeps its winning shares. A later
#      SettleRebalanceBudget returns zero and zero.
#  12. A fresh market with a paid budget and no deposit is closed, resolved and
#      finalized. No side qualifies for the budget, so the treasury (the
#      signer) receives exactly the budget, and a repeated FinalizeMarket sends
#      nothing.
#
#  13. A wallet sells par shares, reports and records a large threshold,
#      sets and clears an allowance, deposits and attempts early withdrawal.
#      Factory-created markets record the wallet as creator. The VM rejects
#      an extra coin send on an unpaid approval.
#  14. One signed transaction of several MsgCalls replaces router.Multicall.
#      A paid pm.BuyNo on the par market of step 8 and an unpaid pm.SellNo of
#      part of the new NO position both commit. A second transaction repeats
#      the buy and then sells one share more than the position holds: the sale
#      fails, and the buy reverts with it, shares, pot and coins, so the signer
#      pays only the fee.
#
# Before the steps it checks that every realm names the deployer as its
# administrator: gnodev deploys the packages with the same key that signs these
# transactions, and each realm records the account that deployed it.
#
# The script exits non-zero on any mismatch, on an empty value, which is what a
# failed query prints, and when the number of checks that ran is not the number
# the script contains.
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
# This local regression includes history checkpoints and multiple calls per
# transaction. A later BootstrapMarket alone can exceed 100 million gas.
GAS_WANTED=200000000
SEND=250000
SEED=1000000
DEPOSIT=100000
CLOSE=9999999999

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
gnodev local --no-web --no-watch -node-rpc-listener "$NODE_ADDR" . >"$WORK/gnodev.log" 2>&1 &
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
	-gas-wanted "$GAS_WANTED" -broadcast -insecure-password-stdin)

FAILURES=0
CHECKS=0

# qeval EXPR prints the data line of a vm/qeval query.
qeval() {
	gnokey query vm/qeval -remote "$NODE_ADDR" -data "$1" | sed -n 's/^data: //p'
}

# balance ADDR prints the ugnot balance of an address, or nothing when the
# query fails.
balance() {
	gnokey query bank/balances/"$1" -remote "$NODE_ADDR" | sed -n 's/^data: //p' |
		python3 -c 'import re, sys
for line in sys.stdin:
    m = re.search(r"(\d+)ugnot", line)
    print(m.group(1) if m else 0)'
}

render() {
	qeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router.Render("")'
}

# tx LABEL WANT ARGS... checks a committed success (ok), an uncommitted
# simulation (simulate) or an included failure containing WANT.
tx() {
	local label="$1" want="$2"
	shift 2
	outcome "$label" "$want" "$(echo '' | gnokey maketx "$@" 2>&1 || true)"
}

# outcome LABEL WANT OUTPUT checks the gnokey OUTPUT of a broadcast transaction
# like tx.
outcome() {
	local label="$1" want="$2" out="$3"
	CHECKS=$((CHECKS + 1))
	printf '%s\n' "$out" >"$WORK/last.out"
	local height
	height="$(printf '%s\n' "$out" | sed -n 's/^HEIGHT: *//p' | head -1)"
	if [ "$want" = "ok" ] || [ "$want" = "simulate" ]; then
		if printf '%s\n' "$out" | grep -q '^OK!'; then
			if [ "$want" = "simulate" ] && [ "$height" = "0" ]; then
				echo "   $label: simulation succeeded, not broadcast"
				return
			fi
			if [ "$want" = "ok" ] && [ "${height:-0}" -gt 0 ]; then
				echo "   $label: included at height $height, succeeded"
				return
			fi
		fi
		echo "   MISMATCH $label: expected $want, reported height $height" >&2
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

# compare LABEL WANT GOT. An empty value never matches: it is what a failed
# query or computation prints.
compare() {
	CHECKS=$((CHECKS + 1))
	if [ -n "$2" ] && [ "$2" = "$3" ]; then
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
	CHECKS=$((CHECKS + 1))
	if [ -n "$VIEW" ] && [ "$view_before" = "$VIEW" ]; then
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

ROUTER="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router)"
PAMM="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm)"
ORDERBOOK="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook)"
PMROUTER="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter)"
PM="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm)"
RESOLVER="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver)"
GASPM="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/gaspm)"
SHARES="$(pkgaddr gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares)"
echo "   router address: $ROUTER"
echo "   caller address: $DEPLOYER"

echo
echo "== administrators recorded at deployment"
for getter in resolver.Owner stateoracle.Owner gaspm.Owner pamm.FeeAdmin router.Treasury pmrouter.Admin; do
	compare "$getter" "$DEPLOYER" "$(qeval "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/$getter()" | sed -n 's/^("\([^"]*\)" .*/\1/p')"
done

# paidcall LABEL AMOUNT PKG FUNC ARGS... sends a MsgCall of gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/PKG
# with -send AMOUNT that must succeed.
paidcall() {
	local label="$1" amount="$2" pkg="$3" fn="$4"
	shift 4
	local -a args=(call -pkgpath "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/$pkg" -func "$fn")
	for arg in "$@"; do
		args+=(-args "$arg")
	done
	tx "$label" ok "${args[@]}" -send "${amount}ugnot" "${TX_FLAGS[@]}" deployer
}

# cost prints what the last successful transaction cost its caller apart from
# the coins it sent or received: the flat fee plus the storage fee, less the
# storage refund of a transaction that frees storage.
cost() {
	local storage refund
	storage="$(sed -n 's/^STORAGE FEE: *\([0-9]*\)ugnot.*/\1/p' "$WORK/last.out")"
	refund="$(sed -n 's/^STORAGE REFUND: *\([0-9]*\)ugnot.*/\1/p' "$WORK/last.out")"
	echo $((FEE + ${storage:-0} - ${refund:-0}))
}

# result N prints the N-th return value of the last transaction: a string, an
# integer, or a *uint256.Uint.
result() {
	python3 - "$1" "$WORK/last.out" <<'PY'
import re, sys

lines = [l for l in open(sys.argv[2]) if l.startswith("(")]
line = lines[int(sys.argv[1])]
limbs = re.findall(r"\((\d+) uint64\)", line)
if "uint256" in line and len(limbs) == 4:
    print(sum(int(v) << (64 * i) for i, v in enumerate(limbs)))
else:
    m = re.match(r'\("?(.*?)"? [\w.*/]+\)$', line.strip())
    print(m.group(1))
PY
}

uqeval() {
	qeval "$1" | sed -n 's/^("\{0,1\}\([0-9]*\)"\{0,1\} [a-z0-9]*)$/\1/p'
}

shares_of() {
	uqeval "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares.BalanceOf(address(\"$DEPLOYER\"), \"$1\").String()"
}

# values PKG EXPR evaluates EXPR in gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/PKG and prints its results
# separated by spaces: booleans, integers, strings, and *uint256.Uint values as
# decimals. A failed query prints nothing to stdout and its error to stderr.
values() {
	python3 - "$(gnokey query vm/qeval -remote "$NODE_ADDR" -data "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/$1.$2" 2>&1 || true)" <<'PY'
import re, sys

lines = sys.argv[1].splitlines()
start = next((i for i, l in enumerate(lines) if l.startswith("data: ")), None)
if start is None:
    print("\n".join(lines[:3]), file=sys.stderr)
    sys.exit(0)
lines[start] = lines[start][len("data: "):]
out = []
for line in lines[start:]:
    line = line.strip()
    if not line.startswith("("):
        continue
    limbs = re.findall(r"\((\d+) uint64\)", line)
    if "uint256" in line and len(limbs) == 4:
        out.append(str(sum(int(v) << (64 * i) for i, v in enumerate(limbs))))
    else:
        out.append(re.match(r'\("?(.*?)"? \S+\)$', line).group(1))
print(" ".join(out))
PY
}

# unixtime prints an RFC 3339 time of the node in whole Unix seconds, the value
# a realm reads from time.Now().Unix().
unixtime() {
	python3 -c 'import calendar, sys, time; print(calendar.timegm(time.strptime(sys.argv[1][:19], "%Y-%m-%dT%H:%M:%S")))' "$1"
}

# tx_time prints the time of the block that included the last transaction, which
# is the time every realm call in that transaction reads. A block takes its time
# from the votes on the block before it, so it is the time that earlier block
# was committed, not the moment the transaction was sent.
tx_time() {
	local height
	height="$(sed -n 's/^HEIGHT: *//p' "$WORK/last.out" | head -1)"
	unixtime "$(curl -sf -m 5 "http://$NODE_ADDR/block?height=$height" |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["block"]["header"]["time"])')"
}

# latest_time prints the time of the last block, which every query reads.
latest_time() {
	unixtime "$(curl -sf -m 5 "http://$NODE_ADDR/status" |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["sync_info"]["latest_block_time"])')"
}

# tick waits, at most ten seconds for each part, until the block after the last
# transaction is committed and then until the clock shows a later second. The
# next transaction reads the commit time of that block, and this node votes with
# this machine's clock, so the transaction after the next one reads a later
# time than the next one.
tick() {
	local height committed
	height="$(sed -n 's/^HEIGHT: *//p' "$WORK/last.out" | head -1)"
	for _ in $(seq 1 50); do
		[ "$(curl -sf -m 5 "http://$NODE_ADDR/status" |
			python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"])')" \
			-gt "$height" ] && break
		sleep 0.2
	done
	committed="$(date +%s)"
	for _ in $(seq 1 50); do
		[ "$(date +%s)" -gt "$committed" ] && return
		sleep 0.2
	done
}

# events TYPE prints how many TYPE events the router emitted in the last
# transaction.
events() {
	python3 - "$1" "$WORK/last.out" <<'PY'
import json, sys

line = next(l for l in open(sys.argv[2]) if l.startswith("EVENTS:"))
print(sum(1 for e in json.loads(line[len("EVENTS:"):])
          if e.get("type") == sys.argv[1] and e.get("pkg_path") == "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"))
PY
}

# unpaidcall LABEL PKG FUNC ARGS... sends a MsgCall of gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/PKG
# without coins that must succeed.
unpaidcall() {
	local label="$1" pkg="$2" fn="$3"
	shift 3
	local -a args=(call -pkgpath "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/$pkg" -func "$fn")
	for arg in "$@"; do
		args+=(-args "$arg")
	done
	tx "$label" ok "${args[@]}" "${TX_FLAGS[@]}" deployer
}

# budget_split B QYES TYES QNO TNO TBOOT TCLOSE P prints what VAULT-SPEC D6
# gives a budget B in a market bootstrapped at TBOOT and closed at TCLOSE when
# QYES shares sit on the YES side from TYES and QNO shares on the NO side from
# TNO, with no sale, and the lifetime YES price is P basis points: L of the YES
# and the NO side in fine-unit seconds (10^-36 share times a second), the YES
# pot, the NO pot, and the part that no side qualifies for. A side qualifies
# when its average owned inventory floor(L / H), with H = TCLOSE - TBOOT, is at
# least 10^18 fine units. A sole provider's score on its side equals L, so its
# reward is the whole pot of that side.
budget_split() {
	python3 - "$@" <<'PY'
import sys

b, qyes, tyes, qno, tno, tboot, tclose, p = map(int, sys.argv[1:])
F = 10**36
lyes = qyes * F * (tclose - tyes)
lno = qno * F * (tclose - tno)
h = tclose - tboot
ayes = lyes // h if h > 0 else 0
ano = lno // h if h > 0 else 0
if ayes >= 10**18 and ano >= 10**18:
    yes = b * (ayes * p) // (ayes * p + ano * (10000 - p))
    pots = (yes, b - yes, 0)
elif ayes >= 10**18:
    pots = (b, 0, 0)
elif ano >= 10**18:
    pots = (0, b, 0)
else:
    pots = (0, 0, b)
print(lyes, lno, *pots)
PY
}

echo
echo "== 1. MsgCall of router.BootstrapMarket seeded with ${SEED}ugnot"
snapshot
markets_before="$(printf '%s' "$VIEW" | sed -n 's/.*bootstrapped markets: \([0-9]*\).*/\1/p')"
pamm_before="$(balance "$PAMM")"
caller_before="$CALLER_BAL"
paidcall "seeded bootstrap" "$SEED" router BootstrapMarket "Rollback check" "$DEPLOYER" "$CLOSE" false 30 "$SEED" "$DEPLOYER"
MARKET="$(result 0)"
NO_ID="$(result 1)"
echo "   market: $MARKET"
paid_cost="$(cost)"
snapshot
compare "bootstrapped markets" "$((markets_before + 1))" \
	"$(printf '%s' "$VIEW" | sed -n 's/.*bootstrapped markets: \([0-9]*\).*/\1/p')"
compare "pamm ugnot" "$((pamm_before + SEED))" "$(balance "$PAMM")"
compare "caller ugnot" "$((caller_before - SEED - paid_cost))" "$CALLER_BAL"

echo
echo "== 2. MsgCall that sends ${SEND}ugnot to the router and aborts"
tx "UpdateTwap on an unknown market" "market is not bootstrapped" \
	call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func UpdateTwap -args no-such-market \
	-send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer
unchanged "aborted MsgCall"

mkdir -p "$WORK/panic" "$WORK/buy"
cat >"$WORK/panic/panic.gno" <<EOF
package main

import (
	"chain"
	"chain/banker"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
)

func main(cur realm) {
	router.BootstrapMarket(cross(cur), "Rolled back", address("$DEPLOYER"), $CLOSE, false, "30", 0, address(""))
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

import "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"

func main(cur realm) {
	out, source := router.Buy(cross(cur), "$MARKET", true, $SEND, 0, address(""))
	println(out.String(), source)
}
EOF

echo
echo "== 4. MsgRun script that pays router.Buy with -send ${SEND}ugnot"
tx "script payer" "collateral can only be paid by a direct user call" \
	run -send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer "$WORK/buy/buy.gno"
unchanged "script payer"

echo
echo "== 5. MsgCalls of router.MintAndVault that deposit ${DEPOSIT} shares on each vault side"
vault_side() {
	qeval "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router.Render(\"$MARKET\")" | sed -n "s/.*- vault $1: \([0-9]*\).*/\1/p"
}
yes_before="$(vault_side yes)"
no_before="$(vault_side no)"
pamm_before="$(balance "$PAMM")"
paidcall "MintAndVault keeping YES" "$DEPOSIT" router MintAndVault "$MARKET" "$DEPOSIT" true "$DEPLOYER"
paidcall "MintAndVault keeping NO" "$DEPOSIT" router MintAndVault "$MARKET" "$DEPOSIT" false "$DEPLOYER"
compare "vault yes" "$((yes_before + DEPOSIT))" "$(vault_side yes)"
compare "vault no" "$((no_before + DEPOSIT))" "$(vault_side no)"
compare "pamm ugnot" "$((pamm_before + 2 * DEPOSIT))" "$(balance "$PAMM")"

echo
echo "== 6. paid MsgCall of router.Buy with ${SEND}ugnot and an unreachable minSharesOut"
# A simulation of the same Buy reports what it delivers without committing it.
tx "simulated Buy" simulate call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func Buy -args "$MARKET" \
	-args true -args "$SEND" -args 0 -args "$DEPLOYER" -send "${SEND}ugnot" \
	-simulate only "${TX_FLAGS[@]}" deployer
QUOTE="$(result 0)"
echo "   the Buy delivers $QUOTE YES shares"
# vm/qeval cannot name the uint256 package, so the amount is set on the router's
# zero().
compare "QuoteBuy shares and vault shares" "$QUOTE 0" \
	"$(values router "QuoteBuy(\"$MARKET\", true, zero().SetUint64($SEND))")"
snapshot
tx "Buy with minSharesOut $((QUOTE + 1))" "insufficient output" \
	call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func Buy -args "$MARKET" -args true \
	-args "$SEND" -args "$((QUOTE + 1))" -args "$DEPLOYER" \
	-send "${SEND}ugnot" -simulate skip "${TX_FLAGS[@]}" deployer
unchanged "unreachable Buy"

echo
echo "== 7. the same Buy with minSharesOut $QUOTE"
yes_before="$(shares_of "$MARKET")"
caller_before="$(balance "$DEPLOYER")"
vault_yes_before="$(vault_side yes)"
paidcall "Buy with minSharesOut $QUOTE" "$SEND" router Buy "$MARKET" true "$SEND" "$QUOTE" "$DEPLOYER"
compare "Buy output" "$QUOTE" "$(result 0)"
compare "Buy source" amm "$(result 1)"
compare "vault yes after the Buy" "$vault_yes_before" "$(vault_side yes)"
compare "caller YES shares" "$((yes_before + QUOTE))" "$(shares_of "$MARKET")"
compare "caller ugnot" "$((caller_before - SEND - $(cost)))" "$(balance "$DEPLOYER")"

echo
echo "== 8. one paid MsgCall per realm with the exact -send"
BID=50000
before="$(balance "$ORDERBOOK")"
paidcall "orderbook.CreateBidPool" "$BID" orderbook CreateBidPool "$MARKET" "$BID" true 3000 "$DEPLOYER"
compare "orderbook ugnot" "$((before + BID))" "$(balance "$ORDERBOOK")"
compare "bid depth at 3000 bps" "$BID" \
	"$(uqeval "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook.BidDepth(\"$MARKET\", true, 3000).String()")"

ORDER=40000
tx "pmrouter.Register" ok call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter -func Register \
	-args "$MARKET" -args 30 "${TX_FLAGS[@]}" deployer
before="$(balance "$PMROUTER")"
orders_before="$(uqeval "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter.GetUserOrderCount(address(\"$DEPLOYER\"))")"
paidcall "pmrouter.MakeOrder" "$ORDER" pmrouter MakeOrder "$MARKET" true true 100000 "$ORDER" \
	$((CLOSE - 1)) true "$DEPLOYER"
compare "pmrouter ugnot" "$((before + ORDER))" "$(balance "$PMROUTER")"
compare "caller orders" "$((orders_before + 1))" \
	"$(uqeval "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter.GetUserOrderCount(address(\"$DEPLOYER\"))")"

SPLIT=70000
before="$(balance "$PAMM")"
reserve_before="$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm.ReserveOf("ugnot")')"
yes_before="$(shares_of "$MARKET")"
no_before="$(shares_of "$NO_ID")"
paidcall "pamm.Split" "$SPLIT" pamm Split "$MARKET" "$SPLIT" "$DEPLOYER"
compare "pamm ugnot" "$((before + SPLIT))" "$(balance "$PAMM")"
compare "pamm reserve" "$((reserve_before + SPLIT))" "$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm.ReserveOf("ugnot")')"
compare "caller YES shares" "$((yes_before + SPLIT))" "$(shares_of "$MARKET")"
compare "caller NO shares" "$((no_before + SPLIT))" "$(shares_of "$NO_ID")"

PAR=30000
tx "pm.CreateMarket" ok call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm -func CreateMarket \
	-args "Node check par market" -args "$DEPLOYER" -args "$CLOSE" -args true "${TX_FLAGS[@]}" deployer
PM_MARKET="$(result 0)"
before="$(balance "$PM")"
paidcall "pm.BuyYes" "$PAR" pm BuyYes "$PM_MARKET" "$PAR" "$DEPLOYER"
compare "pm ugnot" "$((before + PAR))" "$(balance "$PM")"
compare "caller pm YES shares" "$PAR" "$(shares_of "$PM_MARKET")"

RSEED=60000
before="$(balance "$PAMM")"
resolver_before="$(balance "$RESOLVER")"
count_before="$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver.MarketCount()')"
# Op 3 is GTE.
paidcall "resolver.CreateNumericMarketAndSeed" "$RSEED" resolver CreateNumericMarketAndSeed \
	"Node check numeric" 3 100 "$CLOSE" 0 false "$RSEED" 30
compare "pamm ugnot" "$((before + RSEED))" "$(balance "$PAMM")"
compare "resolver ugnot" "$resolver_before" "$(balance "$RESOLVER")"
compare "resolver markets" "$((count_before + 1))" "$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver.MarketCount()')"

GSEED=80000
GBUY=20000
before="$(balance "$PAMM")"
gaspm_before="$(balance "$GASPM")"
# Kind 0 is GTE.
paidcall "gaspm.CreateMarketAndBuy" "$((GSEED + GBUY))" gaspm CreateMarketAndBuy \
	"Node check gas" 0 10 0 1 "$CLOSE" "$GSEED" true "$GBUY" 30
GAS_MARKET="$(result 0)"
compare "pamm ugnot" "$((before + GSEED + GBUY))" "$(balance "$PAMM")"
compare "gaspm ugnot" "$gaspm_before" "$(balance "$GASPM")"
compare "caller gaspm YES shares" "$(result 1)" "$(shares_of "$GAS_MARKET")"
compare "pamm free reserve" 0 "$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm.FreeReserve("ugnot")')"

echo
echo "== 8b. orders fill at their exact prices on both books"
# The signer places these orders and also takes them. A fill moves the taker's
# coins and shares, and the maker's side stays in the order or the level until
# the maker claims or cancels.

# fields PKG EXPR evaluates EXPR in gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/PKG and prints the fields
# of the structs it returns, in order and separated by spaces: strings,
# addresses, integers, booleans, and *uint256.Uint values as decimals. A failed
# query prints nothing to stdout and its error to stderr.
fields() {
	python3 - "$(gnokey query vm/qeval -remote "$NODE_ADDR" -data "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/$1.$2" 2>&1 || true)" <<'PY'
import re, sys

lines = sys.argv[1].splitlines()
start = next((i for i, l in enumerate(lines) if l.startswith("data: ")), None)
if start is None:
    print("\n".join(lines[:3]), file=sys.stderr)
    sys.exit(0)
token = re.compile(r'\[\((\d+) uint64\),\((\d+) uint64\),\((\d+) uint64\),\((\d+) uint64\)\]'
                   r'|\("([^"]*)" (?:string|\.uverse\.address)\)|\((-?\d+) int(?:64)?\)|\((true|false) bool\)')
out = []
for m in token.finditer("\n".join(lines[start:])):
    if m.group(1) is None:
        out.append(next(g for g in m.groups()[4:] if g is not None))
    else:
        out.append(str(sum(int(m.group(i + 1)) << (64 * i) for i in range(4))))
print(" ".join(out))
PY
}

# emitted PKG TYPE KEY... prints the KEY attributes of each TYPE event that
# gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/PKG emitted in the last transaction, events separated by
# commas.
emitted() {
	python3 - "$WORK/last.out" "$@" <<'PY'
import json, sys

path, pkg, kind, keys = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
line = next(l for l in open(path) if l.startswith("EVENTS:"))
found = []
for e in json.loads(line[len("EVENTS:"):]):
    if e.get("type") == kind and e.get("pkg_path") == "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/" + pkg:
        attrs = {a["key"]: a["value"] for a in e["attrs"]}
        found.append(" ".join(attrs[k] for k in keys))
print(", ".join(found))
PY
}

# quote AMOUNT FLOOR prints the plan of pmrouter.QuoteOrderFills for a sale of
# AMOUNT YES shares to the buy orders with limitPriceBps FLOOR: the shares and
# the collateral the resting orders trade, the shares left for the AMM, the
# fills, the expired orders, the entries read and the stop reason.
quote() { fields pmrouter "QuoteOrderFills(\"$MARKET\", true, false, $1, 0, $2)"; }
# order HASH prints the filled shares and collateral, the active flag, the
# escrowed collateral and the claimable shares of a buy order.
order() { fields pmrouter "GetOrder(\"$1\")" | cut -d' ' -f9,10,13,15,16; }
# Views of the YES side of the market of step 1: the buy orders that pmrouter
# lists, the exact send for N shares of the 4000 bps ask level, and the best ask.
listed() { values pmrouter "GetListedOrderCount(\"$MARKET\", true, true)"; }
ask_cost() { values orderbook "QuoteFillAsk(\"$MARKET\", true, 4000, $1)"; }
best_ask() { values orderbook "BestAsk(\"$MARKET\", true)"; }

pm_before="$(balance "$PMROUTER")"
# A bid of 12 coins for 20 YES shares, 6000 bps, outbids the order of step 8 at
# 4000 bps and heads the live index of YES buy orders.
paidcall "pmrouter.MakeOrder of a bid of 12 for 20 YES shares" 12 pmrouter MakeOrder "$MARKET" true true 20 12 \
	$((CLOSE - 1)) true "$DEPLOYER"
BID_ORDER="$(result 0)"
compare "listed YES buy orders" 2 "$(listed)"
compare "YES bid levels: price, shares, collateral and orders" "6000 0 12 1 4000 0 $ORDER 1" \
	"$(fields pmrouter "GetOrderbook(\"$MARKET\", true, 0)")"
# One share of the fresh bid pays floor(12 / 20) = 0, so the walk skips the bid
# and stops at the order of step 8, below a floor of 6000 bps. A floor of 6001
# bps stops at the bid itself.
compare "quote of 1 share at a floor of 6000 bps" "0 0 1 0 0 2 price" "$(quote 1 6000)"
compare "quote of 3 shares at a floor of 6001 bps" "0 0 3 0 0 1 price" "$(quote 3 6001)"
compare "quote of 3 shares at a floor of 6000 bps" "3 1 0 1 0 1 amount" "$(quote 3 6000)"

caller_before="$(balance "$DEPLOYER")"
yes_before="$(shares_of "$MARKET")"
pamm_before="$(balance "$PAMM")"
unpaidcall "FillOrdersThenSwap selling 3 shares at a floor of 6000 bps" pmrouter FillOrdersThenSwap \
	"$MARKET" true false 3 0 6000 1 "$DEPLOYER" 0
compare "proceeds and shares sold to the book" "1 3" "$(result 0) $(result 1)"
compare "OrdersRouted fills, entries read and stop" "1 1 amount" \
	"$(emitted pmrouter OrdersRouted fills scanned stop)"
compare "caller ugnot" "$((caller_before + 1 - $(cost)))" "$(balance "$DEPLOYER")"
compare "caller YES shares" "$((yes_before - 3))" "$(shares_of "$MARKET")"
# A sale to the AMM merges pairs in pamm, which pays out their collateral.
compare "pamm ugnot" "$pamm_before" "$(balance "$PAMM")"
compare "bid: filled shares and collateral, active, escrow, claimable shares" "3 1 true 11 3" \
	"$(order "$BID_ORDER")"

# The 3 shares were worth 1.8 coins and were paid 1, so the bid still owes 0.8
# of a coin. One more share pays floor(4 * 12 / 20) - 1 = 1, through a direct fill
# as through the route.
compare "quote of 1 share after the first fill" "1 1 0 1 0 1 amount" "$(quote 1 6000)"
caller_before="$(balance "$DEPLOYER")"
unpaidcall "pmrouter.FillOrder of 1 share" pmrouter FillOrder "$BID_ORDER" 1 "$DEPLOYER"
compare "shares and collateral of the fill" "1 1" "$(result 0) $(result 1)"
compare "caller ugnot" "$((caller_before + 1 - $(cost)))" "$(balance "$DEPLOYER")"
compare "bid after the second fill" "4 2 true 10 4" "$(order "$BID_ORDER")"

unpaidcall "pmrouter.ClaimProceeds of the bid" pmrouter ClaimProceeds "$BID_ORDER" "$DEPLOYER"
compare "claimed shares and collateral" "4 0" "$(result 0) $(result 1)"
compare "caller YES shares after the claim" "$yes_before" "$(shares_of "$MARKET")"
caller_before="$(balance "$DEPLOYER")"
unpaidcall "pmrouter.CancelOrder of the bid" pmrouter CancelOrder "$BID_ORDER" "$DEPLOYER"
compare "refunded shares and collateral" "0 10" "$(result 0) $(result 1)"
compare "caller ugnot" "$((caller_before + 10 - $(cost)))" "$(balance "$DEPLOYER")"
compare "bid after the cancel" "4 2 false 0 0" "$(order "$BID_ORDER")"
compare "listed YES buy orders after the cancel" 1 "$(listed)"
compare "pmrouter ugnot after the bid" "$pm_before" "$(balance "$PMROUTER")"

# An ask level carries the credit that rounding up leaves. Five YES shares at
# 4000 bps cost ceil(5 * 4000 / 10000) = 2 together. One share pays 1, which
# leaves a credit of 0.6 of a coin: one more share then costs nothing, and four
# cost 1.
ob_before="$(balance "$ORDERBOOK")"
paidcall "orderbook.MintAndPool offering 5 YES shares at 4000 bps" 5 orderbook MintAndPool "$MARKET" 5 false \
	4000 "$DEPLOYER"
compare "best YES ask" "4000 5" "$(best_ask)"
compare "QuoteFillAsk of 1 and of 5 shares" "1 2" "$(ask_cost 1) $(ask_cost 5)"
yes_before="$(shares_of "$MARKET")"
paidcall "orderbook.FillAsk of 1 share" 1 orderbook FillAsk "$MARKET" true 4000 1 1 "$DEPLOYER" 0
compare "shares and collateral of the fill" "1 1" "$(result 0) $(result 1)"
compare "QuoteFillAsk of 1 and of 4 shares after the fill" "0 1" "$(ask_cost 1) $(ask_cost 4)"
compare "best YES ask after the fill" "4000 4" "$(best_ask)"
caller_before="$(balance "$DEPLOYER")"
paidcall "orderbook.SweepAsks with 2 coins up to 4000 bps" 2 orderbook SweepAsks "$MARKET" true 2 4000 4 \
	"$DEPLOYER" "$DEPLOYER" 0
compare "shares, collateral and levels of the sweep" "4 1 1" "$(result 0) $(result 1) $(result 2)"
compare "AskFilled price, shares and collateral" "4000 4 1" \
	"$(emitted orderbook AskFilled priceBps shares collateral)"
compare "caller ugnot after the refund of 1 coin" "$((caller_before - 1 - $(cost)))" "$(balance "$DEPLOYER")"
compare "caller YES shares" "$((yes_before + 5))" "$(shares_of "$MARKET")"
compare "orderbook ugnot" "$((ob_before + 2))" "$(balance "$ORDERBOOK")"
# The empty level leaves the index. It has earned 2 coins, the price of all five
# shares.
compare "best YES ask after the sweep" "0 0" "$(best_ask)"
compare "ask level inventory, units and proceeds" "0 0 2" "$(values orderbook "AskInfo(\"$MARKET\", true, 4000)")"
caller_before="$(balance "$DEPLOYER")"
unpaidcall "orderbook.ClaimProceeds of the ask level" orderbook ClaimProceeds "$MARKET" true 4000 "$DEPLOYER"
compare "claimed collateral" 2 "$(result 0)"
compare "caller ugnot" "$((caller_before + 2 - $(cost)))" "$(balance "$DEPLOYER")"
compare "orderbook ugnot after the claim" "$ob_before" "$(balance "$ORDERBOOK")"

echo
echo "== 9. MsgCall of pm.CreateMarket whose resolver argument is not an address"
# The share id collision between pm and pamm used the resolver "ugnot".
pm_markets="$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm.MarketCount()')"
tx "pm.CreateMarket with the resolver ugnot" "invalid resolver" \
	call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm -func CreateMarket -args "Node check bad resolver" \
	-args ugnot -args "$CLOSE" -args true -simulate skip "${TX_FLAGS[@]}" deployer
compare "pm markets" "$pm_markets" "$(uqeval 'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm.MarketCount()')"

# Views of a market's vault and of one provider in it.
vault() { values router "VaultState(\"$1\")"; }
incentives() { values router "IncentiveState(\"$1\")"; }
position() { values router "PositionOf(\"$1\", address(\"$2\"))"; }
reward() { values router "RewardOf(\"$1\", address(\"$2\"))"; }
score() { values router "ScoreOf(\"$1\", address(\"$2\"))"; }
held() { values shares "BalanceOf(address(\"$ROUTER\"), \"$1\")"; }

# finalize LABEL MARKET PAID EVENTS sends router.FinalizeMarket and checks that
# it reports PAID, that the router paid exactly that to the treasury, which is
# the signer, that pamm paid nothing because no market here has ownerless
# winning shares, and that the call emitted EVENTS MarketFinalized events.
finalize() {
	local router_before pamm_before caller_before
	router_before="$(balance "$ROUTER")"
	pamm_before="$(balance "$PAMM")"
	caller_before="$(balance "$DEPLOYER")"
	unpaidcall "$1" router FinalizeMarket "$2"
	compare "$1: paid to the treasury" "$3" "$(result 0)"
	compare "$1: MarketFinalized events" "$4" "$(events MarketFinalized)"
	compare "$1: finalized" true "$(values router "IsFinalized(\"$2\")")"
	compare "$1: router ugnot" "$((router_before - $3))" "$(balance "$ROUTER")"
	compare "$1: pamm ugnot" "$pamm_before" "$(balance "$PAMM")"
	compare "$1: treasury ugnot" "$((caller_before - $(cost) + $3))" "$(balance "$DEPLOYER")"
}

echo
echo "== 10. a closable market finalizes while both of its providers keep their deposits"
# The inactive provider's address is derived like a package address from a name
# that no package has, so no key signs for it. It gets a deposit from the
# signer's MintAndVault and never acts.
INACTIVE="$(pkgaddr node-check/inactive-provider)"
F_SEED=200000
F_YES=60000
F_NO=40000
F_BUDGET=90000
echo "   inactive provider: $INACTIVE"
router_start="$(balance "$ROUTER")"
first_vault="$(vault "$MARKET")"
paidcall "BootstrapMarket of a closable market" "$F_SEED" router BootstrapMarket "Finalization check" \
	"$DEPLOYER" "$CLOSE" true 30 "$F_SEED" "$DEPLOYER"
F_MARKET="$(result 0)"
F_NO_ID="$(result 1)"
t_boot="$(tx_time)"
echo "   market: $F_MARKET"
# This tick makes the NO deposit read a later time than the YES deposit, and
# the tick before FundBudget makes the close read a later time than the NO
# deposit, so the two sides supply the vault for different times.
tick
paidcall "MintAndVault depositing YES for the inactive provider" "$F_YES" router MintAndVault \
	"$F_MARKET" "$F_YES" false "$INACTIVE"
t_yes="$(tx_time)"
paidcall "MintAndVault depositing NO for the signer" "$F_NO" router MintAndVault \
	"$F_MARKET" "$F_NO" true "$DEPLOYER"
t_no="$(tx_time)"
compare "vault shares and budget" "$F_YES $F_NO 0" "$(vault "$F_MARKET")"
compare "router YES and NO shares" "$F_YES $F_NO" "$(held "$F_MARKET") $(held "$F_NO_ID")"
compare "inactive provider's NO shares" "$F_YES" \
	"$(values shares "BalanceOf(address(\"$INACTIVE\"), \"$F_NO_ID\")")"
compare "inactive provider's position" "$F_YES 0 0" "$(position "$F_MARKET" "$INACTIVE")"
compare "signer's position" "0 $F_NO 0" "$(position "$F_MARKET" "$DEPLOYER")"

tick
router_before="$(balance "$ROUTER")"
paidcall "FundBudget" "$F_BUDGET" router FundBudget "$F_MARKET" "$F_BUDGET"
compare "router ugnot" "$((router_before + F_BUDGET))" "$(balance "$ROUTER")"
compare "incentive state while trading" "false 0 0 0 $F_BUDGET" "$(incentives "$F_MARKET")"
compare "inactive provider's reward while trading" "0 0" "$(reward "$F_MARKET" "$INACTIVE")"
compare "signer's reward while trading" "0 0" "$(reward "$F_MARKET" "$DEPLOYER")"

unpaidcall "pamm.CloseMarket by the resolver" pamm CloseMarket "$F_MARKET"
t_close="$(tx_time)"
echo "   bootstrap at $t_boot, YES deposit at $t_yes, NO deposit at $t_no, close at $t_close"
compare "bootstrap <= YES deposit < NO deposit < close <= bootstrap + 60, in chain seconds" true \
	"$(python3 -c 'import sys; b, y, n, c = map(int, sys.argv[1:]); print(str(b <= y < n < c <= b + 60).lower())' \
		"$t_boot" "$t_yes" "$t_no" "$t_close")"
compare "close time" "$t_close" "$(values pamm "GetMarket(\"$F_MARKET\").Close")"
compare "trading open" false "$(values pamm "TradingOpen(\"$F_MARKET\")")"
# The pool was seeded with as many YES as NO shares and nothing trades in it,
# so its lifetime YES price is 5000.
read -r l_yes l_no pot_yes pot_no unallocated <<<"$(budget_split "$F_BUDGET" "$F_YES" "$t_yes" \
	"$F_NO" "$t_no" "$t_boot" "$t_close" 5000)"
echo "   expected pots: YES $pot_yes, NO $pot_no, unallocated $unallocated"
compare "L of the YES and the NO side" "$l_yes $l_no" "$(values router "ExposureOf(\"$F_MARKET\")")"
compare "inactive provider's score" "$l_yes 0" "$(score "$F_MARKET" "$INACTIVE")"
compare "signer's score" "0 $l_no" "$(score "$F_MARKET" "$DEPLOYER")"
# From the close on, RewardOf and PositionOf preview the reward that the freeze
# allocates, while IncentiveState and BudgetOf show the stored, unfrozen budget.
compare "inactive provider's reward before settlement" "$pot_yes 0" "$(reward "$F_MARKET" "$INACTIVE")"
compare "signer's reward before settlement" "0 $pot_no" "$(reward "$F_MARKET" "$DEPLOYER")"
compare "inactive provider's position before settlement" "$F_YES 0 $pot_yes" \
	"$(position "$F_MARKET" "$INACTIVE")"
compare "signer's position before settlement" "0 $F_NO $pot_no" "$(position "$F_MARKET" "$DEPLOYER")"
compare "incentive state before settlement" "false 0 0 0 $F_BUDGET" "$(incentives "$F_MARKET")"
compare "budget before settlement" "$F_BUDGET" "$(values router "BudgetOf(\"$F_MARKET\")")"

# cooldowns LABEL checks that each deposit's cooldown is the six hours it set
# while the close was still far away. WithdrawCooldownRemaining reads the time
# of the last block.
cooldowns() {
	local now
	now="$(latest_time)"
	compare "$1: inactive provider's cooldown" "$((t_yes + 6 * 3600 - now))" \
		"$(values router "WithdrawCooldownRemaining(\"$F_MARKET\", address(\"$INACTIVE\"))")"
	compare "$1: signer's cooldown" "$((t_no + 6 * 3600 - now))" \
		"$(values router "WithdrawCooldownRemaining(\"$F_MARKET\", address(\"$DEPLOYER\"))")"
}
cooldowns "after the early close"

router_before="$(balance "$ROUTER")"
pamm_before="$(balance "$PAMM")"
caller_before="$(balance "$DEPLOYER")"
unpaidcall "first SettleRebalanceBudget" router SettleRebalanceBudget "$F_MARKET"
compare "allocated" "$((pot_yes + pot_no))" "$(result 0)"
compare "pairs merged" 0 "$(result 1)"
compare "vault shares and unallocated budget" "$F_YES $F_NO $unallocated" "$(vault "$F_MARKET")"
compare "router YES and NO shares" "$F_YES $F_NO" "$(held "$F_MARKET") $(held "$F_NO_ID")"
compare "router ugnot" "$router_before" "$(balance "$ROUTER")"
compare "pamm ugnot" "$pamm_before" "$(balance "$PAMM")"
compare "caller ugnot" "$((caller_before - $(cost)))" "$(balance "$DEPLOYER")"
compare "incentive state" "true 5000 $pot_yes $pot_no $unallocated" "$(incentives "$F_MARKET")"
compare "inactive provider's reward" "$pot_yes 0" "$(reward "$F_MARKET" "$INACTIVE")"
compare "signer's reward" "0 $pot_no" "$(reward "$F_MARKET" "$DEPLOYER")"
compare "inactive provider's position" "$F_YES 0 $pot_yes" "$(position "$F_MARKET" "$INACTIVE")"
compare "signer's position" "0 $F_NO $pot_no" "$(position "$F_MARKET" "$DEPLOYER")"

unpaidcall "repeated SettleRebalanceBudget" router SettleRebalanceBudget "$F_MARKET"
compare "allocated by the repeat" 0 "$(result 0)"
compare "pairs merged by the repeat" 0 "$(result 1)"
compare "incentive state after the repeat" "true 5000 $pot_yes $pot_no $unallocated" \
	"$(incentives "$F_MARKET")"

unpaidcall "pamm.Resolve YES by the resolver" pamm Resolve "$F_MARKET" true
compare "finalized before FinalizeMarket" false "$(values router "IsFinalized(\"$F_MARKET\")")"
finalize "FinalizeMarket" "$F_MARKET" "$unallocated" 1
compare "vault shares and budget after FinalizeMarket" "$F_YES $F_NO 0" "$(vault "$F_MARKET")"
compare "router's winning YES shares and NO shares" "$F_YES $F_NO" "$(held "$F_MARKET") $(held "$F_NO_ID")"
compare "inactive provider's YES deposit" true \
	"$(values router "HasYesDeposit(\"$F_MARKET\", address(\"$INACTIVE\"))")"
compare "signer's NO deposit" true "$(values router "HasNoDeposit(\"$F_MARKET\", address(\"$DEPLOYER\"))")"
compare "inactive provider's reward after FinalizeMarket" "$pot_yes 0" "$(reward "$F_MARKET" "$INACTIVE")"
compare "signer's reward after FinalizeMarket" "0 $pot_no" "$(reward "$F_MARKET" "$DEPLOYER")"
compare "inactive provider's position after FinalizeMarket" "$F_YES 0 $pot_yes" \
	"$(position "$F_MARKET" "$INACTIVE")"
compare "signer's position after FinalizeMarket" "0 $F_NO $pot_no" "$(position "$F_MARKET" "$DEPLOYER")"
cooldowns "after FinalizeMarket"

finalize "repeated FinalizeMarket" "$F_MARKET" 0 0
compare "inactive provider's position after the repeat" "$F_YES 0 $pot_yes" \
	"$(position "$F_MARKET" "$INACTIVE")"
compare "signer's position after the repeat" "0 $F_NO $pot_no" "$(position "$F_MARKET" "$DEPLOYER")"
compare "router ugnot held for the rewards" "$((router_start + pot_yes + pot_no))" "$(balance "$ROUTER")"

echo
echo "== 11. a closable market finalized before any settlement keeps its provider's deposit and reward"
G_SEED=200000
G_NO=50000
G_BUDGET=30000
paidcall "BootstrapMarket of a closable market" "$G_SEED" router BootstrapMarket "Finalize first check" \
	"$DEPLOYER" "$CLOSE" true 30 "$G_SEED" "$DEPLOYER"
G_MARKET="$(result 0)"
G_NO_ID="$(result 1)"
t_gboot="$(tx_time)"
echo "   market: $G_MARKET"
paidcall "MintAndVault depositing NO for the signer" "$G_NO" router MintAndVault \
	"$G_MARKET" "$G_NO" true "$DEPLOYER"
t_gno="$(tx_time)"
# As in step 10, the tick makes the close read a later time than the deposit.
tick
paidcall "FundBudget" "$G_BUDGET" router FundBudget "$G_MARKET" "$G_BUDGET"
compare "signer's reward while trading" "0 0" "$(reward "$G_MARKET" "$DEPLOYER")"
unpaidcall "pamm.CloseMarket by the resolver" pamm CloseMarket "$G_MARKET"
t_gclose="$(tx_time)"
echo "   bootstrap at $t_gboot, NO deposit at $t_gno, close at $t_gclose"
compare "bootstrap <= NO deposit < close <= bootstrap + 60, in chain seconds" true \
	"$(python3 -c 'import sys; b, n, c = map(int, sys.argv[1:]); print(str(b <= n < c <= b + 60).lower())' \
		"$t_gboot" "$t_gno" "$t_gclose")"
read -r gl_yes gl_no gpot_yes gpot_no g_unallocated <<<"$(budget_split "$G_BUDGET" 0 "$t_gclose" \
	"$G_NO" "$t_gno" "$t_gboot" "$t_gclose" 5000)"
unpaidcall "pamm.Resolve NO by the resolver" pamm Resolve "$G_MARKET" false
compare "signer's reward before FinalizeMarket" "$gpot_yes $gpot_no" "$(reward "$G_MARKET" "$DEPLOYER")"
compare "signer's position before FinalizeMarket" "0 $G_NO $gpot_no" "$(position "$G_MARKET" "$DEPLOYER")"
compare "incentive state before FinalizeMarket" "false 0 0 0 $G_BUDGET" "$(incentives "$G_MARKET")"
compare "budget before FinalizeMarket" "$G_BUDGET" "$(values router "BudgetOf(\"$G_MARKET\")")"
finalize "FinalizeMarket before any settlement" "$G_MARKET" "$g_unallocated" 1
compare "L of the YES and the NO side" "$gl_yes $gl_no" "$(values router "ExposureOf(\"$G_MARKET\")")"
compare "incentive state" "true 5000 $gpot_yes $gpot_no 0" "$(incentives "$G_MARKET")"
compare "signer's reward" "$gpot_yes $gpot_no" "$(reward "$G_MARKET" "$DEPLOYER")"
compare "signer's position" "0 $G_NO $gpot_no" "$(position "$G_MARKET" "$DEPLOYER")"
compare "router's winning NO shares" "$G_NO" "$(held "$G_NO_ID")"
compare "signer's NO deposit" true "$(values router "HasNoDeposit(\"$G_MARKET\", address(\"$DEPLOYER\"))")"
unpaidcall "SettleRebalanceBudget after FinalizeMarket" router SettleRebalanceBudget "$G_MARKET"
compare "allocated after FinalizeMarket" 0 "$(result 0)"
compare "pairs merged after FinalizeMarket" 0 "$(result 1)"
compare "signer's position after the settlement" "0 $G_NO $gpot_no" "$(position "$G_MARKET" "$DEPLOYER")"

echo
echo "== 12. a closable market whose budget no provider earned pays it to the treasury once"
U_SEED=200000
U_BUDGET=25000
paidcall "BootstrapMarket of a closable market" "$U_SEED" router BootstrapMarket "Unearned budget check" \
	"$DEPLOYER" "$CLOSE" true 30 "$U_SEED" "$DEPLOYER"
U_MARKET="$(result 0)"
echo "   market: $U_MARKET"
paidcall "FundBudget" "$U_BUDGET" router FundBudget "$U_MARKET" "$U_BUDGET"
unpaidcall "pamm.CloseMarket by the resolver" pamm CloseMarket "$U_MARKET"
unpaidcall "pamm.Resolve YES by the resolver" pamm Resolve "$U_MARKET" true
finalize "FinalizeMarket" "$U_MARKET" "$U_BUDGET" 1
compare "incentive state" "true 5000 0 0 0" "$(incentives "$U_MARKET")"
compare "L of the YES and the NO side" "0 0" "$(values router "ExposureOf(\"$U_MARKET\")")"
compare "signer's reward" "0 0" "$(reward "$U_MARKET" "$DEPLOYER")"
compare "signer's position" "0 0 0" "$(position "$U_MARKET" "$DEPLOYER")"
finalize "repeated FinalizeMarket" "$U_MARKET" 0 0
compare "router ugnot held for the rewards of steps 10 and 11" \
	"$((router_start + pot_yes + pot_no + gpot_yes + gpot_no))" "$(balance "$ROUTER")"
compare "vault of the market of step 1" "$first_vault" "$(vault "$MARKET")"

echo
echo "== 13. ordinary wallet messages use integer amounts and decimal metrics"
compare "router forwarded the creator" "$DEPLOYER" "$(values pamm "CreatorOf(\"$MARKET\")")"
compare "metric factory forwarded the creator" "$DEPLOYER" "$(values pamm "CreatorOf(\"$GAS_MARKET\")")"

before="$(balance "$DEPLOYER")"
unpaidcall "pm.SellYes" pm SellYes "$PM_MARKET" 70 "$DEPLOYER"
compare "wallet YES at par after sale" "$((PAR - 70))" "$(shares_of "$PM_MARKET")"
compare "par collateral after sale and fee" "$((before + 70 - $(cost)))" "$(balance "$DEPLOYER")"

# Neither this observation nor this threshold fits in a signed 64-bit integer.
METRIC=123456789012345678901234567890
unpaidcall "gaspm.AddReporter" gaspm AddReporter "$DEPLOYER"
unpaidcall "gaspm.Update" gaspm Update "$METRIC"
compare "full metric" "$METRIC" "$(values gaspm 'Current()')"
unpaidcall "resolver.CreateNumericMarket" resolver CreateNumericMarket "Wallet threshold" 3 "$METRIC" "$CLOSE" 0 false
W_REPORT="$(result 0)"
compare "resolver forwarded the creator" "$DEPLOYER" "$(values pamm "CreatorOf(\"$W_REPORT\")")"
compare "full threshold" "$METRIC" "$(values resolver "GetMarket(\"$W_REPORT\").Threshold")"

unpaidcall "shares.Approve" shares Approve "$PMROUTER" "$MARKET" 100
compare "allowance" 100 "$(values shares "Allowance(address(\"$DEPLOYER\"), address(\"$PMROUTER\"), \"$MARKET\")")"
unpaidcall "shares.Approve revoke" shares Approve "$PMROUTER" "$MARKET" 0
compare "allowance after revoke" 0 "$(values shares "Allowance(address(\"$DEPLOYER\"), address(\"$PMROUTER\"), \"$MARKET\")")"

# Approve does not accept coins. The VM rejects a send the call never read,
# rolling back both the allowance and the coin credit, but not the flat fee.
shares_before="$(balance "$SHARES")"
before="$(balance "$DEPLOYER")"
tx "unpaid approval with a send" "never read the send-envelope" call \
	-pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares -func Approve -args "$PMROUTER" -args "$MARKET" -args 10 \
	-send 1ugnot -simulate skip "${TX_FLAGS[@]}" deployer
compare "allowance after refused send" 0 "$(values shares "Allowance(address(\"$DEPLOYER\"), address(\"$PMROUTER\"), \"$MARKET\")")"
compare "shares realm after refused send" "$shares_before" "$(balance "$SHARES")"
compare "caller after refused send" "$((before - FEE))" "$(balance "$DEPLOYER")"

yes_before="$(shares_of "$MARKET")"
held_before="$(held "$MARKET")"
unpaidcall "router.DepositToVault" router DepositToVault "$MARKET" true 100 "$DEPLOYER"
compare "depositor YES" "$((yes_before - 100))" "$(shares_of "$MARKET")"
compare "router YES" "$((held_before + 100))" "$(held "$MARKET")"
tx "withdrawal still in cooldown" "WITHDRAWAL_TOO_SOON" call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router \
	-func WithdrawFromVault -args "$MARKET" -args true -args 100 -args "$DEPLOYER" \
	-simulate skip "${TX_FLAGS[@]}" deployer
compare "router YES after refusal" "$((held_before + 100))" "$(held "$MARKET")"

echo
echo "== 14. one transaction of two MsgCalls commits both or neither"
# Several MsgCalls in one signed transaction replace router.Multicall. Each call
# is built without broadcasting, their messages are joined into one document,
# and the document is signed and broadcast (README, Paying by MsgCall). The par
# market of step 8 sells NO shares at par.

# unsigned ARGS... prints a transaction of one MsgCall with the gnokey maketx
# call flags ARGS, neither signed nor broadcast.
unsigned() {
	gnokey maketx call "$@" -home "$KEYS" -gas-fee "${FEE}ugnot" -gas-wanted "$GAS_WANTED" -broadcast=false deployer
}

# batch LABEL WANT FILE... joins the messages of the unsigned transactions
# FILE... in order into one transaction, signs it for the deployer's account,
# broadcasts it without simulation and checks the result like tx.
batch() {
	local label="$1" want="$2" number sequence
	shift 2
	python3 - "$@" >"$WORK/batch.json" <<'PY'
import json, sys

docs = [json.load(open(path)) for path in sys.argv[1:]]
docs[0]["msg"] = [msg for doc in docs for msg in doc["msg"]]
json.dump(docs[0], sys.stdout)
PY
	read -r number sequence <<<"$(gnokey query auth/accounts/"$DEPLOYER" -remote "$NODE_ADDR" |
		python3 -c 'import json, sys
account = json.loads(sys.stdin.read().split("data: ", 1)[1])["BaseAccount"]
print(account["account_number"], account["sequence"])')"
	echo '' | gnokey sign -home "$KEYS" -quiet -insecure-password-stdin -tx-path "$WORK/batch.json" \
		-chainid "$CHAIN_ID" -account-number "$number" -account-sequence "$sequence" deployer >/dev/null
	outcome "$label" "$want" "$(gnokey broadcast -remote "$NODE_ADDR" "$WORK/batch.json" 2>&1 || true)"
}

# pot_and_no prints the pot and the NO supply of the par market.
pot_and_no() { echo "$(values pm "Info(\"$PM_MARKET\").Pot") $(values pm "Info(\"$PM_MARKET\").NoSupply")"; }

NO_BUY=500
NO_SELL=200
# One share more than the position holds after a second buy.
OVERSELL=$((2 * NO_BUY - NO_SELL + 1))
PM_NO="$(values pm "GetNoId(\"$PM_MARKET\")")"
unsigned -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm -func BuyNo -args "$PM_MARKET" -args "$NO_BUY" -args "$DEPLOYER" \
	-send "${NO_BUY}ugnot" >"$WORK/buy.json"
unsigned -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm -func SellNo -args "$PM_MARKET" -args "$NO_SELL" -args "$DEPLOYER" \
	>"$WORK/sell.json"
unsigned -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm -func SellNo -args "$PM_MARKET" -args "$OVERSELL" -args "$DEPLOYER" \
	>"$WORK/oversell.json"

# The signer holds no NO shares of the market yet, so the sale succeeds only
# because the buy before it in the same transaction minted them.
read -r pot supply <<<"$(pot_and_no)"
pm_before="$(balance "$PM")"
caller_before="$(balance "$DEPLOYER")"
batch "paid pm.BuyNo of $NO_BUY, then pm.SellNo of $NO_SELL" ok "$WORK/buy.json" "$WORK/sell.json"
compare "Bought and Sold amounts of the transaction" "$NO_BUY $NO_SELL" \
	"$(emitted pm Bought amount) $(emitted pm Sold amount)"
compare "caller NO shares" "$((NO_BUY - NO_SELL))" "$(shares_of "$PM_NO")"
compare "pot and NO supply" "$((pot + NO_BUY - NO_SELL)) $((supply + NO_BUY - NO_SELL))" "$(pot_and_no)"
compare "pm ugnot" "$((pm_before + NO_BUY - NO_SELL))" "$(balance "$PM")"
compare "caller ugnot" "$((caller_before - NO_BUY + NO_SELL - $(cost)))" "$(balance "$DEPLOYER")"

# The same buy followed by a sale it cannot cover: the sale runs only after the
# buy succeeded, and its failure reverts the buy, the coins it sent included.
# The signer pays only the fee.
pot_supply="$(pot_and_no)"
pm_before="$(balance "$PM")"
caller_before="$(balance "$DEPLOYER")"
batch "paid pm.BuyNo of $NO_BUY, then pm.SellNo of $OVERSELL" "burn exceeds balance" \
	"$WORK/buy.json" "$WORK/oversell.json"
compare "caller NO shares after the failure" "$((NO_BUY - NO_SELL))" "$(shares_of "$PM_NO")"
compare "pot and NO supply after the failure" "$pot_supply" "$(pot_and_no)"
compare "pm ugnot after the failure" "$pm_before" "$(balance "$PM")"
compare "caller ugnot after the failure" "$((caller_before - FEE))" "$(balance "$DEPLOYER")"

echo
# Every check above runs unconditionally, so a run with another count skipped or
# repeated some of them.
EXPECTED_CHECKS=273
if [ "$FAILURES" -ne 0 ] || [ "$CHECKS" -ne "$EXPECTED_CHECKS" ]; then
	echo "FAIL: $FAILURES mismatches; $CHECKS checks ran, expected $EXPECTED_CHECKS" >&2
	exit 1
fi
echo "PASS: $CHECKS checks. Every paid MsgCall moved exactly its send, every failed transaction left the router and the caller unchanged apart from the fee, and every finalization kept the deposits and rewards and paid the treasury only what no one owns, once"
