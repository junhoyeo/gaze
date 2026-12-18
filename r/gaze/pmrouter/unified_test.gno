package pmrouter

import (
	"chain"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func TestRouterRegistersOnlyNewMarkets(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	id, _ := pamm.CreateMarket(cross(cur), "Router registered market", alice(), Denom, nowUnix()+86400, false)
	mustAbortWith(t, "admin cannot impersonate the router", "not the router", func() {
		RegisterFromRouter(cross(cur), id, "10")
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	RegisterFromRouter(cross(cur), id, "10")
	mustAbortWith(t, "router cannot change registration", "already registered", func() {
		RegisterFromRouter(cross(cur), id, "30")
	})
	if !IsRegistered(id) || FeeIdOf(id) != "10" {
		t.Fatal("wrong registration")
	}
}

func TestRouterOrdersBoundedAndPrepaid(cur realm, t *testing.T) {
	resetRealm()
	id := newMarket(cur, t, "Router ask order list", 0)
	mintShares(cur, t, id, 400, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	MakeOrder(cross(cur), id, true, false, 100, 1, nowUnix()+10, true, alice())
	second := MakeOrder(cross(cur), id, true, false, 100, 50, nowUnix()+3600, true, alice())
	first := MakeOrder(cross(cur), id, true, false, 100, 40, nowUnix()+3600, false, alice())
	third := MakeOrder(cross(cur), id, true, false, 100, 50, nowUnix()+3600, true, alice())
	testing.SkipHeights(3)
	page, more, _, _ := RoutingOrders(id, true, true, 1)
	if !more || len(page) != 0 {
		t.Fatal("expired order did not count against routing budget")
	}
	page, more, _, _ = RoutingOrders(id, true, true, 4)
	if more || len(page) != 3 || page[0] != first || page[1] != second || page[2] != third {
		t.Fatal("wrong price/time order")
	}
	_, _, q, paid := QuoteRoutingOrder(first, math.I64(39))
	eqUint(t, "all-or-nothing quantity", q, 0)
	eqUint(t, "all-or-nothing payment", paid, 0)
	_, _, q, paid = QuoteRoutingOrder(second, math.I64(14))
	eqUint(t, "quantity", q, 28)
	eqUint(t, "payment", paid, 14)
	mustAbortWith(t, "bypassing prepayment", "not the router", func() {
		FillRoutingOrder(cross(cur), second, q, paid, bob())
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	fundLayer(14)
	mustAbortWith(t, "wrong payment", "payment changed", func() {
		FillRoutingOrder(cross(cur), second, q, math.I64(13), bob())
	})
	moved, cost := FillRoutingOrder(cross(cur), second, q, paid, bob())
	eqUint(t, "shares moved", moved, 28)
	eqUint(t, "collateral paid", cost, 14)
	eqUint(t, "recipient shares", shares.BalanceOf(bob(), id), 28)
	eqUint(t, "maker proceeds", GetOrder(second).ClaimableColl, 14)
}

func TestReplaceBidAfterRoutedFill(cur realm, t *testing.T) {
	resetRealm()
	id := newMarket(cur, t, "Replace routed bid", 0)
	mintShares(cur, t, id, 10, chain.PackageAddress(shares.RouterPath))
	testing.SetRealm(testing.NewUserRealm(alice()))
	deadline := nowUnix() + 3600
	fundLayer(40)
	hash := MakeOrder(cross(cur), id, true, true, 100, 40, deadline, true, alice())
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	_, _, q, paid := QuoteRoutingOrder(hash, math.I64(10))
	before := coinOf(bob())
	FillRoutingOrder(cross(cur), hash, q, paid, bob())
	if coinOf(bob())-before != 4 {
		t.Fatal("wrong payout")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "non-owner replace", "not the order owner", func() {
		ReplaceOrder(cross(cur), hash, 100, 42, deadline, true, 36)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "intervening fill", "escrow changed", func() {
		ReplaceOrder(cross(cur), hash, 100, 42, deadline, true, 40)
	})
	fundLayer(5)
	mustAbort(t, "underfunded replace", func() {
		ReplaceOrder(cross(cur), hash, 100, 42, deadline, true, 36)
	})
	eqUint(t, "escrow intact", GetOrder(hash).EscrowCollateral, 36)
	fundLayer(6)
	larger := ReplaceOrder(cross(cur), hash, 100, 42, deadline, true, 36)
	eqUint(t, "new escrow", GetOrder(larger).EscrowCollateral, 42)
	eqUint(t, "old escrow", GetOrder(hash).EscrowCollateral, 0)
	testing.SetOriginSend(chain.NewCoins())
	before = coinOf(alice())
	smaller := ReplaceOrder(cross(cur), larger, 75, 30, deadline, false, 42)
	if coinOf(alice())-before != 12 || IsOrderActive(larger) || !IsOrderActive(smaller) {
		t.Fatal("wrong replacement refund or active set")
	}
	testing.SetOriginSend(chain.NewCoins())
	claimed, _ := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "original shares still claimable", claimed, 10)
}

func TestReplaceAskPortfolioAndExpiry(cur realm, t *testing.T) {
	resetRealm()
	id := newMarket(cur, t, "Replace ask portfolio", 0)
	other := newMarket(cur, t, "Second portfolio market", 0)
	mintShares(cur, t, id, 250, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	a := MakeOrder(cross(cur), id, true, false, 100, 40, nowUnix()+3600, true, alice())
	b := MakeOrder(cross(cur), id, true, false, 100, 40, nowUnix()+3600, true, alice())
	fundLayer(10)
	c := MakeOrder(cross(cur), other, false, true, 50, 10, nowUnix()+3600, true, alice())
	testing.SetOriginSend(chain.NewCoins())
	d := ReplaceOrder(cross(cur), a, 150, 60, nowUnix()+3600, true, 100)
	eqUint(t, "ask increased", shares.BalanceOf(alice(), id), 0)
	e := ReplaceOrder(cross(cur), d, 50, 20, nowUnix()+10, true, 150)
	eqUint(t, "ask decreased", shares.BalanceOf(alice(), id), 100)
	mustAbortWith(t, "stale ask cannot debit additional wallet shares", "escrow changed", func() {
		ReplaceOrder(cross(cur), e, 80, 32, nowUnix()+3600, true, 100)
	})
	eqUint(t, "maker shares unchanged", shares.BalanceOf(alice(), id), 100)
	page, more, _, _ := RoutingOrders(id, true, true, 2)
	if more || len(page) != 2 || page[0] != b || page[1] != e {
		t.Fatal("replacement retained old priority")
	}
	if GetUserMarketOrderCount(alice(), id) != 4 || GetUserOrderCount(alice()) != 5 ||
		GetUserOrders(alice(), 2, 1)[0].Hash != c || GetUserMarketOrders(alice(), id, 2, 1)[0].Hash != b {
		t.Fatal("incorrect market and global history")
	}
	depth := FrontendDepthJSON(id)
	if !strings.Contains(depth, `"asks":[{"priceBps":"4000","shares":"150","collateral":"0","count":2}]`) {
		t.Fatal(depth)
	}
	testing.SkipHeights(3)
	mustAbortWith(t, "expired replacement", "not active", func() {
		ReplaceOrder(cross(cur), e, 50, 20, nowUnix()+3600, true, 50)
	})
	PruneExpiredOrders(cross(cur), id, true, false, "", 2)
	data := FrontendOrdersJSON(alice(), id, 0, 1)
	if !strings.Contains(data, `"total":4,"orders":[{"hash":"`+e+`"`) ||
		!strings.Contains(data, `"expired":true,"fillable":false,"escrowShares":"50"`) {
		t.Fatal(data)
	}
	testing.SetOriginSend(chain.NewCoins())
	refund, _ := CancelOrder(cross(cur), e, alice())
	eqUint(t, "expired escrow returned", refund, 50)
}
