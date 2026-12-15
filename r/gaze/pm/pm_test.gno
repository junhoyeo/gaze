package pm

import (
	"chain"
	"chain/banker"
	"strings"
	"testing"

	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func resetRealm() {
	markets = avl.NewTree()
	marketIndex = avl.NewTree()
	marketCount = 0
	resolverFees = avl.NewTree()
	userMarkets = avl.NewTree()
}

func pmAddr() address {
	return testing.NewCodeRealm("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm").Address()
}

func alice() address {
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
}

func fund(amount int64) {
	coins := chain.NewCoins(chain.NewCoin("ugnot", amount))
	testing.IssueCoins(pmAddr(), coins)
	testing.SetOriginSend(coins)
}

func realmBalance() int64 {
	return banker.NewReadonlyBanker().GetCoin(pmAddr(), "ugnot")
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

func TestParimutuelSplitPot(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, noId := CreateMarket(cross(cur), "Split pot market", alice(), closeAt, true)

	fund(200_000)
	BuyYes(cross(cur), marketId, 200_000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(100_000)
	BuyNo(cross(cur), marketId, 100_000, bob())

	if GetMarket(marketId).Pot.String() != "300000" {
		t.Fatalf("pot: %s", GetMarket(marketId).Pot.String())
	}
	if shares.TotalSupply(marketId).String() != "200000" {
		t.Fatalf("yes supply: %s", shares.TotalSupply(marketId).String())
	}
	if noId != GetNoId(marketId) {
		t.Fatal("no id mismatch")
	}

	testing.SkipHeights(800)
	testing.SetRealm(testing.NewUserRealm(alice()))
	Resolve(cross(cur), marketId, true)
	if GetMarket(marketId).PayoutPerShare.String() != "1500000000000000000" {
		t.Fatalf("payout per share: %s", GetMarket(marketId).PayoutPerShare.String())
	}

	before := realmBalance()
	claimed, payout := Claim(cross(cur), marketId, alice())
	after := realmBalance()
	if claimed.String() != "200000" {
		t.Fatalf("claimed: %s", claimed.String())
	}
	if payout.String() != "300000" {
		t.Fatalf("payout: %s", payout.String())
	}
	if before-after != 300_000 {
		t.Fatalf("realm paid %d", before-after)
	}
}

func TestResolverFeeTakenFromPot(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Fee market", alice(), closeAt, false)
	SetResolverFeeBps(cross(cur), 300)

	fund(300_000)
	BuyYes(cross(cur), marketId, 300_000, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(100_000)
	BuyNo(cross(cur), marketId, 100_000, alice())

	testing.SkipHeights(800)
	testing.SetRealm(testing.NewUserRealm(alice()))
	before := realmBalance()
	Resolve(cross(cur), marketId, true)
	// 3 percent of 400000 is 12000 to the resolver.
	if before-realmBalance() != 12_000 {
		t.Fatalf("fee paid: %d", before-realmBalance())
	}
	if GetMarket(marketId).Pot.String() != "388000" {
		t.Fatalf("pot after fee: %s", GetMarket(marketId).Pot.String())
	}
	// The winning YES side holds 300000 of the 388000 pot.
	info := Info(marketId)
	if info.PayoutPerShare.String() != "1293333333333333333" {
		t.Fatalf("payout per share: %s", info.PayoutPerShare.String())
	}
}

func TestRefundModeWhenOneSideEmpty(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Refund market", alice(), closeAt, false)
	fund(100_000)
	BuyYes(cross(cur), marketId, 100_000, alice())

	testing.SkipHeights(800)
	Resolve(cross(cur), marketId, true)
	if !GetMarket(marketId).PayoutPerShare.IsZero() {
		t.Fatal("payout per share should be zero in refund mode")
	}
	before := realmBalance()
	_, payout := Claim(cross(cur), marketId, alice())
	if payout.String() != "100000" {
		t.Fatalf("refund: %s", payout.String())
	}
	if before-realmBalance() != 100_000 {
		t.Fatalf("realm paid %d", before-realmBalance())
	}
}

func TestSellReturnsParCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Sell market", alice(), closeAt, false)
	fund(100_000)
	BuyYes(cross(cur), marketId, 100_000, alice())
	before := realmBalance()
	SellYes(cross(cur), marketId, 40_000, alice())
	if before-realmBalance() != 40_000 {
		t.Fatalf("sale payout: %d", before-realmBalance())
	}
	if GetMarket(marketId).Pot.String() != "60000" {
		t.Fatalf("pot: %s", GetMarket(marketId).Pot.String())
	}
	if shares.BalanceOf(alice(), marketId).String() != "60000" {
		t.Fatalf("balance: %s", shares.BalanceOf(alice(), marketId).String())
	}
}

func TestWalletSellsNoForAnotherRecipient(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	id, noId := CreateMarket(cross(cur), "Wallet NO sale", alice(), nowUnix()+3600, false)
	fund(200)
	BuyNo(cross(cur), id, 200, alice())
	mustAbort(t, "negative sale", func() { SellNo(cross(cur), id, -1, bob()) })
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "invalid recipient", func() { SellNo(cross(cur), id, 5, address("")) })
	testing.SetRealm(testing.NewUserRealm(alice()))
	bank := banker.NewReadonlyBanker()
	before := bank.GetCoin(bob(), "ugnot")
	SellNo(cross(cur), id, 75, bob())
	if bank.GetCoin(bob(), "ugnot")-before != 75 || GetMarket(id).Pot.String() != "125" ||
		shares.BalanceOf(alice(), noId).String() != "125" {
		t.Fatal("the NO sale must burn the caller's shares and pay the named recipient at par")
	}
}

func TestEarlyCloseOnlyByResolver(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Early close market", alice(), closeAt, true)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "close by stranger", func() {
		CloseMarket(cross(cur), marketId)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	CloseMarket(cross(cur), marketId)
	if TradingOpen(marketId) {
		t.Fatal("trading should be closed")
	}
	if GetMarket(marketId).Close >= closeAt {
		t.Fatal("close time not shortened")
	}
	// Resolution is immediately allowed once the close time has been pulled in,
	// which matches the PAMM and PM close semantics.
	Resolve(cross(cur), marketId, true)
	if !GetMarket(marketId).Resolved {
		t.Fatal("market should be resolved")
	}
}

func TestCannotCloseWhenDisallowed(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "No early close", alice(), closeAt, false)
	mustAbort(t, "close disallowed", func() {
		CloseMarket(cross(cur), marketId)
	})
}

func TestFeeCeilingAndErrors(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "fee above ceiling", func() {
		SetResolverFeeBps(cross(cur), 1001)
	})
	if marketId := ""; marketId != "" {
		t.Fatal("unreachable")
	}
}

func TestBuyAfterResolveRejected(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Closed buy market", alice(), closeAt, false)
	fund(10_000)
	BuyYes(cross(cur), marketId, 10_000, alice())
	testing.SkipHeights(800)
	Resolve(cross(cur), marketId, false)
	mustAbort(t, "buy after resolve", func() {
		fund(10_000)
		BuyNo(cross(cur), marketId, 10_000, alice())
	})
}

func TestLosingSideCannotClaim(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Loser claim market", alice(), closeAt, false)
	fund(50_000)
	BuyYes(cross(cur), marketId, 50_000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(50_000)
	BuyNo(cross(cur), marketId, 50_000, bob())

	testing.SkipHeights(800)
	testing.SetRealm(testing.NewUserRealm(alice()))
	Resolve(cross(cur), marketId, true)
	// Bob holds only the losing side and the market paid a real price, so there
	// is no refund fallback for him.
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "loser claim", func() {
		Claim(cross(cur), marketId, bob())
	})
}

func TestImpliedOdds(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Odds market", alice(), closeAt, false)
	fund(100_000)
	BuyYes(cross(cur), marketId, 100_000, alice())
	fund(200_000)
	BuyNo(cross(cur), marketId, 200_000, alice())
	// The gross YES pool weighting follows YES contributions: 100000 / 300000.
	if ImpliedYesOdds(marketId) != 3333 {
		t.Fatalf("odds: %d", ImpliedYesOdds(marketId))
	}
	if !uint256.Zero().IsZero() {
		t.Fatal("unreachable")
	}
}

func TestImpliedYesWeightingNinetyTen(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Ninety ten gross weighting", alice(), nowUnix()+3600, false)
	if ImpliedYesOdds(marketId) != 5000 {
		t.Fatal("empty market must use the neutral convention")
	}
	fund(900)
	BuyYes(cross(cur), marketId, 900, alice())
	if ImpliedYesOdds(marketId) != 10000 {
		t.Fatal("YES-only pool must report all YES weight")
	}
	fund(100)
	BuyNo(cross(cur), marketId, 100, alice())
	if ImpliedYesOdds(marketId) != 9000 {
		t.Fatalf("900 YES and 100 NO must report 90%% YES: %d", ImpliedYesOdds(marketId))
	}
}

// A MsgCall passes an address argument as a string that nothing checks, so a
// market must refuse a resolver that is not a canonical address. The share id
// collision with pamm needed the resolver "ugnot". The upper case spelling of
// an address passes address.IsValid, but no call comes from it, so nobody could
// resolve the market.
func TestCreateMarketRefusesInvalidResolver(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	for _, resolver := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustAbortWith(t, "resolver "+resolver.String(), "invalid resolver", func() {
			CreateMarket(cross(cur), "Invalid resolver", resolver, closeAt, false)
		})
	}
	if MarketCount() != 0 {
		t.Fatalf("market count: %d", MarketCount())
	}
	CreateMarket(cross(cur), "Invalid resolver", alice(), closeAt, false)
}

// pm hashes each field of a market id with its length (ledger.DeriveId), so
// two field lists that read the same back to back still give different ids.
// pm opens a market only for a canonical resolver, and every canonical address
// has the same length, so no two markets that pm opens read the same back to
// back. The test therefore opens one market and derives, with GetMarketId, the
// ids of the two field lists that move the boundary between its description
// and its resolver by one character. Without the length prefix all three would
// hash the same string.
func TestMarketIdKeepsTheFieldBoundary(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	desc := "Loan repaid by "
	yes, no := CreateMarket(cross(cur), desc, alice(), nowUnix()+3600, false)
	a := alice().String()
	for _, moved := range []string{
		GetMarketId(alice(), desc+a[:1], address(a[1:])),
		GetMarketId(alice(), desc[:len(desc)-1], address(desc[len(desc)-1:]+a)),
	} {
		if moved == yes || moved == no {
			t.Fatalf("a moved field boundary gives the id %s of the market", moved)
		}
	}
}
