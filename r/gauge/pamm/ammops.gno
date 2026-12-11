package pamm

import (
	"gno.land/p/gauge/errors"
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
		errors.Fail(errors.Timing, "deadline expired")
	}
}

// SplitAndAddLiquidity splits collateral and seeds the pool in one call.
func SplitAndAddLiquidity(
	cur realm, marketId string, collateralIn *uint256.Uint, feeId string,
	amount0Min, amount1Min, minLiquidity *uint256.Uint, to address, deadline int64,
) (*uint256.Uint, *uint256.Uint) {
	checkDeadline(deadline)
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	split := splitToSelf(cur, m, collateralIn)
	poolId := EnsurePool(cur, marketId, feeId)
	_, _, liquidity := amm.AddLiquidity(cross(cur), thisAddr(), m.Id, m.NoId, feeId,
		split, split, amount0Min, amount1Min, to, nowUnix())
	if liquidity.Lt(minLiquidity) {
		errors.Fail(errors.Liquidity, "insufficient liquidity minted")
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
		errors.Fail(errors.Validation, "invalid receiver")
	}
	if liquidity.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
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
			errors.Fail(errors.State, "insufficient collateral out")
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
		errors.Fail(errors.State, "insufficient collateral out")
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
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	split := splitToSelf(cur, m, collateralIn)
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	noIsZeroForOne := id0 == m.NoId

	yesFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, split, minSwapOut, noIsZeroForOne, thisAddr(), nowUnix(), currentHeight())
	yesOut := math.Add(split, yesFromSwap)
	if yesOut.Lt(minYesOut) {
		errors.Fail(errors.Slippage, "insufficient output")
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
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	split := splitToSelf(cur, m, collateralIn)
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	yesIsZeroForOne := id0 == m.Id

	noFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, split, minSwapOut, yesIsZeroForOne, thisAddr(), nowUnix(), currentHeight())
	noOut := math.Add(split, noFromSwap)
	if noOut.Lt(minNoOut) {
		errors.Fail(errors.Slippage, "insufficient output")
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
		errors.Fail(errors.Validation, "amount is zero")
	}
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	caller := callerAddr()
	shares.Move(cross(cur), caller, thisAddr(), m.Id, yesAmount)

	yesToSwap := swapAmount.Clone()
	if yesToSwap.IsZero() {
		yesToSwap = math.Div(yesAmount, math.I64(2))
	}
	if yesToSwap.Gt(yesAmount) {
		errors.Fail(errors.Validation, "invalid swap amount")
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
		errors.Fail(errors.State, "insufficient collateral out")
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
		errors.Fail(errors.Validation, "amount is zero")
	}
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	caller := callerAddr()
	shares.Move(cross(cur), caller, thisAddr(), m.NoId, noAmount)

	noToSwap := swapAmount.Clone()
	if noToSwap.IsZero() {
		noToSwap = math.Div(noAmount, math.I64(2))
	}
	if noToSwap.Gt(noAmount) {
		errors.Fail(errors.Validation, "invalid swap amount")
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
		errors.Fail(errors.State, "insufficient collateral out")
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

// SellYesForExactCollateral sells YES and pays exactly collateralOut to the
// recipient. The seller provides the collateral worth of YES plus whatever the
// AMM needs to buy the matching NO leg, then the pair is merged.
func SellYesForExactCollateral(
	cur realm, marketId string, collateralOut, maxYesIn, maxSwapIn *uint256.Uint,
	feeId string, to address, deadline int64,
) (*uint256.Uint, *uint256.Uint) {
	return sellForExactCollateral(cur, marketId, true, collateralOut, maxYesIn, maxSwapIn, feeId,
		to, deadline)
}

// SellNoForExactCollateral is the NO side twin of SellYesForExactCollateral.
func SellNoForExactCollateral(
	cur realm, marketId string, collateralOut, maxNoIn, maxSwapIn *uint256.Uint,
	feeId string, to address, deadline int64,
) (*uint256.Uint, *uint256.Uint) {
	return sellForExactCollateral(cur, marketId, false, collateralOut, maxNoIn, maxSwapIn, feeId,
		to, deadline)
}

func sellForExactCollateral(
	cur realm, marketId string, sellYes bool, collateralOut, maxIn, maxSwapIn *uint256.Uint,
	feeId string, to address, deadline int64,
) (*uint256.Uint, *uint256.Uint) {
	checkDeadline(deadline)
	if collateralOut.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := GetMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	caller := callerAddr()
	poolId := EnsurePool(cur, marketId, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	sellIsZeroForOne := id0 == m.Id
	if !sellYes {
		sellIsZeroForOne = id0 == m.NoId
	}

	// The AMM input that buys the opposite leg for the collateral that will be
	// merged, priced before anything moves.
	swapIn := amm.QuoteExactOut(poolId, collateralOut, sellIsZeroForOne, nowUnix())
	if swapIn.IsZero() {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	if !maxSwapIn.IsZero() && swapIn.Gt(maxSwapIn) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	totalIn := math.Add(collateralOut, swapIn)
	if !maxIn.IsZero() && totalIn.Gt(maxIn) {
		errors.Fail(errors.Slippage, "insufficient output")
	}

	inId := m.Id
	if !sellYes {
		inId = m.NoId
	}
	shares.Move(cross(cur), caller, thisAddr(), inId, totalIn)

	// The quoted input is the exact bound of the swap, because the pool does not
	// move between the quote and the execution of this message.
	opposite := amm.SwapExactOut(cross(cur), thisAddr(), poolId, collateralOut, swapIn,
		sellIsZeroForOne, thisAddr(), nowUnix(), currentHeight())

	// Merge the collateral worth of the sold side with the acquired opposite side.
	merged := collateralOut.Clone()
	if opposite.Lt(merged) {
		merged = opposite.Clone()
	}
	if merged.IsZero() {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	shares.Burn(cross(cur), thisAddr(), m.Id, merged)
	shares.Burn(cross(cur), thisAddr(), m.NoId, merged)
	m.CollateralLocked = math.Sub(m.CollateralLocked, merged)
	sendCoins(cur, to, m.Collateral, merged)

	// The sold side that the merge did not use returns to the seller.
	leftover := math.Sub(math.Sub(totalIn, swapIn), merged)
	if !leftover.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, inId, leftover)
	}
	chain.Emit("Merged", "to", to.String(), "marketId", marketId,
		"merged", merged.String(), "collateralOut", merged.String())
	return math.Add(swapIn, merged), merged
}

// GetMarkets returns a page of markets with their full state.
func GetMarkets(start, count int) []MarketView {
	if count <= 0 {
		count = 50
	}
	out := []MarketView{}
	for i := start; i < marketCount && len(out) < count; i++ {
		id, ok := MarketAt(i)
		if !ok {
			continue
		}
		out = append(out, MarketInfo(id))
	}
	return out
}

// GetMarketsByIds returns the state of the supplied markets and skips unknown
// ids.
func GetMarketsByIds(marketIds []string) []MarketView {
	out := []MarketView{}
	for _, id := range marketIds {
		if !markets.Has(id) {
			continue
		}
		out = append(out, MarketInfo(id))
	}
	return out
}

// UserPositionView is the position of a holder in one market.
type UserPositionView struct {
	MarketId    string
	NoId        string
	YesBalance  *uint256.Uint
	NoBalance   *uint256.Uint
	Collateral  string
	Resolved    bool
	Outcome     bool
	Open        bool
	Claimable   *uint256.Uint
}

// GetUserPositions returns a page of the markets in which a holder has a
// position, together with its balances and what it can claim.
func GetUserPositions(user address, start, count int) []UserPositionView {
	if count <= 0 {
		count = 50
	}
	out := []UserPositionView{}
	prefix := user.String() + "/"
	i := 0
	if userMarkets == nil {
		return out
	}
	userMarkets.Iterate(prefix, prefix+"\xff", func(key string, value any) bool {
		if i < start {
			i++
			return false
		}
		marketId := key[len(prefix):]
		if markets.Has(marketId) {
			out = append(out, userPositionOf(user, marketId))
		}
		i++
		return len(out) >= count
	})
	return out
}

func userPositionOf(user address, marketId string) UserPositionView {
	m := GetMarket(marketId)
	claimable := uint256.Zero()
	if m.Resolved {
		winId := m.NoId
		if m.Outcome {
			winId = m.Id
		}
		claimable = shares.BalanceOf(user, winId)
	}
	return UserPositionView{
		MarketId:   marketId,
		NoId:       m.NoId,
		YesBalance: shares.BalanceOf(user, m.Id),
		NoBalance:  shares.BalanceOf(user, m.NoId),
		Collateral: m.Collateral,
		Resolved:   m.Resolved,
		Outcome:    m.Outcome,
		Open:       TradingOpen(marketId),
		Claimable:  claimable,
	}
}
