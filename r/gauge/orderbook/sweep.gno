package orderbook

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/runtime"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// SweepAsks fills a buy order by walking the ask levels from the cheapest price
// upward, up to the price ceiling of the caller. collateralIn is the spending
// ceiling: a user sends exactly that amount with the call, and a deployment
// realm transfers it in first. Whatever the levels do not consume is returned
// to refundTo, which defaults to the caller.
//
// It returns the shares bought, the collateral spent, and the number of levels
// that were touched, which is the pool part of buyWithSweep in the source
// contract. The caller routes the unspent collateral through its other venues.
func SweepAsks(cur realm, marketId string, isYes bool, collateralIn int64,
	maxPriceBps int64, minSharesOut int64, to address, refundTo address,
	deadline int64) (*uint256.Uint, *uint256.Uint, int) {
	collateral := math.Amount("collateralIn", collateralIn)
	minShares := math.Amount("minSharesOut", minSharesOut)
	if to == (address("")) {
		to = callerAddr()
	}
	if refundTo == (address("")) {
		refundTo = callerAddr()
	}
	requireDeadline(deadline)
	requireOpen(marketId)
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "collateral is zero")
	}
	userPaid := requireCollateral(collateral)

	remaining := collateral.Clone()
	sharesOut := zero()
	levelsFilled := 0
	if maxPriceBps > 0 && maxPriceBps < Bps {
		for _, level := range SweepAskLevels(marketId, isYes, maxPriceBps) {
			if remaining.IsZero() {
				break
			}
			// Levels arrive cheapest first, so the first level above the ceiling
			// ends the sweep.
			if level.PriceBps > maxPriceBps {
				break
			}
			p := existingAskPool(marketId, isYes, level.PriceBps)
			if p == nil || p.TotalShares.IsZero() {
				continue
			}
			depth := p.TotalShares
			costToFill := math.MulDivUp(depth, math.I64(level.PriceBps), math.I64(Bps))
			toBuy := zero()
			cost := zero()
			if remaining.Gte(costToFill) {
				toBuy = depth.Clone()
				cost = costToFill
			} else {
				toBuy = math.MulDiv(remaining, math.I64(Bps), math.I64(level.PriceBps))
				if toBuy.IsZero() {
					continue
				}
				cost = math.MulDivUp(toBuy, math.I64(level.PriceBps), math.I64(Bps))
				if cost.Gt(remaining) {
					toBuy = math.Sub(toBuy, uint256.One())
					cost = math.MulDivUp(toBuy, math.I64(level.PriceBps), math.I64(Bps))
				}
			}
			if toBuy.IsZero() || cost.IsZero() {
				continue
			}
			fillAsk(p, toBuy, cost)
			adjustOwed(marketId, cost, false)
			if p.TotalShares.IsZero() {
				markLevel(marketId, isYes, true, level.PriceBps, false)
			}
			sharesOut = math.Add(sharesOut, toBuy)
			remaining = math.Sub(remaining, cost)
			levelsFilled++
			chain.Emit("AskFilled", "marketId", marketId, "priceBps",
				math.FormatI64(level.PriceBps), "shares", toBuy.String(), "collateral", cost.String())
		}
	}

	if !sharesOut.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), sharesOut)
	}
	if !remaining.IsZero() {
		sendCoins(cur, refundTo, remaining)
	}
	if !minShares.IsZero() && sharesOut.Lt(minShares) {
		errors.Fail(errors.State, "insufficient shares from the book")
	}
	requireBacked(marketId)
	if userPaid {
		runtime.AssertOriginCall()
	}
	return sharesOut, math.Sub(collateral, remaining), levelsFilled
}

// SweepBids fills a sell order by walking the bid levels from the highest price
// downward, down to the price floor of the caller. The orderbook takes only the
// shares that the levels consume, so the caller keeps the rest of its position
// for its other venues.
func SweepBids(cur realm, marketId string, isYes bool, sharesIn *uint256.Uint,
	minPriceBps int64, minCollateralOut *uint256.Uint, to address,
	deadline int64) (*uint256.Uint, *uint256.Uint, int) {
	if to == (address("")) {
		to = callerAddr()
	}
	requireDeadline(deadline)
	requireOpen(marketId)
	if sharesIn.IsZero() {
		errors.Fail(errors.Validation, "shares are zero")
	}

	remaining := sharesIn.Clone()
	collateralOut := zero()
	levelsFilled := 0
	if minPriceBps > 0 && minPriceBps < Bps {
		for _, level := range SweepBidLevels(marketId, isYes, minPriceBps) {
			if remaining.IsZero() {
				break
			}
			// Levels arrive at the highest price first, so the first level below
			// the floor ends the sweep.
			if level.PriceBps < minPriceBps {
				break
			}
			p := existingBidPool(marketId, isYes, level.PriceBps)
			if p == nil || p.TotalCollateral.IsZero() {
				continue
			}
			depth := p.TotalCollateral
			maxShares := math.MulDiv(depth, math.I64(Bps), math.I64(level.PriceBps))
			if maxShares.IsZero() {
				continue
			}
			toSell := zero()
			toReceive := zero()
			if remaining.Gte(maxShares) {
				toSell = maxShares.Clone()
				toReceive = depth.Clone()
			} else {
				toSell = remaining.Clone()
				toReceive = math.MulDivUp(toSell, math.I64(level.PriceBps), math.I64(Bps))
			}
			if toSell.IsZero() || toReceive.IsZero() {
				continue
			}
			fillBid(p, toSell, toReceive)
			adjustOwed(marketId, toReceive, true)
			if p.TotalCollateral.IsZero() {
				markLevel(marketId, isYes, false, level.PriceBps, false)
			}
			collateralOut = math.Add(collateralOut, toReceive)
			remaining = math.Sub(remaining, toSell)
			levelsFilled++
			chain.Emit("BidFilled", "marketId", marketId, "priceBps",
				math.FormatI64(level.PriceBps), "shares", toSell.String(),
				"collateral", toReceive.String())
		}
	}

	sharesUsed := math.Sub(sharesIn, remaining)
	if !sharesUsed.IsZero() {
		shares.Move(cross(cur), callerAddr(), thisAddr(), tokenId(marketId, isYes), sharesUsed)
	}
	if !collateralOut.IsZero() {
		sendCoins(cur, to, collateralOut)
	}
	if !minCollateralOut.IsZero() && collateralOut.Lt(minCollateralOut) {
		errors.Fail(errors.State, "insufficient collateral from the book")
	}
	requireBacked(marketId)
	return collateralOut, sharesUsed, levelsFilled
}
