package orderbook

import (
	"chain"
	"chain/banker"
	"fmt"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// resetRealm clears the book of the package. The test VM keeps realm storage
// between test functions but resets bank balances, so every test starts from an
// empty book and funds its own coins.
func resetRealm() {
	askPools = avl.NewTree()
	askPositions = avl.NewTree()
	bidPools = avl.NewTree()
	bidPositions = avl.NewTree()
	ended = avl.NewTree()
	askLevels = avl.NewTree()
	bidLevels = avl.NewTree()
	owed = avl.NewTree()
	markets = avl.NewTree()
	userBook = avl.NewTree()
}

func bookAddr() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook")
}

func collateralAddr() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm")
}

func alice() address {
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
}

func carol() address {
	return testutils.TestAddress("carol")
}

func dave() address {
	return testutils.TestAddress("dave")
}

// fundBook credits the orderbook with the collateral of a message, which is how
// a buyer funds a fill or a bidder funds a bid pool.
func fundBook(amount int64) {
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(bookAddr(), coins)
	testing.SetOriginSend(coins)
}

func bookBalance() int64 {
	return banker.NewReadonlyBanker().GetCoin(bookAddr(), Denom)
}

// coinOf returns the collateral balance of an account.
func coinOf(who address) int64 {
	return banker.NewReadonlyBanker().GetCoin(who, Denom)
}

// sideId returns the share id of one side of a market.
func sideId(marketId string, isYes bool) string {
	if isYes {
		return marketId
	}
	return pamm.GetMarket(marketId).NoId
}

// newMarket creates a market with a distant close time and alice as resolver.
func newMarket(cur realm, t *testing.T, desc string) string {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := pamm.CreateMarket(cross(cur), desc, alice(), Denom, nowUnix()+7200, false)
	return marketId
}

// splitTo mints a YES and a NO share per unit of collateral to a holder. Tests
// call it with cross(cur), so it runs as this realm: it moves the coins into the
// market realm and credits them as a deployment realm, as fundPamm does.
func splitTo(cur realm, t *testing.T, marketId string, amount int64, to address) {
	t.Helper()
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(collateralAddr(), coins)
	pamm.Credit(cross(cur), math.I64(amount))
	pamm.Split(cross(cur), marketId, amount, to)
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

// mustAbortWith checks that fn aborts with a message that contains want.
func mustAbortWith(t *testing.T, label, want string, fn func()) {
	t.Helper()
	exc := revive(fn)
	if exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
	if msg := fmt.Sprintf("%v", exc); !strings.Contains(msg, want) {
		t.Fatalf("%s: aborted with %q, want %q", label, msg, want)
	}
}

// checkInvariants proves that the running collateral total of a market matches
// the pools, and that the realm holds exactly the shares that the book owes to
// its providers and buyers.
func checkInvariants(t *testing.T, marketId string) {
	t.Helper()
	running := OwedOf(marketId)
	recomputed := RecomputeOwed(marketId)
	if !running.Eq(recomputed) {
		t.Fatalf("collateral bookkeeping drifted: running %s, recomputed %s",
			running.String(), recomputed.String())
	}
	if RecomputeOwed(marketId).Gt(uint256.NewUint(uint64(bookBalance()))) {
		t.Fatalf("book owes %s but the realm holds %d", running.String(), bookBalance())
	}
	for _, isYes := range []bool{true, false} {
		id := marketId
		if !isYes {
			id = pamm.GetMarket(marketId).NoId
		}
		held := shares.BalanceOf(bookAddr(), id)
		want := RecomputeSharesOwed(marketId, isYes)
		if !held.Eq(want) {
			t.Fatalf("share custody mismatch on side %v: realm holds %s, book owes %s",
				isYes, held.String(), want.String())
		}
	}
}

func eqUint(t *testing.T, label string, got *uint256.Uint, want int64) {
	t.Helper()
	if got.String() != math.I64(want).String() {
		t.Fatalf("%s: got %s, want %d", label, got.String(), want)
	}
}
