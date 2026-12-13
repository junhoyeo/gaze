// Liquidity management for the market making router.
//
// PMHookRouter.sol can put liquidity into the vault and the AMM in one message,
// mint a position and hand the opposite side to the vault, mint and sell the
// opposite side into the order book, and rebalance a vault whose inventory has
// drifted to one side. This file ports those entries; the rebalance here merges
// pairs instead of swapping on the AMM.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). See docs/PORTING.md for the adaptation.
package router

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/runtime"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/orderbook"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// ProvideLiquidity splits collateral and distributes it between the vault and the
// AMM in one message. vaultYesShares and vaultNoShares become vault positions of
// the recipient, and the shares left over become AMM liquidity, bounded by the
// two minimums. A recipient other than the caller must not hold a vault
// deposit or pending collateral yet.
func ProvideLiquidity(cur realm, marketId string, collateral int64, vaultYesShares,
	vaultNoShares, ammLpShares, minAmount0, minAmount1 int64, to address,
	deadline int64) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	amount := math.Amount("collateral", collateral)
	vaultYes := math.Amount("vaultYesShares", vaultYesShares)
	vaultNo := math.Amount("vaultNoShares", vaultNoShares)
	lpCap := math.Amount("ammLpShares", ammLpShares)
	min0 := math.Amount("minAmount0", minAmount0)
	min1 := math.Amount("minAmount1", minAmount1)
	requirePayment(cur, amount)
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	if amount.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if vaultYes.Gt(amount) || vaultNo.Gt(amount) {
		errors.Fail(errors.Transfer, "vault deposit exceeds the collateral")
	}
	if !vaultYes.IsZero() || !vaultNo.IsZero() {
		requireDepositReceiver(marketId, callerAddr(), to)
	}

	// Split the collateral inside the market realm, then hand each part on.
	fundPamm(cur, amount)
	pamm.Split(cross(cur), marketId, math.ToInt64(amount), thisAddr())

	vaultYesMinted := zero()
	vaultNoMinted := zero()
	if !vaultYes.IsZero() {
		vaultYesMinted = depositHeld(marketId, true, vaultYes, to)
	}
	if !vaultNo.IsZero() {
		vaultNoMinted = depositHeld(marketId, false, vaultNo, to)
	}

	// Offer the same cap on both sides. A skewed pool may use less of either.
	yesLeft := math.Sub(amount, vaultYes)
	noLeft := math.Sub(amount, vaultNo)
	available := math.Min(yesLeft, noLeft)
	lpAmount := available.Clone()
	if !lpCap.IsZero() && lpCap.Lt(available) {
		lpAmount = lpCap.Clone()
	}
	ammLiquidity := zero()
	usedYes, usedNo := zero(), zero()
	m := pamm.GetMarket(marketId)
	feeId := FeeIdOf(marketId)
	pamm.EnsurePool(cross(cur), marketId, feeId)
	if !lpAmount.IsZero() {
		usedYes, usedNo, ammLiquidity = amm.AddLiquidity(cross(cur), thisAddr(), m.Id, m.NoId, feeId,
			lpAmount, lpAmount, min0, min1, to)
		// AddLiquidity returns amounts in canonical pool order.
		if _, yesIs0 := poolFor(marketId); !yesIs0 {
			usedYes, usedNo = usedNo, usedYes
		}
	}

	// Whatever is left of each side returns to the recipient.
	leftYes := math.Sub(yesLeft, usedYes)
	leftNo := math.Sub(noLeft, usedNo)
	if !leftYes.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, m.Id, leftYes)
	}
	if !leftNo.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, m.NoId, leftNo)
	}
	// Recorded after the deposit, which may give an empty pool its first
	// liquidity.
	recordCheckpoint(marketId)
	chain.Emit("LiquidityProvided", "marketId", marketId, "user", to.String(),
		"yesVault", vaultYesMinted.String(), "noVault", vaultNoMinted.String(),
		"ammLiquidity", ammLiquidity.String())
	runtime.AssertOriginCall()
	return vaultYesMinted, vaultNoMinted, ammLiquidity
}

// MintAndVault splits collateral, hands the kept side to the recipient, and
// deposits the opposite side into the vault as a position of the recipient. A
// recipient other than the caller must not hold a vault deposit or pending
// collateral yet.
func MintAndVault(cur realm, marketId string, collateralIn int64, keepYes bool,
	to address) (*uint256.Uint, *uint256.Uint) {
	collateral := math.Amount("collateralIn", collateralIn)
	requirePayment(cur, collateral)
	requireBootstrapped(marketId)
	requireOpen(marketId)
	recordCheckpoint(marketId)
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	requireDepositReceiver(marketId, callerAddr(), to)
	fundPamm(cur, collateral)
	pamm.Split(cross(cur), marketId, math.ToInt64(collateral), thisAddr())
	keepId := marketId
	if !keepYes {
		keepId = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), thisAddr(), to, keepId, collateral)
	vaultShares := depositHeld(marketId, !keepYes, collateral, to)
	chain.Emit("MintAndVault", "marketId", marketId, "user", to.String(),
		"keepYes", boolString(keepYes), "shares", collateral.String(),
		"vaultShares", vaultShares.String())
	runtime.AssertOriginCall()
	return collateral, vaultShares
}

// MintAndSellOther splits collateral, hands the kept side to the recipient, and
// sells the opposite side into the order book levels at or above minPriceBps.
// Whatever the book does not take is sold through the AMM and the vault.
func MintAndSellOther(cur realm, marketId string, collateralIn int64, keepYes bool,
	minPriceBps int64, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	collateral := math.Amount("collateralIn", collateralIn)
	requirePayment(cur, collateral)
	requireBootstrapped(marketId)
	requireOpen(marketId)
	recordCheckpoint(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	fundPamm(cur, collateral)
	pamm.Split(cross(cur), marketId, math.ToInt64(collateral), thisAddr())
	keepId := marketId
	if !keepYes {
		keepId = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), thisAddr(), to, keepId, collateral)

	// The opposite side is the position the caller gives up.
	sellYes := !keepYes
	recovered := zero()
	sold := zero()
	if minPriceBps > 0 && minPriceBps < math.BPS {
		fromBook, used, _ := orderbook.SweepBids(cross(cur), marketId, sellYes, collateral,
			minPriceBps, uint256.Zero(), to, deadline)
		recovered = math.Add(recovered, fromBook)
		sold = math.Add(sold, used)
	}
	if sold.Lt(collateral) {
		rest := math.Sub(collateral, sold)
		ammOut, _ := sellHeld(cur, marketId, sellYes, rest, uint256.Zero(), callerAddr(), to)
		recovered = math.Add(recovered, ammOut)
	}
	chain.Emit("MintAndSellOther", "marketId", marketId, "user", to.String(),
		"keepYes", boolString(keepYes), "collateralIn", collateral.String(),
		"collateralRecovered", recovered.String())
	runtime.AssertOriginCall()
	return collateral, recovered
}

// RebalanceBootstrapVault merges the YES and NO shares that both vault sides
// have for sale into collateral. It takes the smaller of the two quantities for
// sale, burns that many pairs, and records a sale of them on each side. The YES
// side earns the merged collateral times the YES price p of the accumulator
// window that ends now (price.gno) and the NO side earns the rest. It returns
// the pairs merged and the collateral the YES side earned; the NO side earned
// the pairs merged minus that amount. It aborts when no window qualifies, when
// p is more than RebalanceToleranceBps from the pool's block-open YES
// probability, which happens while p lags a real move, and when fewer than
// minOut pairs can be merged.
func RebalanceBootstrapVault(cur realm, marketId string, minOut *uint256.Uint,
	deadline int64) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	recordCheckpoint(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	merged, yesValue := mergeVaultPairs(cur, marketId, requireRebalancePrice(marketId))
	if merged.Lt(minOut) {
		errors.Fail(errors.Slippage, "rebalance merged fewer pairs than the minimum")
	}
	if merged.IsZero() {
		return zero(), zero()
	}
	getVault(marketId).LastActivity = nowUnix()
	chain.Emit("VaultRebalanced", "marketId", marketId, "merged", merged.String(),
		"yesCollateral", yesValue.String(), "noCollateral", math.Sub(merged, yesValue).String())
	return merged, yesValue
}

// mergeVaultPairs burns the pairs that both vault sides have for sale and
// records the merge as a sale on each side, splitting the collateral by the YES
// price p in basis points. It returns the pairs merged and the YES side's share
// of the collateral, which the router keeps for the depositors.
func mergeVaultPairs(cur realm, marketId string, p int64) (*uint256.Uint, *uint256.Uint) {
	v := getVault(marketId)
	merged := math.Min(v.yes.forSale(), v.no.forSale())
	if merged.IsZero() {
		return zero(), zero()
	}
	yesValue := collateralForShares(merged, p)
	mergePair(cur, marketId, merged, thisAddr())
	v.yes.sale(merged, yesValue)
	v.no.sale(merged, math.Sub(merged, yesValue))
	return merged, yesValue
}
