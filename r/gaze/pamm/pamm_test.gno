package pamm

import (
	"chain"
	"chain/banker"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// resetRealm clears the market registry so that each test starts from an empty
// market set. The test VM keeps realm storage between test functions but resets
// bank balances, so market state is cleared and every test funds its own coins.
func resetRealm() {
	reserves = avl.NewTree()
	markets = avl.NewTree()
	marketIndex = avl.NewTree()
	marketCount = 0
	resolverFees = avl.NewTree()
	userMarkets = avl.NewTree()
	marketFees = avl.NewTree()
	feeConfigs = avl.NewTree()
	defaultFeeCfg = feehook.Config{}
}

// testAddrOf returns the realm address used by the test VM for a package path.
func pammAddr() address {
	return testing.NewCodeRealm("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm").Address()
}

func alice() address {
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
}

// fund sets up a MsgCall from the current user that sends amount: the realm
// holds the coins, as the chain credits them before execution, and OriginSend
// reports them. The next call that mints spends them, and it must mint exactly
// amount.
//
// runtime.AssertOriginCall counts named call frames, so a paid entry point
// must be called straight from the test function. Test helpers that make such
// a call are function values: a closure of this realm adds no frame.
var fund = func(cur realm, t *testing.T, amount int64) {
	t.Helper()
	coins := chain.NewCoins(chain.NewCoin("ugnot", amount))
	testing.IssueCoins(pammAddr(), coins)
	testing.SetOriginSend(coins)
}

func noFunds() {
	testing.SetOriginSend(chain.NewCoins())
}

// mustFatal asserts that a call aborts. Panics that cross a realm boundary are
// transaction fatal and cannot be caught by defer/recover, so the test builtin
// revive is used to observe the abort.
func mustFatal(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

func TestCreateAndSplit(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, noId := CreateMarket(cross(cur), "Will it rain", alice(), "ugnot", closeAt, true)
	if marketId == "" || noId == "" {
		t.Fatal("empty ids")
	}
	if MarketCount() != 1 {
		t.Fatalf("market count: %d", MarketCount())
	}
	if GetNoId(marketId) != noId {
		t.Fatal("no id derivation mismatch")
	}

	fund(cur, t, 500_000)
	Split(cross(cur), marketId, 500_000, alice())
	if shares.BalanceOf(alice(), marketId).String() != "500000" {
		t.Fatalf("yes balance: %s", shares.BalanceOf(alice(), marketId).String())
	}
	if shares.BalanceOf(alice(), noId).String() != "500000" {
		t.Fatalf("no balance: %s", shares.BalanceOf(alice(), noId).String())
	}
	m := GetMarket(marketId)
	if m.CollateralLocked.String() != "500000" {
		t.Fatalf("locked: %s", m.CollateralLocked.String())
	}
}

func TestSplitRequiresCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Backed market", alice(), "ugnot", closeAt, false)
	noFunds()
	mustFatal(t, "split without coins", func() {
		Split(cross(cur), marketId, 1000, alice())
	})
}

func TestMergeReturnsCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, noId := CreateMarket(cross(cur), "Merge market", alice(), "ugnot", closeAt, false)
	fund(cur, t, 400_000)
	Split(cross(cur), marketId, 400_000, alice())

	before := realmBalance()
	Merge(cross(cur), marketId, 400_000, alice())
	after := realmBalance()
	if before-after != 400_000 {
		t.Fatalf("collateral out: %d", before-after)
	}
	if !shares.BalanceOf(alice(), marketId).IsZero() {
		t.Fatal("yes balance not burned")
	}
	if !shares.BalanceOf(alice(), noId).IsZero() {
		t.Fatal("no balance not burned")
	}
	if !GetMarket(marketId).CollateralLocked.IsZero() {
		t.Fatal("locked not released")
	}
}

// TestMergeTakesWalletAmounts covers the int64 amount of Merge: a negative
// amount aborts before anything moves, and the largest amount merges the whole
// pair.
func TestMergeTakesWalletAmounts(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, noId := CreateMarket(cross(cur), "Wallet merge market", alice(), "ugnot", nowUnix()+3600, false)
	fund(cur, t, 50_000)
	Split(cross(cur), marketId, 50_000, alice())

	before := realmBalance()
	mustAbortWith(t, "negative amount", "VALIDATION sharesIn is negative", func() {
		Merge(cross(cur), marketId, -1, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	merged, out := Merge(cross(cur), marketId, 1<<63-1, alice())
	if merged.String() != "50000" || out.String() != "50000" || before-realmBalance() != 50_000 {
		t.Fatalf("merged %s and paid %s", merged.String(), out.String())
	}
	if !shares.BalanceOf(alice(), marketId).IsZero() || !shares.BalanceOf(alice(), noId).IsZero() {
		t.Fatal("the pair was not burned")
	}
}

func TestResolveAndClaimWithFee(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 5
	marketId, noId := CreateMarket(cross(cur), "Claim market", alice(), "ugnot", closeAt, false)
	SetResolverFeeBps(cross(cur), 250)

	fund(cur, t, 300_000)
	Split(cross(cur), marketId, 300_000, alice())

	// Move past the close time: five seconds per block.
	testing.SkipHeights(2)
	Resolve(cross(cur), marketId, true)

	before := realmBalance()
	claimed, payout := Claim(cross(cur), marketId, alice())
	if claimed.String() != "300000" {
		t.Fatalf("claimed shares: %s", claimed.String())
	}
	// 2.5 percent resolver fee.
	if payout.String() != "292500" {
		t.Fatalf("payout: %s", payout.String())
	}
	after := realmBalance()
	// The realm pays the winning shares in full: 292500 to the claimer and the
	// 250 bps resolver fee to the resolver, who is also alice here.
	if before-after != 300_000 {
		t.Fatalf("realm paid %d", before-after)
	}
	// Losing shares stay with the holder, as in PAMM.sol, and are worth nothing.
	if shares.BalanceOf(alice(), noId).String() != "300000" {
		t.Fatalf("losing shares: %s", shares.BalanceOf(alice(), noId).String())
	}
}

// TestClaimAmountTakesWalletAmounts covers the int64 amount of ClaimAmount: a
// negative or zero amount and an amount above the winning balance abort before
// anything moves, and a valid amount redeems exactly that many shares.
func TestClaimAmountTakesWalletAmounts(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Wallet claim market", alice(), "ugnot", nowUnix()+5, false)
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, 100_000, alice())
	testing.SkipHeights(2)
	Resolve(cross(cur), marketId, true)

	mustAbortWith(t, "negative amount", "VALIDATION amount is negative", func() {
		ClaimAmount(cross(cur), marketId, -1, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "zero amount", "VALIDATION amount is zero", func() {
		ClaimAmount(cross(cur), marketId, 0, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "amount above the balance", "insufficient winning shares", func() {
		ClaimAmount(cross(cur), marketId, 100_001, alice())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	before := realmBalance()
	claimed, payout := ClaimAmount(cross(cur), marketId, 40_000, alice())
	if claimed.String() != "40000" || payout.String() != "40000" || before-realmBalance() != 40_000 {
		t.Fatalf("claimed %s and paid %s", claimed.String(), payout.String())
	}
	if shares.BalanceOf(alice(), marketId).String() != "60000" {
		t.Fatalf("winning shares left: %s", shares.BalanceOf(alice(), marketId).String())
	}
}

func TestClaimRejectsLoser(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 5
	marketId, _ := CreateMarket(cross(cur), "Loser market", alice(), "ugnot", closeAt, false)
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, 100_000, bob())
	testing.SkipHeights(2)
	Resolve(cross(cur), marketId, true)

	testing.SetRealm(testing.NewUserRealm(alice()))
	// Alice holds nothing at all.
	mustFatal(t, "claim without shares", func() {
		Claim(cross(cur), marketId, alice())
	})
}

func TestTradingStopsAfterClose(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 5
	marketId, _ := CreateMarket(cross(cur), "Closing market", alice(), "ugnot", closeAt, true)
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, 100_000, alice())
	testing.SkipHeights(2)
	if TradingOpen(marketId) {
		t.Fatal("trading should be closed")
	}
	mustFatal(t, "split after close", func() {
		Split(cross(cur), marketId, 100_000, alice())
	})
}

func TestResolverFeeCeiling(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustFatal(t, "fee above ceiling", func() {
		SetResolverFeeBps(cross(cur), 1001)
	})
	SetResolverFeeBps(cross(cur), 1000)
	if ResolverFeeBps(alice()) != 1000 {
		t.Fatalf("fee: %d", ResolverFeeBps(alice()))
	}
}

// A MsgCall passes an address argument as a string that nothing checks, so a
// market must refuse a resolver that is not a canonical address. The upper case
// spelling of an address passes address.IsValid, but no call comes from it, so
// nobody could close or resolve the market.
func TestCreateMarketRefusesInvalidResolver(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	for _, resolver := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustAbortWith(t, "resolver "+resolver.String(), "invalid resolver", func() {
			CreateMarket(cross(cur), "Invalid resolver", resolver, CollateralUgnot, closeAt, false)
		})
	}
	if MarketCount() != 0 {
		t.Fatalf("market count: %d", MarketCount())
	}
	CreateMarket(cross(cur), "Invalid resolver", alice(), CollateralUgnot, closeAt, false)
}

func TestSplitAndAddLiquidity(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Liquidity market", alice(), "ugnot", closeAt, false)
	fund(cur, t, 1_000_000)
	sharesOut, liquidity := SplitAndAddLiquidity(cross(cur), marketId, 1_000_000, "30", 0, 0, 0, alice(), 0)
	if sharesOut.String() != "1000000" {
		t.Fatalf("shares: %s", sharesOut.String())
	}
	if liquidity.IsZero() {
		t.Fatal("no liquidity minted")
	}
	id0, _, _, poolId := PoolKey(marketId, "30")
	_ = id0
	if ammPoolSupply(poolId).IsZero() {
		t.Fatal("pool supply is zero")
	}
	if shares.BalanceOf(ammAddrForTest(), id0).IsZero() {
		t.Fatal("pool holds no inventory")
	}
}

// realmBalance reads the collateral the realm holds.
func realmBalance() int64 {
	return banker.NewReadonlyBanker().GetCoin(pammAddr(), "ugnot")
}

func ammPoolSupply(poolId string) *uint256.Uint {
	return amm.LpSupply(poolId)
}

func ammAddrForTest() address {
	return testing.NewCodeRealm("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm").Address()
}
