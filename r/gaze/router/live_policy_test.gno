package router

import (
	"chain/banker"
	"strconv"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func checkLiveConservation(t *testing.T, input *uint256.Uint, r liveBuyRoute) {
	t.Helper()
	used := math.Add(math.Add(r.bookUsed, r.vaultUsed), math.Add(r.ammUsed, r.mintUsed))
	if !math.Add(used, r.refund).Eq(input) {
		t.Fatal("book + vault + AMM + mint + refund must equal the input")
	}
	if !r.ammUsed.IsZero() && !r.mintUsed.IsZero() {
		t.Fatal("AMM consumes the remainder, so mint cannot also consume a remainder")
	}
}

func TestLivePolicyNoMintWholeRefund(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live no mint whole refund", 0)
	q := quoteLiveBuy(id, true, math.I64(1000), 9999, bob(), bob(), false)
	checkLiveConservation(t, math.I64(1000), q)
	if q.refund.String() != "1000" || !q.total().IsZero() || !q.mintShares.IsZero() {
		t.Fatal("ordinary trade quote must never count mint shares")
	}
	before := banker.NewReadonlyBanker().GetCoin(bob(), Denom)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1000)
	got, _, _, source := BuyWithPolicy(cross(cur), id, true, 1000, 0, 9999, bob(), false, nowUnix()+60)
	if !got.IsZero() || source != "refund" {
		t.Fatal("disabled mint must refund an unrouteable input")
	}
	if banker.NewReadonlyBanker().GetCoin(bob(), Denom)-before != 1000 || routerBalance() != 0 {
		t.Fatal("refund must return the entire envelope to the payer")
	}
	if vaultHasDeposits(id) || !shares.BalanceOf(bob(), id).IsZero() {
		t.Fatal("ordinary trade unexpectedly created outcome exposure")
	}
}

func TestLivePolicyBookAndRefund(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live partial book and refund", 0)
	placeAsk(cur, t, id, alice(), 1000, 4000)
	q := quoteLiveBuy(id, true, math.I64(1000), 5000, bob(), bob(), false)
	checkLiveConservation(t, math.I64(1000), q)
	if q.bookShares.String() != "1000" || q.bookUsed.String() != "400" || q.refund.String() != "600" {
		t.Fatal("quote must preserve the partial fill and refund")
	}
	before := banker.NewReadonlyBanker().GetCoin(bob(), Denom)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1000)
	got, book, levels, _ := BuyWithPolicy(cross(cur), id, true, 1000, 1000, 5000, bob(), false, nowUnix()+60)
	if !got.Eq(q.total()) || !book.Eq(q.bookShares) || levels != 1 {
		t.Fatal("policy quote and executed book fill differ")
	}
	if banker.NewReadonlyBanker().GetCoin(bob(), Denom)-before != 600 || vaultHasDeposits(id) {
		t.Fatal("remainder must refund without an opposite vault position")
	}
	if !shares.BalanceOf(bob(), id).Eq(got) || routerBalance() != 0 {
		t.Fatal("partial fill did not reconcile")
	}
}

func TestLivePolicyExplicitFallback(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live explicit fallback", 0)
	q := quoteLiveBuy(id, true, math.I64(1000), 9999, bob(), bob(), true)
	checkLiveConservation(t, math.I64(1000), q)
	if q.mintShares.String() != "1000" || q.previousUnlockAt != 0 {
		t.Fatal("explicit fallback quote must identify opposite ownership")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1000)
	got, _, _, source := BuyWithPolicy(cross(cur), id, true, 1000, 1000, 9999, bob(), true, nowUnix()+60)
	_, vaultNo, _ := PositionOf(id, bob())
	if !got.Eq(q.total()) || source != "mint" || vaultNo.String() != "1000" {
		t.Fatal("mint receipt must match wallet and vault ownership")
	}
	if !shares.BalanceOf(bob(), pamm.GetNoId(id)).IsZero() || WithdrawCooldownRemaining(id, bob()) != WithdrawCooldown {
		t.Fatal("opposite inventory must be in the recipient vault with cooldown")
	}
}

func TestLivePolicyBookVaultAMM(cur realm, t *testing.T) {
	resetRealm()
	id := pricedMarket(cur, t, "Live three venues")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1000)
	MintAndVault(cross(cur), id, 1000, false, alice())
	placeAsk(cur, t, id, alice(), 100, 4000)
	q := quoteLiveBuy(id, true, math.I64(1100), 5000, bob(), bob(), true)
	checkLiveConservation(t, math.I64(1100), q)
	if q.bookShares.String() != "100" || q.vaultShares.String() != "999" || q.ammShares.IsZero() || !q.mintShares.IsZero() {
		t.Fatal("expected book, qualified vault, then AMM without mint")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1100)
	got, book, _, source := BuyWithPolicy(cross(cur), id, true, 1100, math.ToInt64(q.total()), 5000, bob(), true, nowUnix()+60)
	if !got.Eq(q.total()) || !book.Eq(q.bookShares) || source != "mult" {
		t.Fatal("three-venue quote and execution differ")
	}
	if HasNoDeposit(id, bob()) || !shares.BalanceOf(bob(), id).Eq(got) {
		t.Fatal("usable AMM must consume the remainder without creating a buyer vault")
	}
	if !invariantOk(id) {
		t.Fatal("route broke vault accounting")
	}
}

func TestLivePolicyDeadlineAndMinimum(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live explicit guards", 0)
	for _, deadline := range []int64{0, nowUnix() - 1} {
		mustAbort(t, "quote expiry", func() {
			quoteLiveInRealm(cross(cur), id, true, 1000, bob(), bob(), false, deadline)
		})
		testing.SetRealm(testing.NewUserRealm(bob()))
		fundRouter(1000)
		mustAbort(t, "execution expiry", func() {
			BuyWithPolicy(cross(cur), id, true, 1000, 0, 9999, bob(), false, deadline)
		})
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1000)
	mustAbort(t, "minimum output protects even a full refund", func() {
		BuyWithPolicy(cross(cur), id, true, 1000, 1, 9999, bob(), false, nowUnix()+60)
	})
}

func TestLivePolicyRecipientCooldownConsent(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live recipient vault consent", 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1000)
	MintAndVaultWithDeadline(cross(cur), id, 1000, true, bob(), nowUnix()+60)
	mustAbort(t, "third party cannot extend an existing recipient cooldown", func() {
		quoteLiveInRealm(cross(cur), id, false, 100, carol(), bob(), true, nowUnix()+60)
	})
	q := QuoteBuyWithPolicyJSON(id, false, 100, 9999, carol(), bob(), false, nowUnix()+60)
	if !strings.Contains(q, "\"refundRaw\":\"100\"") {
		t.Fatal("no-mint quote must remain usable without changing recipient cooldown")
	}
}

func TestLivePolicyExplicitMintCooldownPreview(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live cooldown preview", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(1000)
	MintAndVaultWithDeadline(cross(cur), id, 1000, true, bob(), nowUnix()+60)
	previous := liveUnlockAt(id, bob())
	testing.SkipHeights(10)
	q := QuoteMintAndVaultJSON(id, 500, false, bob(), bob(), nowUnix()+60)
	if !strings.Contains(q, "\"previousUnlockAt\":\""+strconv.FormatInt(previous, 10)+"\"") ||
		!strings.Contains(q, "\"extendsCooldown\":true") || !strings.Contains(q, "\"oppositeVaultSharesRaw\":\"500\"") {
		t.Fatal("preview must disclose the existing cooldown extension and opposite inventory")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(500)
	kept, deposited := MintAndVaultWithDeadline(cross(cur), id, 500, false, bob(), nowUnix()+60)
	if kept.String() != "500" || !kept.Eq(deposited) || liveUnlockAt(id, bob()) != previous+50 {
		t.Fatal("explicit mint-and-vault did not match cooldown preview")
	}
}

// This test prints machine-readable evidence alongside -print-events. The
// independent receipt checker verifies emitted allocations and both reloaded
// outcome balances, rather than trusting the earlier preview as execution.
func TestLivePolicyWalletRoundTripEvidence(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live local wallet round trip", 1_000_000)
	deadline := nowUnix() + 300
	println("LIVE_BUY_QUOTE=" + QuoteBuyWithPolicyJSON(id, true, 10000, 9999, bob(), bob(), false, deadline))
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10000)
	bought, _, _, _ := BuyWithPolicy(cross(cur), id, true, 10000, 0, 9999, bob(), false, deadline)
	println("LIVE_POSITION_BEFORE_SELL=" + FrontendPositionJSON(id, bob()))
	input := math.ToInt64(math.Div(bought, math.I64(2)))
	println("LIVE_SELL_QUOTE=" + QuoteSellWithPolicyJSON(id, true, input, 0, bob(), bob(), deadline))
	expected := QuoteSell(id, true, math.I64(input))
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _, _, _ := SellWithSweep(cross(cur), id, true, input, math.ToInt64(expected), 0, bob(), deadline)
	if !out.Eq(expected) || !shares.BalanceOf(bob(), id).Gt(zero()) {
		t.Fatal("partial sale must return quoted collateral and preserve a remaining position")
	}
	println("LIVE_POSITION_AFTER_SELL=" + FrontendPositionJSON(id, bob()))
	println("LIVE_MARKET=" + FrontendMarketJSON(id))
	println("LIVE_VERSION=" + FrontendVersionJSON())
}

func TestLiveMarketSpotRequiresLiquidity(cur realm, t *testing.T) {
	resetRealm()
	empty := bootstrap(cur, t, "Empty pool", 0)
	if !strings.Contains(FrontendMarketJSON(empty), "\"spotYesBps\":null") {
		t.Fatal("an empty pool has no observed price")
	}
	seeded := bootstrap(cur, t, "Balanced pool", 1000000)
	if !strings.Contains(FrontendMarketJSON(seeded), "\"spotYesBps\":5000") {
		t.Fatal("a funded balanced pool should quote 50 percent")
	}
}

func TestLivePolicyViewsAndJSONEscaping(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live quoted \"description\"\n한국어\x01", 0)
	if liveString("\"\\\n\x01한국어") != "\"\\\"\\\\\\n\\u0001한국어\"" {
		t.Fatal("JSON string encoder must escape control bytes with JSON syntax")
	}
	if !strings.Contains(FrontendMarketJSON(id), "\\u0001") {
		t.Fatal("market descriptions must be escaped as data")
	}
	for _, bad := range []struct{ offset, count int }{{-1, 1}, {0, 0}, {0, 21}} {
		mustAbort(t, "bounded market page", func() { liveMarketsInRealm(cross(cur), bad.offset, bad.count) })
	}
	if !strings.Contains(FrontendMarketsJSON(0, 1), "\"count\":1") {
		t.Fatal("market page must report its actual bounded size")
	}
	p := FrontendPositionJSON(id, bob())
	if !strings.Contains(p, "\"walletYesRaw\":\"0\"") || !strings.Contains(p, "\"bookTruncated\":false") {
		t.Fatal("ordinary zero-balance holders still need a complete portfolio response")
	}
}

// Read methods have no realm boundary of their own. The test-only boundary
// lets revive observe rejected inputs without changing the production ABI.
func quoteLiveInRealm(cur realm, id string, buyYes bool, amount int64, account, recipient address, allowMint bool, deadline int64) string {
	return QuoteBuyWithPolicyJSON(id, buyYes, amount, 9999, account, recipient, allowMint, deadline)
}
func liveMarketsInRealm(cur realm, offset, count int) string {
	return FrontendMarketsJSON(offset, count)
}

func TestLivePolicyClosedMarketJSONFee(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrap(cur, t, "Live closed market fee sentinel", 1_000_000)
	testing.SkipHeights(86400/5 + 1)
	view := FrontendMarketJSON(id)
	if !strings.Contains(view, "\"open\":false") || !strings.Contains(view, "\"feeBps\":null") {
		t.Fatal("closed markets must expose an unavailable fee, not the halt sentinel")
	}
	if liveFeeJSON(10001) != "\"feeBps\":null" || liveFeeJSON(75) != "\"feeBps\":75" {
		t.Fatal("route receipts must distinguish a valid fee from a routing halt")
	}
}
