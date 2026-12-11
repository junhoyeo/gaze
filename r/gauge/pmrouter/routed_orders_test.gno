package pmrouter

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/shares"
)

func TestRoutedBuyUsesPriceThenArrival(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Routed ask priority", 0)
	mintShares(cur, t, marketId, 110_000, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	ask := func(size, cost int64, partial bool) string {
		return MakeOrder(cross(cur), marketId, true, false, math.I64(size), math.I64(cost),
			nowUnix()+3600, partial, alice())
	}
	// The first and third prices both display as 5000 bps. The cheapest
	// order requires a full fill, which is outside this buyer's budget.
	earlier := ask(20_000, 10_001, true)
	fullOnly := ask(30_000, 11_000, false)
	best := ask(20_000, 10_000, true)
	later := ask(40_000, 20_000, true)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(10_000)
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, true, math.I64(10_000),
		math.I64(1), math.I64(20_000), bob(), 0)
	eqUint(t, "shares delivered", total, 20_000)
	eqUint(t, "book shares", fromBook, 20_000)
	eqUint(t, "first eligible ask", GetOrder(best).ClaimableColl, 10_000)
	for _, hash := range []string{earlier, fullOnly, later} {
		eqUint(t, "other ask unchanged", GetOrder(hash).SharesFilled, 0)
	}
}

func TestRoutedSaleSkipsIncompatibleBids(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Routed bid priority", 0)
	mintShares(cur, t, marketId, 100, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	bid := func(size, payment int64, partial bool) string {
		fundLayer(payment)
		return MakeOrder(cross(cur), marketId, true, true, math.I64(size), math.I64(payment),
			nowUnix()+3600, partial, alice())
	}
	lower := bid(100, 30, true)
	fullOnly := bid(200, 180, false)
	best := bid(100, 70, true)

	testing.SetRealm(testing.NewUserRealm(bob()))
	before := coinOf(carol())
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, false, math.I64(100),
		math.I64(1), math.I64(70), carol(), 0)
	eqUint(t, "sale proceeds", total, 70)
	eqUint(t, "book shares", fromBook, 100)
	eqUint(t, "best eligible bid", GetOrder(best).SharesFilled, 100)
	eqUint(t, "lower bid unchanged", GetOrder(lower).SharesFilled, 0)
	eqUint(t, "full-only bid unchanged", GetOrder(fullOnly).SharesFilled, 0)
	if coinOf(carol())-before != 70 {
		t.Fatal("recipient did not receive the bid price")
	}
}

func TestRoutedBuyChecksTheEntireBudget(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Combined buy budget", 500_000)
	mintShares(cur, t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, math.I64(100), math.I64(50),
		nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(50)
	mustAbort(t, "budget must include both book and AMM", func() {
		FillOrdersThenSwap(cross(cur), marketId, true, true, math.I64(100), zero(), zero(), bob(), 0)
	})
	eqUint(t, "unchanged order", GetOrder(hash).SharesFilled, 0)
	eqUint(t, "unchanged buyer balance", shares.BalanceOf(bob(), marketId), 0)
}

func TestRoutedSaleHandlesIntegerRemainders(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Combined sale rounding", 500_000)
	mintShares(cur, t, marketId, 105, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(1)
	tiny := MakeOrder(cross(cur), marketId, true, true, math.I64(1_000), math.I64(1),
		nowUnix()+3600, true, alice())

	// A partial sale to this bid would pay zero. Swapping three shares in
	// the pool yields one opposite share, which merges with the fourth.
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, book := FillOrdersThenSwap(cross(cur), marketId, true, false, math.I64(4),
		zero(), math.I64(1), bob(), 0)
	eqUint(t, "small sale proceeds", total, 1)
	eqUint(t, "skipped zero-payment bid", book, 0)
	eqUint(t, "small sale input", shares.BalanceOf(bob(), marketId), 101)

	// A single extra share cannot form a pair. Leave it on the seller's
	// account and complete the book fill that meets the requested minimum.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(60)
	MakeOrder(cross(cur), marketId, true, true, math.I64(100), math.I64(60),
		nowUnix()+3600, true, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, book = FillOrdersThenSwap(cross(cur), marketId, true, false, math.I64(101),
		zero(), math.I64(60), bob(), 0)
	eqUint(t, "book proceeds", total, 60)
	eqUint(t, "book sale", book, 100)
	eqUint(t, "unchanged tiny bid", GetOrder(tiny).SharesFilled, 0)
	eqUint(t, "seller keeps dust", shares.BalanceOf(bob(), marketId), 1)
}

func TestRoutedBuyReturnsDustToPayer(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Combined buy rounding", 500_000)
	mintShares(cur, t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, math.I64(100), math.I64(20),
		nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(21)
	before := coinOf(bob())
	total, book := FillOrdersThenSwap(cross(cur), marketId, true, true, math.I64(21),
		zero(), math.I64(100), carol(), 0)
	eqUint(t, "shares bought", total, 100)
	eqUint(t, "shares from book", book, 100)
	eqUint(t, "maker proceeds", GetOrder(hash).ClaimableColl, 20)
	eqUint(t, "recipient shares", shares.BalanceOf(carol(), marketId), 100)
	if coinOf(bob())-before != 1 {
		t.Fatal("payer did not receive the unspent collateral")
	}
}
