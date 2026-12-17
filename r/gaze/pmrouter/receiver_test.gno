package pmrouter

import (
	"chain"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// TestInvalidDestinationsAbortBeforeAnythingMoves covers the to of every entry.
// A MsgCall passes it as a string that nothing checks, so a typo or the upper
// case spelling of an address, which address.IsValid accepts, would receive
// shares or collateral, or own an order, that nobody can use. Each call aborts
// with the receiver check, which runs before the call moves anything: the paid
// calls are funded, and afterwards the balances, the order and the order count
// are as they were. A routed buy refuses its destination before its first fill.
//
// A canonical destination still works: an order placed for Carol is paid by
// Alice and belongs to Carol, so only Carol cancels it, and her empty
// destination returns the escrow to her.
func TestInvalidDestinationsAbortBeforeAnythingMoves(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders invalid destinations", 500_000)
	noId := pamm.GetMarket(marketId).NoId
	mintShares(cur, t, marketId, 120, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, 100, 40, nowUnix()+3600, true, alice())
	// Bob buys half of the order, so it has proceeds for Alice to claim.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(20)
	FillOrder(cross(cur), hash, 50, bob())

	holdings := func() string {
		o := GetOrder(hash)
		return strings.Join([]string{math.FormatI64(coinOf(alice())), math.FormatI64(coinOf(bob())),
			shares.BalanceOf(alice(), marketId).String(), shares.BalanceOf(bob(), marketId).String(),
			shares.BalanceOf(bob(), noId).String(), o.SharesFilled.String(), o.EscrowShares.String(),
			o.ClaimableColl.String(), boolString(o.Active), itoa(GetMarketOrderCount(marketId))}, " ")
	}
	before, layerBefore, funded := holdings(), layerBalance(), int64(0)
	entries := []struct {
		name   string
		caller address
		pay    int64
		call   func(to address)
	}{
		{"MakeOrder", alice(), 0, func(to address) {
			MakeOrder(cross(cur), marketId, true, false, 10, 4, nowUnix()+3600, true, to)
		}},
		{"FillOrder", bob(), 4, func(to address) { FillOrder(cross(cur), hash, 10, to) }},
		{"CancelOrder", alice(), 0, func(to address) { CancelOrder(cross(cur), hash, to) }},
		{"ClaimProceeds", alice(), 0, func(to address) { ClaimProceeds(cross(cur), hash, to) }},
		{"SwapShares", bob(), 0, func(to address) { SwapShares(cross(cur), marketId, true, 10, 0, to) }},
		{"FillOrdersThenSwap", bob(), 8, func(to address) {
			FillOrdersThenSwap(cross(cur), marketId, true, true, 8, 0, 0, 0, to, 0)
		}},
	}
	for _, bad := range []address{"g1typo", address(strings.ToUpper(alice().String()))} {
		for _, e := range entries {
			testing.SetRealm(testing.NewUserRealm(e.caller))
			testing.SetOriginSend(chain.NewCoins())
			if e.pay > 0 {
				fundLayer(e.pay)
				funded += e.pay
			}
			mustAbortWith(t, e.name+" to "+bad.String(), "VALIDATION invalid receiver address", func() {
				e.call(bad)
			})
		}
	}
	testing.SetOriginSend(chain.NewCoins())
	if got := holdings(); got != before {
		t.Fatalf("a refused destination moved something: %s, was %s", got, before)
	}
	if got := layerBalance() - layerBefore; got != funded {
		t.Fatalf("the layer gained %d from %d of refused payments", got, funded)
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	forCarol := MakeOrder(cross(cur), marketId, true, false, 10, 4, nowUnix()+3600, true, carol())
	if GetOrder(forCarol).Owner != carol() || GetUserOrderCount(carol()) != 1 {
		t.Fatal("the order does not belong to carol")
	}
	eqUint(t, "alice's shares after the escrow", shares.BalanceOf(alice(), marketId), 10)
	mustAbortWith(t, "the payer cancels", "UNAUTHORIZED", func() {
		testing.SetOriginSend(chain.NewCoins())
		CancelOrder(cross(cur), forCarol, alice())
	})
	testing.SetRealm(testing.NewUserRealm(carol()))
	testing.SetOriginSend(chain.NewCoins())
	refunded, _ := CancelOrder(cross(cur), forCarol, address(""))
	eqUint(t, "escrow returned", refunded, 10)
	eqUint(t, "carol's shares", shares.BalanceOf(carol(), marketId), 10)
}
