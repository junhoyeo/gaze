package pmrouter

import (
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/shares"
)

func keyOf(sharesIn, collateralIn int64, isBuy bool, index int) string {
	return priceKey(&Order{Shares: math.I64(sharesIn), Collateral: math.I64(collateralIn),
		IsBuy: isBuy, Index: index})
}

// requireBookOrder checks that orders lists exactly the wanted order ids.
func requireBookOrder(t *testing.T, label string, orders []Order, want ...string) {
	t.Helper()
	if len(orders) != len(want) {
		t.Fatalf("%s: %d orders, want %d", label, len(orders), len(want))
	}
	for i, o := range orders {
		if o.Hash != want[i] {
			t.Fatalf("%s: order %d is %s, want %s", label, i, o.Hash, want[i])
		}
	}
}

// TestPriceKeyIsExact checks the book key on prices that differ by less than
// one part in 2^120, on equal prices written with different amounts, and on
// the extreme int64 amounts.
func TestPriceKeyIsExact(t *testing.T) {
	const top = int64(1<<63 - 1)
	// Ascending prices as (shares, collateral).
	prices := [][2]int64{
		{top, 1},
		{3, 1},
		{1_000_000_000, 333_333_334},
		{1 << 62, 1<<62 - 1},
		{1<<62 + 1, 1 << 62},
		{top - 1, top - 2},
		{top, top - 1},
		{1, 1},
		{1, top},
	}
	for i := 1; i < len(prices); i++ {
		lo, hi := prices[i-1], prices[i]
		if keyOf(lo[0], lo[1], false, 9) >= keyOf(hi[0], hi[1], false, 0) {
			t.Fatalf("ask %d does not sort after ask %d", i, i-1)
		}
		if keyOf(lo[0], lo[1], true, 0) <= keyOf(hi[0], hi[1], true, 9) {
			t.Fatalf("bid %d does not sort before bid %d", i, i-1)
		}
	}
	// Equal prices share the price part, and the position breaks the tie.
	for _, isBuy := range []bool{false, true} {
		early, late := keyOf(6, 2, isBuy, 1), keyOf(3, 1, isBuy, 5)
		if early[:48] != late[:48] || early >= late {
			t.Fatalf("equal prices: %s and %s", early, late)
		}
		if keyOf(1<<62, 1<<61, isBuy, 0)[:48] != keyOf(2, 1, isBuy, 0)[:48] {
			t.Fatal("equal large prices have different keys")
		}
	}
}

// TestFillAndCancelUnlistOrders checks the live index on every way an order
// leaves it except expiry: a partial fill keeps its place, and a full fill or
// a cancel removes it, on each side and direction.
func TestFillAndCancelUnlistOrders(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Live index removal", 0)
	mintShares(cur, t, marketId, 300, alice())
	mintShares(cur, t, marketId, 300, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	partial := MakeOrder(cross(cur), marketId, true, false, 100, 50, nowUnix()+3600, true, alice())
	whole := MakeOrder(cross(cur), marketId, true, false, 100, 50, nowUnix()+3600, false, alice())
	noAsk := MakeOrder(cross(cur), marketId, false, false, 100, 50, nowUnix()+3600, true, alice())
	fundLayer(30)
	yesBid := MakeOrder(cross(cur), marketId, true, true, 100, 30, nowUnix()+3600, true, alice())
	fundLayer(30)
	noBid := MakeOrder(cross(cur), marketId, false, true, 100, 30, nowUnix()+3600, true, alice())
	counts := func() string {
		return math.FormatI64(int64(GetListedOrderCount(marketId, true, false))) + "," +
			math.FormatI64(int64(GetListedOrderCount(marketId, false, false))) + "," +
			math.FormatI64(int64(GetListedOrderCount(marketId, true, true))) + "," +
			math.FormatI64(int64(GetListedOrderCount(marketId, false, true)))
	}
	if counts() != "2,1,1,1" {
		t.Fatalf("listed: %s", counts())
	}
	if GetOrder(noBid).Index != 4 {
		t.Fatalf("index: %d", GetOrder(noBid).Index)
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(20)
	FillOrder(cross(cur), partial, 40, bob())
	requireBookOrder(t, "after a partial fill", GetActiveOrders(marketId, true, false, 10), partial, whole)
	fundLayer(50)
	FillOrder(cross(cur), whole, 0, bob())
	FillOrder(cross(cur), yesBid, 0, bob())
	if counts() != "1,1,0,1" {
		t.Fatalf("listed after the full fills: %s", counts())
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, hash := range []string{partial, noAsk, noBid} {
		CancelOrder(cross(cur), hash, alice())
	}
	if counts() != "0,0,0,0" {
		t.Fatalf("listed after the cancels: %s", counts())
	}
	// A second cancel finds nothing to refund, and the fill proceeds stay
	// claimable.
	refundedShares, refundedCollateral := CancelOrder(cross(cur), partial, alice())
	eqUint(t, "second refund", refundedShares, 0)
	eqUint(t, "second refund collateral", refundedCollateral, 0)
	_, claimed := ClaimProceeds(cross(cur), partial, alice())
	eqUint(t, "proceeds after the cancel", claimed, 20)
	eqUint(t, "alice yes after the refund", shares.BalanceOf(alice(), marketId), 160)
}

// TestLargeHistoryKeepsTheBookSmall places many orders and removes all but one.
// The history views still page through every order, while routes and views
// visit only the listed order.
func TestLargeHistoryKeepsTheBookSmall(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Large order history", 0)
	const n = 60
	mintShares(cur, t, marketId, n*10, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hashes := []string{}
	for i := 0; i < n; i++ {
		hashes = append(hashes, MakeOrder(cross(cur), marketId, true, false, 10, int64(1+i%7),
			nowUnix()+3600, true, alice()))
	}
	for _, hash := range hashes[:n-1] {
		CancelOrder(cross(cur), hash, alice())
	}
	last := hashes[n-1]

	if GetMarketOrderCount(marketId) != n || GetListedOrderCount(marketId, true, false) != 1 {
		t.Fatalf("counts: %d history, %d listed", GetMarketOrderCount(marketId),
			GetListedOrderCount(marketId, true, false))
	}
	requireBookOrder(t, "active orders", GetActiveOrders(marketId, true, false, 0), last)
	page := GetMarketOrderHashes(marketId, n-5, 10)
	if len(page) != 5 || page[0] != hashes[n-5] || page[4] != last {
		t.Fatalf("history page: %d", len(page))
	}
	if len(GetUserOrderHashes(alice(), n-2, 10)) != 2 || len(GetMarketOrderHashes(marketId, n, 10)) != 0 {
		t.Fatal("history page at the end")
	}
}

// TestLegacyViewsReadTheIndex covers the depth of GetOrderbook, levels that
// round several exact prices to one basis point, and a price beyond the int64
// range of basis points.
func TestLegacyViewsReadTheIndex(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Legacy order views", 0)
	mintShares(cur, t, marketId, 30_005, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	ask := func(size, cost int64) string {
		return MakeOrder(cross(cur), marketId, true, false, size, cost, nowUnix()+3600, true, alice())
	}
	ask(10_000, 3_334)
	ask(3, 1)          // 3333.33 bps
	ask(10_000, 3_333) // 3333 bps, the same level
	ask(10_000, 3_340)
	huge := ask(1, 1_000_000_000_000_000)      // 10^19 bps
	huger := ask(1, 1_000_000_000_000_000_000) // 10^22 bps, beyond 64 bits
	fundLayer(200)
	MakeOrder(cross(cur), marketId, true, true, 1_000, 200, nowUnix()+3600, true, alice())

	bids, asks := GetOrderbook(marketId, true, 2)
	if len(bids) != 1 || bids[0].PriceBps != 2_000 {
		t.Fatalf("bid levels: %d", len(bids))
	}
	if len(asks) != 1 || asks[0].PriceBps != 3_333 || asks[0].Count != 2 {
		t.Fatalf("best two asks: %d levels", len(asks))
	}
	eqUint(t, "level depth", asks[0].Shares, 10_003)
	_, asks = GetOrderbook(marketId, true, 0)
	if len(asks) != 4 || asks[1].PriceBps != 3_334 || asks[3].PriceBps != maxPriceBps || asks[3].Count != 2 {
		t.Fatalf("all asks: %d levels", len(asks))
	}
	if !strings.Contains(Render(marketId), math.FormatI64(maxPriceBps)+" bps") {
		t.Fatal("render does not show the capped price")
	}
	requireBookOrder(t, "active orders", GetActiveOrders(marketId, true, false, 0)[4:], huge, huger)
}
