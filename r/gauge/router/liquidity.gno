// Liquidity management for the market making router.
//
// PMHookRouter.sol can put liquidity into the vault and the AMM in one message,
// mint a position and hand the opposite side to the vault, mint and sell the
// opposite side into the order book, and rebalance a vault whose inventory has
// drifted to one side. This file ports those entries.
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
// two minimums.
func ProvideLiquidity(cur realm, marketId string, collateral *uint256.Uint, vaultYesShares,
	vaultNoShares, ammLpShares, minAmount0, minAmount1 *uint256.Uint, to address,
	deadline int64) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if vaultYesShares.Gt(collateral) || vaultNoShares.Gt(collateral) {
		errors.Fail(errors.Transfer, "vault deposit exceeds the collateral")
	}

	// Split the collateral inside the market realm, then hand each part on.
	fundPamm(cur, collateral)
	pamm.Split(cross(cur), marketId, collateral, thisAddr())

	vaultYesMinted := zero()
	vaultNoMinted := zero()
	if !vaultYesShares.IsZero() {
		vaultYesMinted = depositHeld(cur, marketId, true, vaultYesShares, to)
	}
	if !vaultNoShares.IsZero() {
		vaultNoMinted = depositHeld(cur, marketId, false, vaultNoShares, to)
	}

	// The rest becomes AMM liquidity, which needs the same amount of each side.
	yesLeft := math.Sub(collateral, vaultYesShares)
	noLeft := math.Sub(collateral, vaultNoShares)
	available := math.Min(yesLeft, noLeft)
	lpAmount := available.Clone()
	if !ammLpShares.IsZero() && ammLpShares.Lt(available) {
		lpAmount = ammLpShares.Clone()
	}
	ammLiquidity := zero()
	m := pamm.GetMarket(marketId)
	feeId := FeeIdOf(marketId)
	pamm.EnsurePool(cross(cur), marketId, feeId)
	if !lpAmount.IsZero() {
		_, _, ammLiquidity = amm.AddLiquidity(cross(cur), thisAddr(), m.Id, m.NoId, feeId,
			lpAmount, lpAmount, minAmount0, minAmount1, to, nowUnix())
	}

	// Whatever is left of each side returns to the recipient.
	leftYes := math.Sub(yesLeft, lpAmount)
	leftNo := math.Sub(noLeft, lpAmount)
	if !leftYes.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, m.Id, leftYes)
	}
	if !leftNo.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, m.NoId, leftNo)
	}
	chain.Emit("LiquidityProvided", "marketId", marketId, "user", to.String(),
		"yesVault", vaultYesMinted.String(), "noVault", vaultNoMinted.String(),
		"ammLiquidity", ammLiquidity.String())
	return vaultYesMinted, vaultNoMinted, ammLiquidity
}

// MintAndVault splits collateral, hands the kept side to the recipient, and
// deposits the opposite side into the vault as a position of the recipient.
func MintAndVault(cur realm, marketId string, collateralIn *uint256.Uint, keepYes bool,
	to address) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if collateralIn.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	fundPamm(cur, collateralIn)
	pamm.Split(cross(cur), marketId, collateralIn, thisAddr())
	keepId := marketId
	if !keepYes {
		keepId = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), thisAddr(), to, keepId, collateralIn)
	vaultShares := depositHeld(cur, marketId, !keepYes, collateralIn, to)
	chain.Emit("MintAndVault", "marketId", marketId, "user", to.String(),
		"keepYes", boolString(keepYes), "shares", collateralIn.String(),
		"vaultShares", vaultShares.String())
	return collateralIn, vaultShares
}

// MintAndSellOther splits collateral, hands the kept side to the recipient, and
// sells the opposite side into the order book levels at or above minPriceBps.
// Whatever the book does not take is sold through the AMM and the vault.
func MintAndSellOther(cur realm, marketId string, collateralIn *uint256.Uint, keepYes bool,
	minPriceBps int64, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	if collateralIn.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	fundPamm(cur, collateralIn)
	pamm.Split(cross(cur), marketId, collateralIn, thisAddr())
	keepId := marketId
	if !keepYes {
		keepId = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), thisAddr(), to, keepId, collateralIn)

	// The opposite side is the position the caller gives up.
	sellYes := !keepYes
	recovered := zero()
	sold := zero()
	if minPriceBps > 0 && minPriceBps < math.BPS {
		fromBook, used, _ := orderbook.SweepBids(cross(cur), marketId, sellYes, collateralIn,
			minPriceBps, uint256.Zero(), to, deadline)
		recovered = math.Add(recovered, fromBook)
		sold = math.Add(sold, used)
	}
	if sold.Lt(collateralIn) {
		rest := math.Sub(collateralIn, sold)
		ammOut, _ := sellHeld(cur, marketId, sellYes, rest, uint256.Zero(), to)
		recovered = math.Add(recovered, ammOut)
	}
	chain.Emit("MintAndSellOther", "marketId", marketId, "user", to.String(),
		"keepYes", boolString(keepYes), "collateralIn", collateralIn.String(),
		"collateralRecovered", recovered.String())
	return collateralIn, recovered
}

// RebalanceBootstrapVault moves a vault that drifted to one side back toward
// balance by swapping half of the excess into the scarce side on the AMM. It
// returns the shares swapped out and the shares received.
func RebalanceBootstrapVault(cur realm, marketId string, minOut *uint256.Uint,
	deadline int64) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	v := getVault(marketId)
	if v.YesShares.Eq(v.NoShares) {
		return zero(), zero()
	}
	diff := math.AbsDiff(v.YesShares, v.NoShares)
	amount := math.Div(diff, math.I64(2))
	if amount.IsZero() {
		return zero(), zero()
	}
	poolId, yesIsId0 := poolFor(marketId)
	quote := amm.QuoteExactIn(poolId, amount, yesIsId0, nowUnix())
	if quote.IsZero() {
		errors.Fail(errors.State, "STATE pool cannot serve the rebalance")
	}

	if v.YesShares.Gt(v.NoShares) {
		out := amm.SwapExactIn(cross(cur), thisAddr(), poolId, amount, minOut, yesIsId0,
			thisAddr(), nowUnix(), runtime.ChainHeight())
		v.YesShares = math.Sub(v.YesShares, amount)
		v.NoShares = math.Add(v.NoShares, out)
		v.LastActivity = nowUnix()
		chain.Emit("VaultRebalanced", "marketId", marketId, "soldYes", amount.String(),
			"boughtNo", out.String())
		return amount, out
	}
	out := amm.SwapExactIn(cross(cur), thisAddr(), poolId, amount, minOut, !yesIsId0,
		thisAddr(), nowUnix(), runtime.ChainHeight())
	v.NoShares = math.Sub(v.NoShares, amount)
	v.YesShares = math.Add(v.YesShares, out)
	v.LastActivity = nowUnix()
	chain.Emit("VaultRebalanced", "marketId", marketId, "soldNo", amount.String(),
		"boughtYes", out.String())
	return amount, out
}
