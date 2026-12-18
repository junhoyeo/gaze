package pmrouter

import (
	"chain"
	"chain/banker"
	"chain/runtime"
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

func resetRealm() {
	orders = avl.NewTree()
	marketOrders = avl.NewTree()
	userOrders = avl.NewTree()
	marketCount = avl.NewTree()
	userCount = avl.NewTree()
	feeIds = avl.NewTree()
	nonces = avl.NewTree()
	tradeTotal = avl.NewTree()
	books = avl.NewTree()
}

func orderLayerAddr() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter")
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

func coinOf(who address) int64 {
	return banker.NewReadonlyBanker().GetCoin(who, Denom)
}

func fundLayer(amount int64) {
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(orderLayerAddr(), coins)
	testing.SetOriginSend(coins)
}

// newMarket creates a market, registers it for orders, and seeds the pool so
// that the AMM legs have liquidity. Without a seed, the order layer opens the
// empty pool, because only a deployment realm may, and alice is the caller again
// for the helpers that follow.
var newMarket = func(cur realm, t *testing.T, desc string, seed int64) string {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := pamm.CreateMarket(cross(cur), desc, alice(), Denom, nowUnix()+86400, false)
	Register(cross(cur), marketId, "30")
	if seed > 0 {
		coins := chain.NewCoins(chain.NewCoin(Denom, seed))
		testing.IssueCoins(collateralAddr(), coins)
		testing.SetOriginSend(coins)
		pamm.SplitAndAddLiquidity(cross(cur), marketId, seed, "30", 0, 0, 0, alice(), 0)
	} else {
		testing.SetRealm(testing.NewCodeRealm(shares.PmRouterPath))
		pamm.EnsurePool(cross(cur), marketId, "30")
		testing.SetRealm(testing.NewUserRealm(alice()))
	}
	return marketId
}

// mintShares gives a holder both sides of a market.
var mintShares = func(cur realm, t *testing.T, marketId string, amount int64, to address) {
	t.Helper()
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(collateralAddr(), coins)
	testing.SetOriginSend(coins)
	pamm.Split(cross(cur), marketId, amount, to)
	// The chain delivers coins to one call only. Leaving them in OriginSend
	// would look like attached coins on the zero-payment call that follows.
	testing.SetOriginSend(chain.NewCoins())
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

func eqUint(t *testing.T, label string, got *uint256.Uint, want int64) {
	t.Helper()
	if got.String() != math.I64(want).String() {
		t.Fatalf("%s: got %s, want %d", label, got.String(), want)
	}
}

// TestBuyOrderIsFilledByASeller covers a buy order: the maker escrows collateral
// for shares, a seller fills it, and the maker claims the shares.
func TestBuyOrderIsFilledByASeller(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders buy market", 0)
	mintShares(cur, t, marketId, 100, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(40)
	hash := MakeOrder(cross(cur), marketId, true, true, 100, 40, nowUnix()+3600,
		true, alice())
	if !IsOrderActive(hash) {
		t.Fatal("order is not active")
	}
	order := GetOrder(hash)
	eqUint(t, "escrow", order.EscrowCollateral, 40)

	// Bob sells forty shares into the order and takes the collateral.
	testing.SetRealm(testing.NewUserRealm(bob()))
	before := coinOf(bob())
	filled, paid := FillOrder(cross(cur), hash, 40, bob())
	eqUint(t, "shares filled", filled, 40)
	eqUint(t, "collateral paid", paid, 16)
	if coinOf(bob())-before != 16 {
		t.Fatalf("seller received %d", coinOf(bob())-before)
	}
	eqUint(t, "seller shares left", shares.BalanceOf(bob(), marketId), 60)

	// The maker claims the shares it bought.
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	claimedShares, claimedColl := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "claimed shares", claimedShares, 40)
	eqUint(t, "claimed collateral", claimedColl, 0)
	eqUint(t, "alice yes", shares.BalanceOf(alice(), marketId), 40)
	order = GetOrder(hash)
	eqUint(t, "remaining escrow", order.EscrowCollateral, 24)
	if !IsOrderActive(hash) {
		t.Fatal("a partially filled order is not active")
	}
}

// TestSellOrderIsFilledByABuyer covers a sell order: the maker escrows shares for
// collateral, a buyer fills it, and the maker claims the collateral.
func TestSellOrderIsFilledByABuyer(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders sell market", 0)
	mintShares(cur, t, marketId, 100, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, 100, 60, nowUnix()+3600,
		true, alice())
	eqUint(t, "escrow shares", GetOrder(hash).EscrowShares, 100)
	eqUint(t, "alice yes left", shares.BalanceOf(alice(), marketId), 0)

	// Bob buys half of the order.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(30)
	filled, paid := FillOrder(cross(cur), hash, 50, bob())
	eqUint(t, "shares filled", filled, 50)
	eqUint(t, "collateral paid", paid, 30)
	eqUint(t, "bob yes", shares.BalanceOf(bob(), marketId), 50)

	// The maker claims the collateral.
	testing.SetRealm(testing.NewUserRealm(alice()))
	before := coinOf(alice())
	testing.SetOriginSend(chain.NewCoins())
	_, claimed := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "claimed collateral", claimed, 30)
	if coinOf(alice())-before != 30 {
		t.Fatalf("maker received %d", coinOf(alice())-before)
	}
	eqUint(t, "remaining escrow", GetOrder(hash).EscrowShares, 50)
}

// TestAllOrNothingOrder covers the flag that refuses a partial fill.
func TestAllOrNothingOrder(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders all or nothing", 0)
	mintShares(cur, t, marketId, 100, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(40)
	hash := MakeOrder(cross(cur), marketId, true, true, 100, 40, nowUnix()+3600,
		false, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "partial fill of an all or nothing order", func() {
		FillOrder(cross(cur), hash, 30, bob())
	})
	// The same order accepts the full amount.
	filled, _ := FillOrder(cross(cur), hash, 100, bob())
	eqUint(t, "filled", filled, 100)
	if IsOrderActive(hash) {
		t.Fatal("a filled order is still active")
	}
	eqUint(t, "escrow", GetOrder(hash).EscrowCollateral, 0)
}

// TestFullFillConsumesTheEscrowExactly covers the last fill of an order: it takes
// the remaining escrow without rounding dust.
func TestFullFillConsumesTheEscrowExactly(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders exact escrow", 0)
	mintShares(cur, t, marketId, 300, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(100)
	// A price that does not divide evenly: 100 collateral for 300 shares.
	hash := MakeOrder(cross(cur), marketId, true, true, 300, 100,
		nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	filled, paid := FillOrder(cross(cur), hash, 100, bob())
	eqUint(t, "first fill shares", filled, 100)
	eqUint(t, "first fill collateral", paid, 33)
	testing.SetRealm(testing.NewUserRealm(bob()))
	filled, paid = FillOrder(cross(cur), hash, 200, bob())
	eqUint(t, "last fill shares", filled, 200)
	eqUint(t, "last fill collateral", paid, 67)
	eqUint(t, "escrow", GetOrder(hash).EscrowCollateral, 0)
}

// TestCancelReturnsTheEscrow covers a cancel after a partial fill: the rest of
// the escrow comes back and the proceeds stay claimable.
func TestCancelReturnsTheEscrow(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders cancel market", 0)
	mintShares(cur, t, marketId, 100, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(40)
	hash := MakeOrder(cross(cur), marketId, true, true, 100, 40, nowUnix()+3600,
		true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	FillOrder(cross(cur), hash, 40, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	before := coinOf(alice())
	testing.SetOriginSend(chain.NewCoins())
	refundedShares, refundedColl := CancelOrder(cross(cur), hash, alice())
	eqUint(t, "refunded shares", refundedShares, 0)
	eqUint(t, "refunded collateral", refundedColl, 24)
	if coinOf(alice())-before != 24 {
		t.Fatalf("maker received %d", coinOf(alice())-before)
	}
	if IsOrderActive(hash) {
		t.Fatal("a cancelled order is still active")
	}
	// The shares bought before the cancel are still claimable.
	testing.SetOriginSend(chain.NewCoins())
	claimed, _ := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "claimed shares", claimed, 40)

	// A second cancel and claim return nothing.
	mustAbort(t, "fill a cancelled order", func() {
		testing.SetRealm(testing.NewUserRealm(bob()))
		FillOrder(cross(cur), hash, 10, bob())
	})
	testing.SetOriginSend(chain.NewCoins())
	secondShares, secondColl := ClaimProceeds(cross(cur), hash, alice())
	if !secondShares.IsZero() || !secondColl.IsZero() {
		t.Fatal("a second claim paid")
	}
}

// TestGuards covers the entry point guards: a taker that cannot pay, an order
// that is not found, and a market that is not registered.
func TestGuards(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders guard market", 0)
	mintShares(cur, t, marketId, 100, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, 50, 25, nowUnix()+3600,
		true, alice())

	// A buyer that sends no collateral cannot fill a sell order.
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	mustAbort(t, "fill without collateral", func() {
		FillOrder(cross(cur), hash, 10, bob())
	})

	// A missing order and a missing market abort as well.
	mustAbort(t, "missing order", func() {
		FillOrder(cross(cur), "missing", 1, bob())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	unregistered, _ := pamm.CreateMarket(cross(cur), "Orders unregistered", alice(), Denom,
		nowUnix()+86400, false)
	fundLayer(10)
	mustAbort(t, "unregistered market", func() {
		MakeOrder(cross(cur), unregistered, true, true, 10, 5,
			nowUnix()+3600, true, alice())
	})
}

// TestScriptCannotPayAnOrder proves that a MsgRun script cannot fund a buy
// order. OriginSend reports the script's coins, but they stay with its caller,
// so the order would escrow collateral that belongs to another maker.
func TestScriptCannotPayAnOrder(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders script market", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(40)
	MakeOrder(cross(cur), marketId, true, true, 100, 40, nowUnix()+3600,
		true, alice())

	dave := address("g1dave00000000000000000000000000000000000")
	testing.SetRealm(runtime.NewRealm(dave, "gno.land/e/"+dave.String()+"/run"))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 40)))
	mustAbortWith(t, "buy order from a script", "direct user call", func() {
		MakeOrder(cross(cur), marketId, true, true, 100, 40, nowUnix()+3600,
			true, dave)
	})
	testing.SetOriginSend(chain.NewCoins())
	if got := GetUserOrderCount(dave); got != 0 {
		t.Fatalf("the script placed %d orders", got)
	}
}

// TestOrderViews covers the discovery views of the order layer.
func TestOrderViews(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders views market", 0)
	mintShares(cur, t, marketId, 100, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	// Two sell orders at different prices and one buy order.
	hashAsk1 := MakeOrder(cross(cur), marketId, true, false, 10, 4,
		nowUnix()+3600, true, alice())
	hashAsk2 := MakeOrder(cross(cur), marketId, true, false, 10, 6,
		nowUnix()+3600, true, alice())
	fundLayer(3)
	hashBid := MakeOrder(cross(cur), marketId, true, true, 10, 3,
		nowUnix()+3600, true, alice())

	if GetMarketOrderCount(marketId) != 3 {
		t.Fatalf("market order count: %d", GetMarketOrderCount(marketId))
	}
	if GetUserOrderCount(alice()) != 3 {
		t.Fatalf("user order count: %d", GetUserOrderCount(alice()))
	}
	hashes := GetMarketOrderHashes(marketId, 0, 10)
	if len(hashes) != 3 || hashes[0] != hashAsk1 || hashes[1] != hashAsk2 || hashes[2] != hashBid {
		t.Fatalf("market hashes: %d", len(hashes))
	}
	if len(GetUserOrderHashes(alice(), 1, 1)) != 1 {
		t.Fatal("user page is wrong")
	}
	if len(GetActiveOrders(marketId, true, false, 10)) != 2 {
		t.Fatal("active sell orders are wrong")
	}

	// The book aggregates by price: asks cheap first, bids high first.
	bids, asks := GetOrderbook(marketId, true, 10)
	if len(asks) != 2 || asks[0].PriceBps != 4000 || asks[1].PriceBps != 6000 {
		t.Fatalf("ask levels: %d", len(asks))
	}
	if len(bids) != 1 || bids[0].PriceBps != 3000 {
		t.Fatalf("bid levels: %d", len(bids))
	}
	eqUint(t, "ask depth", asks[0].Shares, 10)
	eqUint(t, "bid depth", bids[0].Collateral, 3)

	// A second order at the same price joins the level.
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	MakeOrder(cross(cur), marketId, true, false, 20, 8, nowUnix()+3600,
		true, alice())
	_, asks = GetOrderbook(marketId, true, 10)
	if len(asks) != 2 {
		t.Fatalf("ask levels after the join: %d", len(asks))
	}
	eqUint(t, "joined depth", asks[0].Shares, 30)
	if asks[0].Count != 2 {
		t.Fatalf("joined count: %d", asks[0].Count)
	}
	if out := Render(""); out == "" {
		t.Fatal("empty render")
	}
	if out := Render(marketId); out == "" {
		t.Fatal("empty market render")
	}
}

// TestSwapShares covers the share to share swap through the AMM.
func TestSwapShares(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders swap market", 500_000)
	mintShares(cur, t, marketId, 1_000, bob())
	noId := pamm.GetMarket(marketId).NoId

	testing.SetRealm(testing.NewUserRealm(bob()))
	before := shares.BalanceOf(bob(), noId)
	out := SwapShares(cross(cur), marketId, true, 1_000, 0, bob())
	if out.IsZero() {
		t.Fatal("the swap returned nothing")
	}
	if !math.Sub(shares.BalanceOf(bob(), noId), before).Eq(out) {
		t.Fatalf("bob no: %s", shares.BalanceOf(bob(), noId).String())
	}
	eqUint(t, "bob yes left", shares.BalanceOf(bob(), marketId), 0)
}

// TestSwapSharesTakesWalletAmounts covers the int64 amounts of SwapShares: a
// negative amount or minimum aborts before a share moves, and the largest
// minimum reaches the AMM whole.
func TestSwapSharesTakesWalletAmounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders wallet swap market", 500_000)
	mintShares(cur, t, marketId, 1_000, bob())

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "negative amount", "VALIDATION amount is negative", func() {
		SwapShares(cross(cur), marketId, true, -1_000, 0, bob())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "negative minimum", "VALIDATION minOut is negative", func() {
		SwapShares(cross(cur), marketId, true, 1_000, -1, bob())
	})
	eqUint(t, "bob yes kept", shares.BalanceOf(bob(), marketId), 1_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "largest minimum", "output below minimum", func() {
		SwapShares(cross(cur), marketId, true, 1_000, 1<<63-1, bob())
	})
}

// TestFillOrdersThenSwap covers the combined entry: the book fills first at the
// better price and the rest goes to the AMM.
func TestFillOrdersThenSwap(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders fill then swap", 500_000)
	mintShares(cur, t, marketId, 100, alice())

	// A sell order well below the pool price of the seeded pool.
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, 100, 20,
		nowUnix()+3600, true, alice())

	// The buyer spends enough collateral for the book leg and the AMM leg.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(100)
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, true, 100,
		0, 0, 0, bob(), nowUnix()+60)
	if fromBook.IsZero() {
		t.Fatal("the book did not fill")
	}
	// The AMM leg credits the market realm and spends the credit on the buy.
	if free := pamm.FreeReserve(Denom); free != 0 {
		t.Fatalf("the market realm holds %d of free reserve", free)
	}
	eqUint(t, "book shares", fromBook, 100)
	if total.Lte(fromBook) {
		t.Fatalf("the remainder did not reach the AMM: %s", total.String())
	}
	if !shares.BalanceOf(bob(), marketId).Eq(total) {
		t.Fatal("the buyer did not receive every share")
	}
	// The maker collects the collateral of the book leg.
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	_, claimed := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "maker collateral", claimed, 20)
}
