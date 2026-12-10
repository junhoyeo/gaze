package pamm

import (
	"chain"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

// EnsurePool registers the canonical pool of a market with the AMM realm and
// returns its pool id.
func EnsurePool(cur realm, marketId, feeId string) string {
	m := GetMarket(marketId)
	id0, id1, fee, poolId := amm.PoolKey(m.Id, m.NoId, feeId)
	amm.OpenMarket(cross(cur), m.Id, m.NoId, feeId, marketId, m.Close, m.Id == id0, feehookConfigOf(marketId), nowUnix())
	_ = id1
	_ = fee
	RegisterFeeId(cur, marketId, feeId)
	return poolId
}

// PoolKey exposes the canonical ids and pool id of a market pool.
func PoolKey(marketId, feeId string) (string, string, string, string) {
	m := GetMarket(marketId)
	return amm.PoolKey(m.Id, m.NoId, feeId)
}

func checkDeadline(deadline int64) {
	if deadline != 0 && nowUnix() > deadline {
		panic("gauge: deadline expired")
	}
}

// SplitAndAddLiquidity splits collateral and seeds the pool in one call.
func SplitAndAddLiquidity(
	cur realm, marketId string, collateralIn *uint256.Uint, feeId string,
	amount0Min, amount1Min, minLiquidity *uint256.Uint, to address, deadline int64,
) (*uint256.Uint, *uint256.Uint) {
	checkDeadline(deadline)
	if to == (address("")) {
		panic("gauge: invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		panic("gauge: market closed")
	}
	split := splitToSelf(cur, m, collateralIn)
	poolId := EnsurePool(cur, marketId, feeId)
	_, _, liquidity := amm.AddLiquidity(cross(cur), thisAddr(), m.Id, m.NoId, feeId,
		split, split, amount0Min, amount1Min, to, nowUnix())
	if liquidity.Lt(minLiquidity) {
		panic("gauge: insufficient liquidity minted")
	}
	_ = poolId
	return split, liquidity
}

// CreateMarketAndSeed creates a market and posts the first liquidity.
func CreateMarketAndSeed(
	cur realm, description string, resolver address, collateral string, close int64, canClose bool,
	collateralIn *uint256.Uint, feeId string, minLiquidity *uint256.Uint, to address, deadline int64,
) (string, string, *uint256.Uint) {
	marketId, noId := CreateMarket(cur, description, resolver, collateral, close, canClose)
	_, liquidity := SplitAndAddLiquidity(cur, marketId, collateralIn, feeId,
		uint256.Zero(), uint256.Zero(), minLiquidity, to, deadline)
	return marketId, noId, liquidity
}

// RemoveLiquidityToCollateral burns LP tokens and pays collateral. Unresolved
// markets merge the balanced pair and refund the remainder. Resolved markets
// claim the winning side and refund the losing shares as dust.
func RemoveLiquidityToCollateral(
	cur realm, marketId string, feeId string, liquidity, amount0Min, amount1Min, minCollateralOut *uint256.Uint,
	to address, deadline int64,
) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	checkDeadline(deadline)
	if to == (address("")) {
		panic("gauge: invalid receiver")
	}
	if liquidity.IsZero() {
		panic("gauge: amount is zero")
	}
	m := GetMarket(marketId)
	EnsurePool(cur, marketId, feeId)
	id0, _, _, poolId := amm.PoolKey(m.Id, m.NoId, feeId)

	a0, a1 := amm.RemoveLiquidity(cross(cur), callerAddr(), poolId, liquidity, amount0Min, amount1Min, thisAddr())
	yesAmt := a0
	noAmt := a1
	if id0 >= m.Id {
		// id0 is the NO id when the NO sort key comes first.
		if id0 == m.NoId {
			yesAmt = a1
			noAmt = a0
		}
	}

	caller := callerAddr()
	if m.Resolved {
		winAmt := noAmt
		winId := m.NoId
		loseAmt := yesAmt
		loseId := m.Id
		if m.Outcome {
			winAmt = yesAmt
			winId = m.Id
			loseAmt = noAmt
			loseId = m.NoId
		}
		collateralOut := uint256.Zero()
		if !winAmt.IsZero() {
			payout, fee := ApplyFeeBps(winAmt, ResolverFeeBps(m.Resolver))
			collateralOut = payout
			shares.Burn(cross(cur), thisAddr(), winId, winAmt)
			m.CollateralLocked = math.Sub(m.CollateralLocked, winAmt)
			if !fee.IsZero() {
				sendCoins(cur, m.Resolver, m.Collateral, fee)
			}
			sendCoins(cur, to, m.Collateral, collateralOut)
			chain.Emit("Claimed", "to", to.String(), "marketId", marketId,
				"shares", winAmt.String(), "payout", collateralOut.String())
		}
		if collateralOut.Lt(minCollateralOut) {
			panic("gauge: insufficient collateral out")
		}
		if !loseAmt.IsZero() {
			shares.Move(cross(cur), thisAddr(), caller, loseId, loseAmt)
		}
		leftoverYes := uint256.Zero()
		leftoverNo := loseAmt
		if m.Outcome {
			leftoverYes = loseAmt
			leftoverNo = uint256.Zero()
		}
		return collateralOut, leftoverYes, leftoverNo
	}

	merged := yesAmt
	if noAmt.Lt(merged) {
		merged = noAmt
	}
	shares.Burn(cross(cur), thisAddr(), m.Id, merged)
	shares.Burn(cross(cur), thisAddr(), m.NoId, merged)
	collateralOut := merged.Clone()
	if collateralOut.Lt(minCollateralOut) {
		panic("gauge: insufficient collateral out")
	}
	m.CollateralLocked = math.Sub(m.CollateralLocked, collateralOut)
	sendCoins(cur, to, m.Collateral, collateralOut)

	leftoverYes := math.Sub(yesAmt, merged)
	leftoverNo := math.Sub(noAmt, merged)
	if !leftoverYes.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, m.Id, leftoverYes)
	}
	if !leftoverNo.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, m.NoId, leftoverNo)
	}
	chain.Emit("Merged", "to", to.String(), "marketId", marketId,
		"merged", merged.String(), "collateralOut", collateralOut.String())
	return collateralOut, leftoverYes, leftoverNo
}

// BuyYes splits collateral and swaps the NO leg for YES.
func BuyYes(
	cur realm, marketId string, collateralIn, minYesOut, minSwapOut *uint256.Uint,
	feeId string, to address, deadline int64,
) *uint256.Uint {
	checkDeadline(deadline)
	if to == (address("")) {
		panic("gauge: invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		panic("gauge: market closed")
	}
	split := splitToSelf(cur, m, collateralIn)
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	noIsZeroForOne := id0 == m.NoId

	yesFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, split, minSwapOut, noIsZeroForOne, thisAddr(), nowUnix(), currentHeight())
	yesOut := math.Add(split, yesFromSwap)
	if yesOut.Lt(minYesOut) {
		panic("gauge: insufficient output")
	}
	shares.Move(cross(cur), thisAddr(), to, m.Id, yesOut)
	chain.Emit("Bought", "to", to.String(), "id", m.Id, "amount", yesOut.String())
	return yesOut
}

// BuyNo splits collateral and swaps the YES leg for NO.
func BuyNo(
	cur realm, marketId string, collateralIn, minNoOut, minSwapOut *uint256.Uint,
	feeId string, to address, deadline int64,
) *uint256.Uint {
	checkDeadline(deadline)
	if to == (address("")) {
		panic("gauge: invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		panic("gauge: market closed")
	}
	split := splitToSelf(cur, m, collateralIn)
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	yesIsZeroForOne := id0 == m.Id

	noFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, split, minSwapOut, yesIsZeroForOne, thisAddr(), nowUnix(), currentHeight())
	noOut := math.Add(split, noFromSwap)
	if noOut.Lt(minNoOut) {
		panic("gauge: insufficient output")
	}
	shares.Move(cross(cur), thisAddr(), to, m.NoId, noOut)
	chain.Emit("Bought", "to", to.String(), "id", m.NoId, "amount", noOut.String())
	return noOut
}

// SellYes swaps part of the YES position into NO and merges the pair into
// collateral.
func SellYes(
	cur realm, marketId string, yesAmount, swapAmount, minCollateralOut, minSwapOut *uint256.Uint,
	feeId string, to address, deadline int64,
) *uint256.Uint {
	checkDeadline(deadline)
	if yesAmount.IsZero() {
		panic("gauge: amount is zero")
	}
	if to == (address("")) {
		panic("gauge: invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		panic("gauge: market closed")
	}
	caller := callerAddr()
	shares.Move(cross(cur), caller, thisAddr(), m.Id, yesAmount)

	yesToSwap := swapAmount.Clone()
	if yesToSwap.IsZero() {
		yesToSwap = math.Div(yesAmount, math.I64(2))
	}
	if yesToSwap.Gt(yesAmount) {
		panic("gauge: invalid swap amount")
	}
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	yesIsZeroForOne := id0 == m.Id

	noFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, yesToSwap, minSwapOut,
		yesIsZeroForOne, thisAddr(), nowUnix(), currentHeight())

	yesRemaining := math.Sub(yesAmount, yesToSwap)
	merged := yesRemaining
	if noFromSwap.Lt(merged) {
		merged = noFromSwap
	}
	collateralOut := merged.Clone()
	if collateralOut.Lt(minCollateralOut) {
		panic("gauge: insufficient collateral out")
	}
	shares.Burn(cross(cur), thisAddr(), m.Id, merged)
	shares.Burn(cross(cur), thisAddr(), m.NoId, merged)
	m.CollateralLocked = math.Sub(m.CollateralLocked, collateralOut)
	sendCoins(cur, to, m.Collateral, collateralOut)

	leftoverYes := math.Sub(yesRemaining, merged)
	leftoverNo := math.Sub(noFromSwap, merged)
	if !leftoverYes.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, m.Id, leftoverYes)
	}
	if !leftoverNo.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, m.NoId, leftoverNo)
	}
	chain.Emit("Merged", "to", to.String(), "marketId", marketId,
		"merged", merged.String(), "collateralOut", collateralOut.String())
	return collateralOut
}

// SellNo swaps part of the NO position into YES and merges the pair.
func SellNo(
	cur realm, marketId string, noAmount, swapAmount, minCollateralOut, minSwapOut *uint256.Uint,
	feeId string, to address, deadline int64,
) *uint256.Uint {
	checkDeadline(deadline)
	if noAmount.IsZero() {
		panic("gauge: amount is zero")
	}
	if to == (address("")) {
		panic("gauge: invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		panic("gauge: market closed")
	}
	caller := callerAddr()
	shares.Move(cross(cur), caller, thisAddr(), m.NoId, noAmount)

	noToSwap := swapAmount.Clone()
	if noToSwap.IsZero() {
		noToSwap = math.Div(noAmount, math.I64(2))
	}
	if noToSwap.Gt(noAmount) {
		panic("gauge: invalid swap amount")
	}
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	noIsZeroForOne := id0 == m.NoId

	yesFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, noToSwap, minSwapOut,
		noIsZeroForOne, thisAddr(), nowUnix(), currentHeight())

	noRemaining := math.Sub(noAmount, noToSwap)
	merged := noRemaining
	if yesFromSwap.Lt(merged) {
		merged = yesFromSwap
	}
	collateralOut := merged.Clone()
	if collateralOut.Lt(minCollateralOut) {
		panic("gauge: insufficient collateral out")
	}
	shares.Burn(cross(cur), thisAddr(), m.Id, merged)
	shares.Burn(cross(cur), thisAddr(), m.NoId, merged)
	m.CollateralLocked = math.Sub(m.CollateralLocked, collateralOut)
	sendCoins(cur, to, m.Collateral, collateralOut)

	leftoverYes := math.Sub(yesFromSwap, merged)
	leftoverNo := math.Sub(noRemaining, merged)
	if !leftoverYes.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, m.Id, leftoverYes)
	}
	if !leftoverNo.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, m.NoId, leftoverNo)
	}
	chain.Emit("Merged", "to", to.String(), "marketId", marketId,
		"merged", merged.String(), "collateralOut", collateralOut.String())
	return collateralOut
}
