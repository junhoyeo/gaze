package router

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
)

// A deposit whose whole shares read zero is still recorded: the views report
// it and FinalizeMarket waits until its owner withdraws it (VAULT-SPEC 6.5,
// section 7 item 15).
func TestHasDepositReportsAFractionalDeposit(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	market := bootstrapClosable(cur, t, "Fractional deposit views", 0)
	useTestTreasury()
	if HasYesDeposit(market, bob()) || HasNoDeposit(market, bob()) {
		t.Fatal("a fresh user reports a deposit")
	}
	depositSide(cur, bob(), market, false, 1)
	depositSide(cur, carol(), market, false, 1_000_000)
	buyFromVault(cur, market, false, math.I64(999_998))
	if _, units, _ := PositionOf(market, bob()); !units.IsZero() {
		t.Fatalf("Bob's deposit reads %s shares", units.String())
	}
	if !HasNoDeposit(market, bob()) || HasYesDeposit(market, bob()) {
		t.Fatal("the views miss Bob's fractional NO deposit")
	}
	exitEverything(cur, t, market, carol())
	// Alice's purchase may have minted, which makes her a provider too.
	exitEverything(cur, t, market, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, false)
	if !FinalizeMarket(cross(cur), market).IsZero() {
		t.Fatal("finalize swept while Bob's deposit remained")
	}
	exitEverything(cur, t, market, bob())
	if HasNoDeposit(market, bob()) {
		t.Fatal("the withdrawal did not remove Bob's deposit")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	if FinalizeMarket(cross(cur), market).IsZero() {
		t.Fatal("finalize swept nothing after the last exit")
	}
}

func TestHasYesDepositTracksFractionalStake(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Fractional YES deposit view", 0)
	depositSide(cur, bob(), market, true, 1)
	depositSide(cur, carol(), market, true, 1_000_000)
	buyFromVault(cur, market, true, math.I64(999_998))
	yes, _, _ := PositionOf(market, bob())
	if !yes.IsZero() || !HasYesDeposit(market, bob()) {
		t.Fatal("Bob must have a recorded YES deposit with zero whole shares")
	}
	exitSide(cur, market, bob(), true)
	if HasYesDeposit(market, bob()) {
		t.Fatal("the withdrawal did not remove Bob's YES deposit")
	}
}
