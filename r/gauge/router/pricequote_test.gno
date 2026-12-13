package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
)

// The block-open review's reproduction of the quote views
// (zz_i_settle_test.gno), converted to assert the fix. A query runs at the
// height of the last committed block, and the buy it describes lands in a later
// block, which opens at the pool's probability at the end of the queried block.
// QuoteBuy and QuoteBootstrapBuy priced the vault at the block-open probability
// of the queried block instead, which is the price before that block's trades.

// For each side, Carol moves the pool so that the side rises to about 8000, and
// a quote of 100,000 for the side runs in the block of the move. The buy runs in
// the next block, with no trade in between, and gets what the quote reported:
// the shares from the vault, the collateral the vault takes, the total and the
// venues. For YES the quote reported 198,019 shares from the vault, at 5000 plus
// the spread, and the buy got 121,966, at the moved price plus the spread.
func TestAQuoteMatchesTheBuyInTheNextBlock(cur realm, t *testing.T) {
	for _, isYes := range []bool{true, false} {
		resetRealm()
		market := bootstrap(cur, t, "Quote for the next block "+boolString(isYes), 1_000_000)
		depositSide(cur, victim(), market, isYes, 300_000)
		warmUp()
		testing.SetRealm(testing.NewUserRealm(bob()))
		UpdateTwap(cross(cur), market)
		splitFor(cur, carol(), market, 50_000_000)
		if isYes {
			liftYes(cur, carol(), market, 8000)
		} else {
			pushYesTo(cur, carol(), market, 2000)
		}
		p, open := sideBps(TwapPriceBps(market), isYes), sideBps(blockOpenBps(market), isYes)
		spot := sideBps(yesSpot(market), isYes)
		if open != 5000 || spot < 8000 || p > 5010 {
			t.Fatalf("after the move: p %d, block-open %d, spot %d", p, open, spot)
		}
		_, quotedVault := QuoteBuy(market, isYes, math.I64(100_000))
		full := QuoteBootstrapBuy(market, isYes, math.I64(100_000))

		testing.SkipHeights(1)
		side := getVault(market).side(isYes)
		total, earned := side.total.Clone(), side.collateral.Clone()
		pay(cur, erin(), 100_000)
		got, source := Buy(cross(cur), market, isYes, 100_000, 0, erin())
		testing.SetOriginSend(chain.NewCoins())
		fromVault, paid := math.Sub(total, side.total), math.Sub(side.collateral, earned)
		t.Logf("YES side %v: p %d, spot %d; quoted %s shares, %s from the vault for %s; the next block's buy got %s (%s), %s from the vault for %s",
			isYes, p, spot, full.Shares.String(), full.VaultShares.String(), full.VaultUsed.String(), got.String(),
			source, fromVault.String(), paid.String())
		if !quotedVault.Eq(fromVault) || !full.VaultShares.Eq(fromVault) || !full.VaultUsed.Eq(paid) ||
			!full.Shares.Eq(got) || full.Source != source {
			t.Fatalf("QuoteBuy: %s from the vault; QuoteBootstrapBuy: %s, %s from the vault for %s (%s); the buy got %s, %s from the vault for %s (%s)",
				quotedVault.String(), full.Shares.String(), full.VaultShares.String(), full.VaultUsed.String(),
				full.Source, got.String(), fromVault.String(), paid.String(), source)
		}
	}
}
