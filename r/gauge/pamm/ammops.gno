package pamm

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/runtime"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

// EnsurePool registers the canonical pool of a market with the AMM realm and
// returns its pool id. Only a deployment realm may call it, because every pool
// adds a fee tier that Resolve and CloseMarket update.
func EnsurePool(cur realm, marketId, feeId string) string {
	requireDeploymentRealm(cur)
	return ensurePool(cur, getMarket(marketId), feeId)
}

// ensurePool registers the fee tier and opens its pool. The entry points of this
// realm call it for the pool they trade against. Only a deployment realm adds a
// tier here. Any other caller may only use a tier the market has, so nobody can
// fill the MaxFeeTiers tiers of a market and lock out the tier its creator uses.
func ensurePool(cur realm, m *Market, feeId string) string {
	if !isDeploymentRealm(cur.Previous().PkgPath()) && !hasFeeTier(m.Id, feeId) {
		errors.Fail(errors.NotFound, "market has no such fee tier")
	}
	registerFeeId(m.Id, feeId)
	id0, _, _, poolId := amm.PoolKey(m.Id, m.NoId, feeId)
	amm.OpenMarket(cross(cur), m.Id, m.NoId, feeId, m.Id, m.Close, m.Id == id0, feehookConfigOf(m.Id))
	// A new fee tier can be registered after resolution. Existing pools are
	// already kept in sync when CloseMarket or Resolve runs.
	if m.Resolved {
		amm.SyncMarket(cross(cur), poolId, m.Close, true)
	}
	return poolId
}

// PoolKey exposes the canonical ids and pool id of a market pool.
func PoolKey(marketId, feeId string) (string, string, string, string) {
	m := getMarket(marketId)
	return amm.PoolKey(m.Id, m.NoId, feeId)
}

func checkDeadline(deadline int64) {
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "deadline expired")
	}
}

// SplitAndAddLiquidity splits collateral and seeds the pool in one call. The
// caller pays the collateral as takePayment describes.
func SplitAndAddLiquidity(
	cur realm, marketId string, collateralIn int64, feeId string,
	amount0Min, amount1Min, minLiquidity int64, to address, deadline int64,
) (*uint256.Uint, *uint256.Uint) {
	collateral := math.Amount("collateralIn", collateralIn)
	min0 := math.Amount("amount0Min", amount0Min)
	min1 := math.Amount("amount1Min", amount1Min)
	minLp := math.Amount("minLiquidity", minLiquidity)
	checkDeadline(deadline)
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := getMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	userPaid := takePayment(cur, collateral)
	split, liquidity := addSplitLiquidity(cur, m, collateral, feeId, min0, min1, minLp, to)
	if userPaid {
		runtime.AssertOriginCall()
	}
	return split, liquidity
}

// addSplitLiquidity splits collateral the caller paid and adds both legs to
// the market pool.
func addSplitLiquidity(
	cur realm, m *Market, collateral *uint256.Uint, feeId string,
	amount0Min, amount1Min, minLiquidity *uint256.Uint, to address,
) (*uint256.Uint, *uint256.Uint) {
	split := splitToSelf(cur, m, collateral)
	ensurePool(cur, m, feeId)
	id0, id1, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	used0, used1, liquidity := amm.AddLiquidity(cross(cur), thisAddr(), m.Id, m.NoId, feeId,
		split, split, amount0Min, amount1Min, to)
	if liquidity.Lt(minLiquidity) {
		errors.Fail(errors.Liquidity, "insufficient liquidity minted")
	}
	// The AMM returns unused shares to its payer, which is this realm. Send
	// those shares to the liquidity recipient together with the LP position.
	left0 := math.Sub(split, used0)
	left1 := math.Sub(split, used1)
	if !left0.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, id0, left0)
	}
	if !left1.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, id1, left1)
	}
	return split, liquidity
}

// CreateMarketAndSeed creates a market and posts the first liquidity. The
// caller pays the collateral as takePayment describes. The tier it seeds is the
// first fee tier of the market.
func CreateMarketAndSeed(
	cur realm, description string, resolver address, collateral string, close int64, canClose bool,
	collateralIn int64, feeId string, minLiquidity int64, to address, deadline int64,
) (string, string, *uint256.Uint) {
	amount := math.Amount("collateralIn", collateralIn)
	minLp := math.Amount("minLiquidity", minLiquidity)
	checkDeadline(deadline)
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	if amount.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	userPaid := takePayment(cur, amount)
	marketId, noId := CreateMarket(cur, description, resolver, collateral, close, canClose)
	registerFeeId(marketId, feeId)
	_, liquidity := addSplitLiquidity(cur, getMarket(marketId), amount, feeId, uint256.Zero(),
		uint256.Zero(), minLp, to)
	if userPaid {
		runtime.AssertOriginCall()
	}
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
	m := getMarket(marketId)
	ensurePool(cur, m, feeId)
	id0, _, _, poolId := amm.PoolKey(m.Id, m.NoId, feeId)

	a0, a1 := amm.RemoveLiquidity(cross(cur), callerAddr(), poolId, liquidity, amount0Min, amount1Min, thisAddr())
	yesAmt := a0
	noAmt := a1
	if id0 == m.NoId {
		yesAmt = a1
		noAmt = a0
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
		leftoverYes := loseAmt
		leftoverNo := uint256.Zero()
		if m.Outcome {
			leftoverYes = uint256.Zero()
			leftoverNo = loseAmt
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

// BuyYes splits collateral and swaps the NO leg for YES. The caller pays the
// collateral as takePayment describes.
func BuyYes(
	cur realm, marketId string, collateralIn, minYesOut, minSwapOut int64,
	feeId string, to address, deadline int64,
) *uint256.Uint {
	collateral := math.Amount("collateralIn", collateralIn)
	minYes := math.Amount("minYesOut", minYesOut)
	minSwap := math.Amount("minSwapOut", minSwapOut)
	checkDeadline(deadline)
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := getMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	userPaid := takePayment(cur, collateral)
	split := splitToSelf(cur, m, collateral)
	poolId := ensurePool(cur, m, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	noIsZeroForOne := id0 == m.NoId

	yesFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, split, minSwap, noIsZeroForOne, thisAddr())
	yesOut := math.Add(split, yesFromSwap)
	if yesOut.Lt(minYes) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	shares.Move(cross(cur), thisAddr(), to, m.Id, yesOut)
	chain.Emit("Bought", "to", to.String(), "id", m.Id, "amount", yesOut.String())
	if userPaid {
		runtime.AssertOriginCall()
	}
	return yesOut
}

// BuyNo splits collateral and swaps the YES leg for NO. The caller pays the
// collateral as takePayment describes.
func BuyNo(
	cur realm, marketId string, collateralIn, minNoOut, minSwapOut int64,
	feeId string, to address, deadline int64,
) *uint256.Uint {
	collateral := math.Amount("collateralIn", collateralIn)
	minNo := math.Amount("minNoOut", minNoOut)
	minSwap := math.Amount("minSwapOut", minSwapOut)
	checkDeadline(deadline)
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid receiver")
	}
	m := getMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	userPaid := takePayment(cur, collateral)
	split := splitToSelf(cur, m, collateral)
	poolId := ensurePool(cur, m, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	yesIsZeroForOne := id0 == m.Id

	noFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, split, minSwap, yesIsZeroForOne, thisAddr())
	noOut := math.Add(split, noFromSwap)
	if noOut.Lt(minNo) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	shares.Move(cross(cur), thisAddr(), to, m.NoId, noOut)
	chain.Emit("Bought", "to", to.String(), "id", m.NoId, "amount", noOut.String())
	if userPaid {
		runtime.AssertOriginCall()
	}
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
	m := getMarket(marketId)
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
	poolId := ensurePool(cur, m, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	yesIsZeroForOne := id0 == m.Id

	noFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, yesToSwap, minSwapOut,
		yesIsZeroForOne, thisAddr())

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
	m := getMarket(marketId)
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
	poolId := ensurePool(cur, m, feeId)
	id0, _, _, _ := amm.PoolKey(m.Id, m.NoId, feeId)
	noIsZeroForOne := id0 == m.NoId

	yesFromSwap := amm.SwapExactIn(cross(cur), thisAddr(), poolId, noToSwap, minSwapOut,
		noIsZeroForOne, thisAddr())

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
	m := getMarket(marketId)
	if m.Resolved || nowUnix() >= m.Close {
		errors.Fail(errors.State, "market closed")
	}
	caller := callerAddr()
	poolId := ensurePool(cur, m, feeId)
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
	swapSpent := amm.SwapExactOut(cross(cur), thisAddr(), poolId, collateralOut, swapIn,
		sellIsZeroForOne, thisAddr())

	// The swap transfers exactly collateralOut opposite shares and returns
	// the input spent. Merge the requested output amount on both sides.
	merged := collateralOut.Clone()
	shares.Burn(cross(cur), thisAddr(), m.Id, merged)
	shares.Burn(cross(cur), thisAddr(), m.NoId, merged)
	m.CollateralLocked = math.Sub(m.CollateralLocked, merged)
	sendCoins(cur, to, m.Collateral, merged)

	// The sold side that the merge did not use returns to the seller.
	leftover := math.Sub(math.Sub(totalIn, swapSpent), merged)
	if !leftover.IsZero() {
		shares.Move(cross(cur), thisAddr(), caller, inId, leftover)
	}
	chain.Emit("Merged", "to", to.String(), "marketId", marketId,
		"merged", merged.String(), "collateralOut", merged.String())
	return math.Add(swapSpent, merged), merged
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
	m := getMarket(marketId)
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
