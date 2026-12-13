package orderbook

import (
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// A level carries its fractional invoice in ten-thousandths of a coin. The
// maker receives ceil(total shares * price / Bps) at an ask, and spends
// floor(total shares * price / Bps) at a bid. Only the difference from what
// has already been paid changes hands. Remainders belong to the current
// cycle, not to a taker, and never move to the next cycle.
//
// For asks the carry is a credit against the next purchase; for bids it is
// the unpaid part of the price. Both start at zero and stay below Bps.
func askInvoice(shares *uint256.Uint, price, credit int64) (*uint256.Uint, int64) {
	n := math.Mul(shares, math.I64(price))
	adjusted := math.Add(n, math.I64(Bps-1-credit))
	return math.Div(adjusted, math.I64(Bps)), Bps - 1 - math.ToInt64(math.Mod(adjusted, math.I64(Bps)))
}

func bidInvoice(shares *uint256.Uint, price, unpaid int64) (*uint256.Uint, int64) {
	n := math.Add(math.Mul(shares, math.I64(price)), math.I64(unpaid))
	return math.Div(n, math.I64(Bps)), math.ToInt64(math.Mod(n, math.I64(Bps)))
}

// askLot takes the largest affordable quantity. Always cap a caller's ceiling
// by the actual book before multiplying. A fill may not transfer free shares.
func askLot(depth, budget *uint256.Uint, price, credit int64) (*uint256.Uint, *uint256.Uint) {
	if budget.IsZero() || depth.IsZero() {
		return zero(), zero()
	}
	cost, _ := askInvoice(depth, price, credit)
	if cost.IsZero() {
		return zero(), zero()
	}
	if cost.Lte(budget) {
		return depth.Clone(), cost
	}
	// ceil((q*price-credit)/Bps) <= budget iff q*price <= budget*Bps+credit.
	available := math.Add(math.Mul(budget, math.I64(Bps)), math.I64(credit))
	q := math.Div(available, math.I64(price))
	cost, _ = askInvoice(q, price, credit)
	return q, cost
}

// bidLot stops at the first share that exhausts the available collateral.
// No extra shares may be sold for the same final coin after depletion.
func bidLot(depth, offered *uint256.Uint, price, unpaid int64) (*uint256.Uint, *uint256.Uint) {
	if offered.IsZero() || depth.IsZero() {
		return zero(), zero()
	}
	needed := math.Sub(math.Mul(depth, math.I64(Bps)), math.I64(unpaid))
	capacity := math.Div(math.Add(needed, math.I64(price-1)), math.I64(price))
	q := math.Min(offered, capacity)
	paid, _ := bidInvoice(q, price, unpaid)
	if paid.IsZero() {
		return zero(), zero()
	}
	return q, paid
}
