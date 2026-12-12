package router

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// TestMintClosedNearTheCloseTime covers BOOTSTRAP_WINDOW: inside the last four
// hours before the close, the mint path is closed and the collateral of an
// order that no other venue can fill returns to the payer.
func TestMintClosedNearTheCloseTime(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	// A market that closes in two hours, which is inside the window, and a pool
	// without liquidity, so the mint is the only venue.
	marketId, _ := BootstrapMarket(cross(cur), "Mint window market", alice(), nowUnix()+7200,
		false, "30", uint256.Zero(), alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	before := coinBalanceOf(bob())
	out, source := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	if !out.IsZero() {
		t.Fatalf("a mint served the order inside the window: %s", out.String())
	}
	if source != "refund" {
		t.Fatalf("source: %s", source)
	}
	// The collateral came back to the payer, so the order cost nothing.
	if after := coinBalanceOf(bob()); after-before != 100_000 {
		t.Fatalf("the refund was %d", after-before)
	}
	yes, no, _ := VaultState(marketId)
	if !yes.IsZero() || !no.IsZero() {
		t.Fatal("the vault changed")
	}
}

// TestMintOpenOutsideTheWindow covers the same market one day from its close,
// where the mint path is available.
func TestMintOpenOutsideTheWindow(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint open market", 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	out, source := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	if out.IsZero() || source != "mint" {
		t.Fatalf("source %s output %s", source, out.String())
	}
}

// TestMintBlockedByVaultImbalance covers the two to one rule: once the vault
// holds more than twice as much of one side as of the other, the mint is closed.
func TestMintBlockedByVaultImbalance(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint imbalance market", 0)

	// The first buy mints and leaves the NO side in the vault.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	if _, source := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob()); source != "mint" {
		t.Fatalf("first buy source: %s", source)
	}
	_, no, _ := VaultState(marketId)
	if no.String() != "100000" {
		t.Fatalf("vault no: %s", no.String())
	}

	// A buy of the same side would push the vault to one against three, so the
	// mint is refused and the collateral returns.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(300_000)
	out, source := Buy(cross(cur), marketId, true, math.I64(300_000), uint256.Zero(), bob())
	if !out.IsZero() {
		t.Fatalf("a mint deepened the imbalance: %s", out.String())
	}
	if source != "refund" {
		t.Fatalf("source: %s", source)
	}
	_, no, _ = VaultState(marketId)
	if no.String() != "100000" {
		t.Fatalf("vault no changed: %s", no.String())
	}
}

// TestMintReplenishesTheScarceSide covers the rule for an empty side: only a buy
// of the side that is already scarce moves inventory to the empty side.
func TestMintReplenishesTheScarceSide(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint scarce side market", 0)

	// The first buy mints YES and leaves NO in the vault, so YES is scarce.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	yes, no, _ := VaultState(marketId)
	if !yes.IsZero() || no.IsZero() {
		t.Fatalf("vault: %s %s", yes.String(), no.String())
	}

	// Buying YES again would leave the vault with more NO and no YES, which the
	// rule refuses once the ratio passes two to one.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(300_000)
	if out, _ := Buy(cross(cur), marketId, true, math.I64(300_000), uint256.Zero(), bob()); !out.IsZero() {
		t.Fatalf("a mint deepened the empty side: %s", out.String())
	}

	// Buying NO spends the vault inventory through the vault first, which is the
	// intended way to serve that side.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(100_000)
	out, source := Buy(cross(cur), marketId, false, math.I64(100_000), uint256.Zero(), carol())
	if out.IsZero() {
		t.Fatal("the vault could not serve the scarce side")
	}
	if source != "otc" && source != "mult" {
		t.Fatalf("source: %s", source)
	}
}

// TestShouldUseVaultMintRules covers the decision function directly against each
// branch of the source rule.
func TestShouldUseVaultMintRules(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint rule market", 0)

	// An empty vault allows a mint on either side.
	if !shouldUseVaultMint(marketId, true) || !shouldUseVaultMint(marketId, false) {
		t.Fatal("an empty vault refused a mint")
	}

	v := getVault(marketId)
	v.yes.total = math.I64(100)
	v.no.total = math.I64(0)
	if shouldUseVaultMint(marketId, false) {
		t.Fatal("a buy of the abundant side was allowed into an empty side")
	}
	if !shouldUseVaultMint(marketId, true) {
		t.Fatal("a buy of the scarce side was refused")
	}

	v.yes.total = math.I64(100)
	v.no.total = math.I64(100)
	if !shouldUseVaultMint(marketId, true) || !shouldUseVaultMint(marketId, false) {
		t.Fatal("a balanced vault refused a mint")
	}

	// YES is the abundant side, and a YES buy deposits NO, which narrows the
	// imbalance, so it is allowed at exactly twice the smaller side.
	v.yes.total = math.I64(200)
	v.no.total = math.I64(100)
	if !shouldUseVaultMint(marketId, true) {
		t.Fatal("a buy of the abundant side was refused at the ratio boundary")
	}
	if shouldUseVaultMint(marketId, false) {
		t.Fatal("a buy of the scarce side was allowed")
	}

	v.yes.total = math.I64(201)
	v.no.total = math.I64(100)
	if shouldUseVaultMint(marketId, true) {
		t.Fatal("a mint was allowed past twice the smaller side")
	}
	if shouldUseVaultMint(marketId, false) {
		t.Fatal("a mint of the scarce side was allowed past the ratio")
	}
}
