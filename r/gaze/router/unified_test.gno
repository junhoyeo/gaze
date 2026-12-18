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
	testing.SetOriginSend(chain.NewCoins())
	better := pmrouter.MakeOrder(cross(cur), id, true, false, 10, 3, d, true, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	tie := pmrouter.MakeOrder(cross(cur), id, true, false, 10, 4, d, true, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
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
	testing.SetOriginSend(chain.NewCoins())
	pmrouter.MakeOrder(cross(cur), id, true, false, 20000, 7998, d, false, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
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
	// Stress the largest representation of every field: full hashes, 19-digit
	// amounts, sums of eight such amounts and every reason string at once. Do
	// not depend on the small values in the execution fixtures.
	const max = 9223372036854775807
	large := math.I64(max)
	sum := math.Mul(large, math.I64(MaxUnifiedFills))
	p := &unifiedBook{quantity: sum, payment: sum, orderQuantity: sum, orderPayment: sum, left: large}
	for i := 0; i < MaxUnifiedFills; i++ {
		p.fills = append(p.fills, bookFill{hash: strings.Repeat("f", 64), priceBps: 9999,
			quantity: large, payment: large, priceShares: large, priceCollateral: large})
	}
	p.truncated = true
	r := newLiveBuyRoute(id, alice())
	r.unified, r.levels, r.previousUnlockAt, r.feeBps = p, MaxUnifiedFills, max, 10000
	r.bookUsed, r.bookShares = sum, sum
	r.vaultUsed, r.vaultShares, r.ammUsed, r.ammShares = large, large, large, large
	r.mintUsed, r.mintShares, r.refund = large, large, large
	r.bookReason, r.vaultReason = "no-fill-at-eligible-levels", "insufficient-window-depth"
	r.ammReason, r.mintReason = "no-usable-swap", "disabled-by-policy"
	buy := liveBuyJSON("receipt", "buy", id, true, sum, sum, 9999, alice(), bob(), true, max, r)
	sell := liveSellJSON("receipt", id, true, sum, sum, 9999, alice(), bob(), max,
		sum, sum, large, large, large, large, 10000, p)
	// The event limit is 4,096 bytes per attribute; stay strictly below it.
	if len(buy) >= 4096 || len(sell) >= 4096 {
		t.Fatalf("receipt exceeds Gno event limit: buy %d, sell %d", len(buy), len(sell))
	}
	t.Logf("worst-case receipt bytes: buy %d, sell %d", len(buy), len(sell))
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

// A scan that ends on expired listings proves nothing about the pooled book
// when the last listing it read cannot be filled within the taker's limit.
func TestUnifiedExpiredBoundaryDoesNotMaskPooled(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Expired boundary grief", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, alice())
	for i := 0; i < MaxUnifiedOrderScan+1; i++ {
		testing.SetRealm(testing.NewUserRealm(alice()))
		testing.SetOriginSend(chain.NewCoins())
		// 10000 bps: never within a book limit.
		pmrouter.MakeOrder(cross(cur), id, true, false, 2, 2, nowUnix()+5, true, alice())
	}
	placeAsk(cur, t, id, alice(), 10, 4000)
	testing.SkipHeights(2)
	p := planUnified(id, true, true, math.I64(100), 9999)
	if p.truncated || len(p.fills) != 1 || p.fills[0].hash != "" || p.fills[0].priceBps != 4000 ||
		p.quantity.String() != "10" || p.left.String() != "96" {
		t.Fatalf("expired boundary above the limit must not switch off the pooled book: fills=%d truncated=%v left=%s",
			len(p.fills), p.truncated, p.left.String())
	}
}

// An unseen individual order can be better than the pooled head only while the
// boundary is. A boundary that is better than the head and within the limit
// still truncates; one that only ties it, or exceeds the limit, does not.
func TestUnifiedBoundaryComparison(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Boundary comparison", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, alice())
	for i := 0; i < MaxUnifiedOrderScan+1; i++ {
		testing.SetRealm(testing.NewUserRealm(alice()))
		testing.SetOriginSend(chain.NewCoins())
		// 5000 bps, listed ahead of the pooled 6000 bps level.
		pmrouter.MakeOrder(cross(cur), id, true, false, 2, 1, nowUnix()+5, true, alice())
	}
	placeAsk(cur, t, id, alice(), 10, 6000)
	testing.SkipHeights(2)
	p := planUnified(id, true, true, math.I64(100), 9999)
	if !p.truncated || len(p.fills) != 0 {
		t.Fatal("an unseen order that may beat the pooled head within the limit must stop the plan")
	}
	p = planUnified(id, true, true, math.I64(100), 4999)
	if p.truncated || len(p.fills) != 0 {
		t.Fatal("a boundary and head beyond the limit have nothing to hide")
	}
	placeAsk(cur, t, id, alice(), 10, 5000)
	p = planUnified(id, true, true, math.I64(100), 9999)
	if p.truncated != true || len(p.fills) != 1 || p.fills[0].priceBps != 5000 {
		t.Fatal("a pooled tie wins, then the plan stops at the unseen worse head")
	}
}

// The fill cap is only a truncation when the next head could still be taken.
func TestUnifiedFillCapTruncatesOnlyEligibleHeads(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Fill cap eligibility", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, alice())
	for i := 0; i < MaxUnifiedFills; i++ {
		testing.SetRealm(testing.NewUserRealm(alice()))
		testing.SetOriginSend(chain.NewCoins())
		pmrouter.MakeOrder(cross(cur), id, true, false, 2, 1, nowUnix()+100, true, alice())
	}
	placeAsk(cur, t, id, alice(), 10, 9000)
	p := planUnified(id, true, true, math.I64(100), 6000)
	if len(p.fills) != MaxUnifiedFills || p.truncated {
		t.Fatalf("a head above the limit is not a truncation: fills=%d truncated=%v", len(p.fills), p.truncated)
	}
	p = planUnified(id, true, true, math.I64(100), 9999)
	if len(p.fills) != MaxUnifiedFills || !p.truncated {
		t.Fatalf("an eligible head after the cap is a truncation: fills=%d truncated=%v", len(p.fills), p.truncated)
	}
}

// placeOrderBid posts an individual bid for YES shares. The attached coins are
// the escrow. It is a function value so that the paid entry point is called
// from the test's own frame count, like placeAsk.
var placeOrderBid = func(cur realm, t *testing.T, id string, who address, shareAmount, collateral, ttl int64) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	coins := chain.NewCoins(chain.NewCoin(Denom, collateral))
	testing.IssueCoins(chain.PackageAddress(shares.PmRouterPath), coins)
	testing.SetOriginSend(coins)
	pmrouter.MakeOrder(cross(cur), id, true, true, shareAmount, collateral, nowUnix()+ttl, true, who)
	testing.SetOriginSend(chain.NewCoins())
}

// The sale side mirrors the buy side: an unseen individual bid is priced no
// higher than the last one read, so it can precede the pooled head only while
// that boundary is at or above the head and the taker's floor.
func TestUnifiedSellBoundary(cur realm, t *testing.T) {
	resetRealm()
	// 33 expired bids at 1000 bps lie below the 5000 floor and the pooled
	// 6000 level: nothing unseen can be filled, so the pooled bid fills.
	id := bootstrap(cur, t, "Sell boundary below floor", 0)
	for i := 0; i < MaxUnifiedOrderScan+1; i++ {
		placeOrderBid(cur, t, id, alice(), 10, 1, 5)
	}
	placeBid(cur, t, id, alice(), 10, 6000)
	testing.SkipHeights(2)
	p := planUnified(id, true, false, math.I64(100), 5000)
	if p.truncated || len(p.fills) != 1 || p.fills[0].hash != "" || p.fills[0].priceBps != 6000 || p.quantity.IsZero() {
		t.Fatalf("expired bids below the floor must not mask the pooled bid: fills=%d truncated=%v", len(p.fills), p.truncated)
	}

	// 33 expired bids at 7000 bps may hide a live bid above the pooled 6000
	// level and above the floor: stop before taking the lower pooled price.
	id = bootstrap(cur, t, "Sell boundary above head", 0)
	for i := 0; i < MaxUnifiedOrderScan+1; i++ {
		placeOrderBid(cur, t, id, alice(), 10, 7, 5)
	}
	placeBid(cur, t, id, alice(), 10, 6000)
	testing.SkipHeights(2)
	p = planUnified(id, true, false, math.I64(100), 5000)
	if !p.truncated || len(p.fills) != 0 {
		t.Fatalf("an unseen bid above the pooled head must stop the plan: fills=%d truncated=%v", len(p.fills), p.truncated)
	}

	// A pooled bid at the boundary price wins the tie and fills, and the plan
	// then stops, because the unseen bids may still be at that price.
	placeBid(cur, t, id, alice(), 10, 7000)
	p = planUnified(id, true, false, math.I64(100), 5000)
	if !p.truncated || len(p.fills) != 1 || p.fills[0].hash != "" || p.fills[0].priceBps != 7000 {
		t.Fatalf("a pooled tie fills first, then stops: fills=%d truncated=%v", len(p.fills), p.truncated)
	}
}

// A head that quotes nothing is dust or an all-or-nothing order that does not
// fit. It is skipped, so reaching the fill cap in front of one is no cut.
func TestUnifiedFillCapIgnoresUnfillableOrderHead(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Fill cap dust head", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100)
	Buy(cross(cur), id, true, 100, 0, alice())
	for i := 0; i < MaxUnifiedFills; i++ {
		testing.SetRealm(testing.NewUserRealm(alice()))
		testing.SetOriginSend(chain.NewCoins())
		pmrouter.MakeOrder(cross(cur), id, true, false, 2, 1, nowUnix()+100, true, alice())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	pmrouter.MakeOrder(cross(cur), id, true, false, 20, 10, nowUnix()+100, false, alice())
	p := planUnified(id, true, true, math.I64(10), 9999)
	if len(p.fills) != MaxUnifiedFills || p.left.String() != "2" || p.truncated {
		t.Fatalf("an all-or-nothing head that does not fit is no truncation: fills=%d left=%s truncated=%v",
			len(p.fills), p.left.String(), p.truncated)
	}

	// A smaller ask at the same price sits behind the all-or-nothing ask.
	// The cap must still report that fill without spending the remainder.
	pmrouter.MakeOrder(cross(cur), id, true, false, 2, 1, nowUnix()+100, true, alice())
	p = planUnified(id, true, true, math.I64(10), 9999)
	if len(p.fills) != MaxUnifiedFills || p.left.String() != "2" || !p.truncated {
		t.Fatalf("a later fillable ask must count as a truncation: fills=%d left=%s truncated=%v",
			len(p.fills), p.left.String(), p.truncated)
	}
}

func TestUnifiedFillCapSkipsPooledBidDust(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Fill cap pooled dust", 0)
	for i := 0; i < MaxUnifiedFills; i++ {
		placeOrderBid(cur, t, id, alice(), 2, 1, 100)
	}
	placeBid(cur, t, id, alice(), 10, 4000)
	// The remaining share earns zero at the pooled bid, even within the floor.
	p := planUnified(id, true, false, math.I64(17), 3000)
	if len(p.fills) != MaxUnifiedFills || p.left.String() != "1" || p.truncated {
		t.Fatalf("a dust bid is not a truncation: fills=%d left=%s truncated=%v",
			len(p.fills), p.left.String(), p.truncated)
	}
}
