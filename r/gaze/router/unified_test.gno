package router

import (
	"chain"
	"chain/banker"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func TestUnifiedAskPriorityRefund(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Unified ask priority", 0)
	if !pmrouter.IsRegistered(id) || pmrouter.FeeIdOf(id) != FeeIdOf(id) {
		t.Fatal("bootstrap did not register the matching order market")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, alice())
	d := nowUnix() + 100
	testing.SetRealm(testing.NewUserRealm(alice()))
	better := pmrouter.MakeOrder(cross(cur), id, true, false, 10, 3, d, true, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	tie := pmrouter.MakeOrder(cross(cur), id, true, false, 10, 4, d, true, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	last := pmrouter.MakeOrder(cross(cur), id, true, false, 10, 4, d, true, alice())
	placeAsk(cur, t, id, alice(), 10, 4000)
	placeAsk(cur, t, id, alice(), 10, 5000)
	p := planUnified(id, true, true, math.I64(10), 4000)
	if len(p.fills) != 3 || p.fills[0].hash != better || p.fills[1].priceBps != 4000 || p.fills[2].hash != tie || p.quantity.String() != "27" {
		t.Fatal("expected lower price first, pooled tie then FIFO with cumulative ceiling")
	}
	q := QuoteBuyUnifiedJSON(id, true, 20, 4000, bob(), carol(), false, d)
	if !strings.Contains(q, `"refundRaw":"5"`) || !strings.Contains(q, `"desiredSharesRaw":"40"`) || !strings.Contains(q, last) {
		t.Fatal(q)
	}
	before := banker.NewReadonlyBanker().GetCoin(bob(), Denom)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(20)
	total, book, n, source := BuyUnified(cross(cur), id, true, 20, 40, 4000, carol(), false, d)
	if total.String() != "40" || !total.Eq(book) || n != 4 || source != "mult" || !shares.BalanceOf(carol(), id).Eq(total) {
		t.Fatal("execution disagrees with quote")
	}
	if banker.NewReadonlyBanker().GetCoin(bob(), Denom)-before != 5 || routerBalance() != 0 || pmrouter.GetOrder(last).ClaimableColl.String() != "4" || orderbook.AskDepth(id, true, 5000).String() != "10" {
		t.Fatal("incorrect payer refund, maker proceeds or price limit")
	}
}

func TestUnifiedBidPriority(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Unified bid priority", 1000000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, bob())
	placeBid(cur, t, id, alice(), 5, 5000)
	placeBid(cur, t, id, alice(), 4, 4000)
	d := nowUnix() + 100
	testing.SetRealm(testing.NewUserRealm(alice()))
	coins := chain.NewCoins(chain.NewCoin(Denom, 6))
	testing.IssueCoins(chain.PackageAddress(shares.PmRouterPath), coins)
	testing.SetOriginSend(coins)
	h := pmrouter.MakeOrder(cross(cur), id, true, true, 10, 6, d, true, alice())
	q := QuoteSellUnifiedJSON(id, true, 20, 5000, bob(), carol(), d)
	if !strings.Contains(q, `"collateralOutRaw":"11"`) || !strings.Contains(q, h) {
		t.Fatal(q)
	}
	before := banker.NewReadonlyBanker().GetCoin(carol(), Denom)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(0)
	total, book, n, source := SellUnified(cross(cur), id, true, 20, 11, 5000, carol(), d)
	if total.String() != "11" || !total.Eq(book) || n != 2 || source != "mult" || banker.NewReadonlyBanker().GetCoin(carol(), Denom)-before != 11 {
		t.Fatal("bid execution disagrees with quote")
	}
	if pmrouter.GetOrder(h).ClaimableShares.String() != "10" || orderbook.BidDepth(id, true, 4000).String() != "4" {
		t.Fatal("incorrect maker shares or floor")
	}
}

func TestUnifiedExactRatioAndPolicy(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Unified exact ratio", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50000)
	Buy(cross(cur), id, true, 50000, 0, alice())
	d := nowUnix() + 100
	testing.SetRealm(testing.NewUserRealm(alice()))
	pmrouter.MakeOrder(cross(cur), id, true, false, 20000, 7998, d, false, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	h := pmrouter.MakeOrder(cross(cur), id, true, false, 20000, 7999, d, true, alice())
	placeAsk(cur, t, id, alice(), 10, 4000)
	if len(planUnified(id, true, true, math.I64(4), 3999).fills) != 0 {
		t.Fatal("unaffordable whole order and above-limit fraction must not fill")
	}
	p := planUnified(id, true, true, math.I64(4), 4000)
	if len(p.fills) != 1 || p.fills[0].hash != h {
		t.Fatal("3999.5 bps must beat 4000 bps")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(4)
	got, _, _, source := BuyUnified(cross(cur), id, true, 4, 10, 4000, bob(), false, d)
	if got.String() != "10" || source != "orders" || pmrouter.GetOrder(h).ClaimableColl.String() != "4" {
		t.Fatal("wrong partial invoice")
	}
	if !strings.Contains(QuoteBuyUnifiedJSON(id, false, 4, 0, bob(), bob(), true, d), `"oppositeVaultSharesRaw":"4"`) {
		t.Fatal("explicit fallback must still be available when books are skipped")
	}
}

func TestUnifiedReceiptSize(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Bounded receipt", 0)
	// Stress the largest per-fill representation: full hashes and 19-digit
	// amounts. Do not depend on the small values in the execution fixtures.
	const max = 9223372036854775807
	large := math.I64(max)
	p := &unifiedBook{quantity: large, payment: large, orderQuantity: large, orderPayment: large}
	for i := 0; i < MaxUnifiedFills; i++ {
		p.fills = append(p.fills, bookFill{hash: strings.Repeat("a", 64),
			quantity: large, payment: large, priceShares: large, priceCollateral: large})
	}
	r := newLiveBuyRoute(id, alice())
	r.unified, r.bookShares, r.bookUsed = p, large, large
	r.vaultReason, r.ammReason, r.mintReason = "insufficient-sustained-depth", "no-usable-swap", "disabled-by-policy"
	buy := liveBuyJSON("receipt", "buy", id, true, large, large, 9999, alice(), bob(), false, max, r)
	sell := liveSellJSON("receipt", id, true, large, large, 9999, alice(), bob(), max,
		large, large, large, large, large, large, 9999, p)
	if len(buy) > 4096 || len(sell) > 4096 {
		t.Fatalf("receipt exceeds Gno event limit: buy %d, sell %d", len(buy), len(sell))
	}
}

func TestUnifiedBoundedWalkAndExpiry(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Unified bounded walk", 0)
	if TryQuoteSellUnifiedJSON(id, true, 10, 1, alice(), alice(), nowUnix()+10) != "" {
		t.Fatal("empty sale must not produce an executable quote")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, alice())
	for i := 0; i < MaxUnifiedOrderScan+1; i++ {
		testing.SetRealm(testing.NewUserRealm(alice()))
		testing.SetOriginSend(chain.NewCoins())
		pmrouter.MakeOrder(cross(cur), id, true, false, 2, 1, nowUnix()+5, true, alice())
	}
	placeAsk(cur, t, id, alice(), 10, 6000)
	p := planUnified(id, true, true, math.I64(100), 9999)
	if !p.truncated || len(p.fills) != MaxUnifiedFills || !p.left.Eq(math.I64(100-MaxUnifiedFills)) || !p.orderPayment.Eq(p.payment) {
		t.Fatal("must stop at the combined fill bound before worse liquidity")
	}
	testing.SkipHeights(2)
	p = planUnified(id, true, true, math.I64(100), 9999)
	if !p.truncated || len(p.fills) != 0 {
		t.Fatal("do not jump an unseen price beyond the scan limit")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	removed, _ := pmrouter.PruneExpiredOrders(cross(cur), id, true, false, "", MaxUnifiedOrderScan)
	if removed != MaxUnifiedOrderScan {
		t.Fatal("bounded pruning must clear the expired prefix")
	}
	p = planUnified(id, true, true, math.I64(100), 9999)
	if p.truncated || len(p.fills) != 1 || p.fills[0].priceBps != 6000 {
		t.Fatal("expired FIFO asks must not mask pooled liquidity")
	}
}
