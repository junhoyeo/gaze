package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// A MsgCall passes only primitive arguments, so the entries that move a
// caller's shares take int64 amounts and convert them at the boundary
// (math.Amount). Each keeps its rules there: a negative amount aborts before
// anything moves, a zero amount aborts, a deadline of zero means none and a
// passed one aborts, an empty receiver is the caller, and the largest int64 is
// a valid amount.

// TestVaultEntriesTakeInt64Amounts covers DepositToVault,
// DepositToVaultWithDeadline, WithdrawFromVault and
// WithdrawFromVaultWithDeadline.
func TestVaultEntriesTakeInt64Amounts(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Vault entry amounts", 0)
	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	mustAbortWith(t, "negative deposit", "VALIDATION shareAmount is negative", func() {
		DepositToVault(cross(cur), market, true, -1, carol())
	})
	mustAbortWith(t, "negative deposit with a deadline", "VALIDATION shareAmount is negative", func() {
		DepositToVaultWithDeadline(cross(cur), market, true, -1, carol(), 0)
	})
	mustAbortWith(t, "zero deposit", "VALIDATION zero shares", func() {
		DepositToVault(cross(cur), market, true, 0, carol())
	})
	mustAbortWith(t, "deposit after its deadline", "TIMING deadline passed", func() {
		DepositToVaultWithDeadline(cross(cur), market, true, 1_000, carol(), nowUnix()-1)
	})
	if HasYesDeposit(market, carol()) {
		t.Fatal("a refused deposit was recorded")
	}
	eqUint(t, "Carol's YES after the refused deposits", shares.BalanceOf(carol(), market), 10_000)

	// A deadline at the block time is met, and an empty receiver is the caller.
	DepositToVaultWithDeadline(cross(cur), market, true, 4_000, address(""), nowUnix())
	yesUnits, _, _ := PositionOf(market, carol())
	eqUint(t, "Carol's deposit", yesUnits, 4_000)

	ageDeposit(market, carol())
	mustAbortWith(t, "negative withdrawal", "VALIDATION vaultShares is negative", func() {
		WithdrawFromVault(cross(cur), market, true, -1, carol())
	})
	mustAbortWith(t, "negative withdrawal with a deadline", "VALIDATION vaultShares is negative", func() {
		WithdrawFromVaultWithDeadline(cross(cur), market, true, -1, carol(), 0)
	})
	mustAbortWith(t, "zero withdrawal", "VALIDATION zero shares", func() {
		WithdrawFromVault(cross(cur), market, true, 0, carol())
	})
	mustAbortWith(t, "withdrawal after its deadline", "TIMING deadline passed", func() {
		WithdrawFromVaultWithDeadline(cross(cur), market, true, 1_000, carol(), nowUnix()-1)
	})
	yesUnits, _, _ = PositionOf(market, carol())
	eqUint(t, "Carol's deposit after the refused withdrawals", yesUnits, 4_000)

	out, _ := WithdrawFromVaultWithDeadline(cross(cur), market, true, 1_000, address(""), nowUnix())
	eqUint(t, "withdrawal to the caller", out, 1_000)
	eqUint(t, "Carol's YES after the withdrawal", shares.BalanceOf(carol(), market), 7_000)
	// A request of the largest int64 pays the rest of the deposit.
	out, _ = WithdrawFromVault(cross(cur), market, true, 1<<63-1, carol())
	eqUint(t, "rest of the deposit", out, 3_000)
	if HasYesDeposit(market, carol()) {
		t.Fatal("the full withdrawal left a deposit")
	}
	eqUint(t, "Carol's YES at the end", shares.BalanceOf(carol(), market), 10_000)
}

// TestSellEntriesTakeInt64Amounts covers Sell and SellWithSweep. A minimum
// equal to the output is met and one above it aborts, and SellWithSweep
// refuses a passed deadline before it takes a share.
func TestSellEntriesTakeInt64Amounts(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Sell entry amounts", 1_000_000)
	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	mustAbortWith(t, "negative sale", "VALIDATION sharesIn is negative", func() {
		Sell(cross(cur), market, true, -1, 0, carol())
	})
	mustAbortWith(t, "negative sale minimum", "VALIDATION minOut is negative", func() {
		Sell(cross(cur), market, true, 1_000, -1, carol())
	})
	mustAbortWith(t, "zero sale", "VALIDATION zero shares", func() {
		Sell(cross(cur), market, true, 0, 0, carol())
	})
	mustAbortWith(t, "negative sweep sale", "VALIDATION sharesIn is negative", func() {
		SellWithSweep(cross(cur), market, true, -1, 0, 0, carol(), 0)
	})
	mustAbortWith(t, "negative sweep sale minimum", "VALIDATION minOut is negative", func() {
		SellWithSweep(cross(cur), market, true, 1_000, -1, 0, carol(), 0)
	})
	mustAbortWith(t, "zero sweep sale", "VALIDATION zero shares", func() {
		SellWithSweep(cross(cur), market, true, 0, 0, 0, carol(), 0)
	})
	mustAbortWith(t, "sweep sale after its deadline", "TIMING deadline passed", func() {
		SellWithSweep(cross(cur), market, true, 1_000, 0, 0, carol(), nowUnix()-1)
	})
	eqUint(t, "Carol's YES after the refused sales", shares.BalanceOf(carol(), market), 10_000)
	if coinBalanceOf(carol()) != 0 {
		t.Fatalf("the refused sales paid Carol %d", coinBalanceOf(carol()))
	}

	// A minimum equal to the output is met, and an empty recipient is the
	// seller.
	quote := QuoteSell(market, true, math.I64(2_000))
	out, _ := Sell(cross(cur), market, true, 2_000, math.ToInt64(quote), address(""))
	if quote.IsZero() || !out.Eq(quote) || coinBalanceOf(carol()) != math.ToInt64(out) {
		t.Fatalf("the sale paid %s of a %s quote; Carol holds %d", out.String(), quote.String(), coinBalanceOf(carol()))
	}
	coins := coinBalanceOf(carol())
	total, _, _, _ := SellWithSweep(cross(cur), market, true, 2_000, 0, 0, address(""), nowUnix())
	if total.IsZero() || coinBalanceOf(carol())-coins != math.ToInt64(total) {
		t.Fatalf("the sweep sale paid %s; Carol received %d", total.String(), coinBalanceOf(carol())-coins)
	}
	// This abort comes after the route ran, and revive keeps what the route
	// moved, so it is the last step.
	quote = QuoteSell(market, true, math.I64(2_000))
	mustAbortWith(t, "sale below its minimum", "SLIPPAGE insufficient output", func() {
		Sell(cross(cur), market, true, 2_000, math.ToInt64(quote)+1, carol())
	})
}
