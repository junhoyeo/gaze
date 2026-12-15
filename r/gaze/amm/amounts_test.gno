package amm

import (
	"fmt"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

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

// TestLiquidityEntriesTakeWalletAmounts covers the int64 amounts of
// AddLiquidity and RemoveLiquidity: a negative amount or minimum aborts before
// a share moves, the payer check still applies, and the largest minimum
// reaches the pool whole.
func TestLiquidityEntriesTakeWalletAmounts(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("wallet-lp-yes", "wallet-lp-no", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, _, minted := AddLiquidity(cross(cur), alice(), id0, id1, "30", 500_000, 500_000, 0, 0, alice())
	lp := math.ToInt64(minted)

	adds := []struct {
		field              string
		d0, d1, min0, min1 int64
	}{
		{"amount0Desired", -1, 1_000, 0, 0},
		{"amount1Desired", 1_000, -1, 0, 0},
		{"amount0Min", 1_000, 1_000, -1, 0},
		{"amount1Min", 1_000, 1_000, 0, -1},
	}
	for _, c := range adds {
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "negative "+c.field, "VALIDATION "+c.field+" is negative", func() {
			AddLiquidity(cross(cur), alice(), id0, id1, "30", c.d0, c.d1, c.min0, c.min1, alice())
		})
	}
	removals := []struct {
		field          string
		lp, min0, min1 int64
	}{
		{"liquidity", -1, 0, 0},
		{"amount0Min", lp, -1, 0},
		{"amount1Min", lp, 0, -1},
	}
	for _, c := range removals {
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "negative "+c.field, "VALIDATION "+c.field+" is negative", func() {
			RemoveLiquidity(cross(cur), alice(), poolId, c.lp, c.min0, c.min1, alice())
		})
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "add for another account", "UNAUTHORIZED", func() {
		AddLiquidity(cross(cur), alice(), id0, id1, "30", 1_000, 1_000, 0, 0, bob())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "remove for another account", "UNAUTHORIZED", func() {
		RemoveLiquidity(cross(cur), alice(), poolId, lp, 0, 0, bob())
	})
	if !shares.BalanceOf(alice(), id0).Eq(math.I64(500_000)) || !shares.BalanceOf(alice(), id1).Eq(math.I64(500_000)) ||
		!shares.BalanceOf(alice(), LpId(poolId)).Eq(minted) {
		t.Fatal("a rejected call moved shares")
	}

	// These aborts come after the pool pulled the shares, which revive does not
	// undo, so they run last.
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "largest amount1Min", "insufficient amount1", func() {
		AddLiquidity(cross(cur), alice(), id0, id1, "30", 1_000, 1_000, 0, 1<<63-1, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "largest amount0Min", "insufficient output amount", func() {
		RemoveLiquidity(cross(cur), alice(), poolId, lp, 1<<63-1, 0, alice())
	})
}

// TestSwapEntriesTakeWalletAmounts covers the int64 amounts of SwapExactIn and
// SwapExactOut: a negative amount or limit aborts before a share moves, the
// payer check still applies, and the largest limit reaches the pool whole.
func TestSwapEntriesTakeWalletAmounts(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("wallet-swap-yes", "wallet-swap-no", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "30", 500_000, 500_000, 0, 0, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative amountIn", "VALIDATION amountIn is negative", func() {
		SwapExactIn(cross(cur), alice(), poolId, -1, 0, true, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative amountOutMin", "VALIDATION amountOutMin is negative", func() {
		SwapExactIn(cross(cur), alice(), poolId, 1_000, -1, true, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative amountOut", "VALIDATION amountOut is negative", func() {
		SwapExactOut(cross(cur), alice(), poolId, -1, 1_000, true, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative amountInMax", "VALIDATION amountInMax is negative", func() {
		SwapExactOut(cross(cur), alice(), poolId, 1_000, -1, true, alice())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "exact out for another account", "UNAUTHORIZED", func() {
		SwapExactOut(cross(cur), alice(), poolId, 1_000, 2_000, true, bob())
	})
	if !shares.BalanceOf(alice(), id0).Eq(math.I64(500_000)) || !shares.BalanceOf(alice(), id1).Eq(math.I64(500_000)) {
		t.Fatal("a rejected swap moved shares")
	}

	// The largest maximum input admits the quoted input.
	quote := QuoteExactOut(poolId, math.I64(1_000), true, nowUnix())
	testing.SetRealm(testing.NewUserRealm(alice()))
	if in := SwapExactOut(cross(cur), alice(), poolId, 1_000, 1<<63-1, true, alice()); !in.Eq(quote) {
		t.Fatalf("exact out took %s, quoted %s", in.String(), quote.String())
	}
	// The largest minimum output binds. The pool has pulled the input when it
	// aborts, which revive does not undo, so this runs last.
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "largest amountOutMin", "output below minimum", func() {
		SwapExactIn(cross(cur), alice(), poolId, 1_000, 1<<63-1, true, alice())
	})
}
