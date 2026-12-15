package router

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
)

// A query and the buy it describes can run in different blocks. With no trade
// in between and no state leaving the pool's window, the buy in the next block
// gets exactly what the quote reported (VAULT-SPEC D7, section 6). For each
// side, Carol moves the pool so that the side rises to about 8000, and a quote
// of 100,000 for the side runs in the block of the move. The vault prices the
// side at the moved price plus half its spread, which the breakdown reports,
// and the buy in the next block gets the quoted shares from the vault, pays the
// quoted collateral, and gets the quoted total from the quoted venues.
func TestAQuoteMatchesTheBuyInTheNextBlock(cur realm, t *testing.T) {
	for _, isYes := range []bool{true, false} {
		resetRealm()
		market := pooledMarket(cur, t, "Quote for the next block "+boolString(isYes), 1_000_000)
		depositSide(cur, bob(), market, isYes, 300_000)
		splitFor(cur, carol(), market, 50_000_000)
		if isYes {
			liftYes(cur, carol(), market, 8000)
		} else {
			pushYesTo(cur, carol(), market, 2000)
		}
		high, low, _, _ := windowOf(market)
		sideHigh := high
		if !isYes {
			sideHigh = math.BPS - low
		}
		spot := sideBps(yesSpot(market), isYes)
		if spot < 8000 || sideHigh < spot || sideHigh > spot+1 {
			t.Fatalf("after the move: the side's high %d, spot %d", sideHigh, spot)
		}
		_, quotedVault := QuoteBuy(market, isYes, math.I64(100_000))
		full := QuoteBootstrapBuy(market, isYes, math.I64(100_000))
		price := GetLiquidityBreakdown(market, isYes).EffectiveBps
		if price != buyPrice(sideHigh) {
			t.Fatalf("the breakdown reports %d, the side's high %d", price, sideHigh)
		}

		testing.SkipHeights(1)
		side := getVault(market).side(isYes)
		total, earned := side.total.Clone(), side.collateral.Clone()
		pay(cur, erin(), 100_000)
		got, source := Buy(cross(cur), market, isYes, 100_000, 0, erin())
		testing.SetOriginSend(chain.NewCoins())
		fromVault, paid := math.Sub(total, side.total), math.Sub(side.collateral, earned)
		t.Logf("YES side %v: spot %d, price %d; quoted %s shares, %s from the vault for %s; the next block's buy got %s (%s), %s from the vault for %s",
			isYes, spot, price, full.Shares.String(), full.VaultShares.String(), full.VaultUsed.String(), got.String(),
			source, fromVault.String(), paid.String())
		if !quotedVault.Eq(fromVault) || !full.VaultShares.Eq(fromVault) || !full.VaultUsed.Eq(paid) ||
			!full.Shares.Eq(got) || full.Source != source || !fromVault.Eq(sharesForCollateral(math.I64(100_000), price)) {
			t.Fatalf("QuoteBuy: %s from the vault; QuoteBootstrapBuy: %s, %s from the vault for %s (%s); the buy got %s, %s from the vault for %s (%s)",
				quotedVault.String(), full.Shares.String(), full.VaultShares.String(), full.VaultUsed.String(),
				full.Source, got.String(), fromVault.String(), paid.String(), source)
		}
	}
}
