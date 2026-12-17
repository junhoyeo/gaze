package pmrouter

import (
	"chain/runtime/unsafe"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/errors"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// RoutingOrders returns the opposite book in exact price/FIFO order. The
// limit counts listings, even expired ones. A true second result means the
// caller has not proved that the next price belongs to another venue.
func RoutingOrders(marketId string, isYes, isBuy bool, limit int) ([]string, bool) {
	if limit <= 0 || limit > MaxRouteScan {
		errors.Fail(errors.Validation, "invalid routing scan limit")
	}
	hashes := []string{}
	b := bookOf(marketId, isYes, !isBuy)
	if b == nil {
		return hashes, false
	}
	now := nowUnix()
	visited := 0
	b.Iterate("", "", func(key string, value any) bool {
		visited++
		o := value.(*Order)
		if now <= o.Deadline {
			hashes = append(hashes, o.Hash)
		}
		return visited == limit
	})
	return hashes, b.Size() > visited
}

// QuoteRoutingOrder returns the original price ratio (shares, collateral)
// and an executable fill (shares, collateral). An unfillable order has zero
// fill amounts. The budget is collateral for asks and shares for bids.
func QuoteRoutingOrder(hash string, left *uint256.Uint) (*uint256.Uint, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	o := getOrder(hash)
	q, payment := zero(), zero()
	if o.Active && nowUnix() <= o.Deadline && !left.IsZero() {
		q = fillableShares(o, left, !o.IsBuy)
		if !q.IsZero() {
			q, payment = fillAmounts(o, q)
		}
	}
	return o.Shares.Clone(), o.Collateral.Clone(), q, payment
}

// FillRoutingOrder settles one planned leg. Only the canonical router can
// prepay an ask by bank transfer. For a bid, fillOrder pulls shares from
// that same authenticated realm, never from a supplied taker address.
func FillRoutingOrder(cur realm, hash string, q, payment *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	if unsafe.PreviousRealm().PkgPath() != shares.RouterPath {
		errors.Fail(errors.Unauthorized, "caller is not the router")
	}
	errors.RequireAddress("to", to)
	o := getOrder(hash)
	if q.IsZero() || q.Gt(math.Sub(o.Shares, o.SharesFilled)) {
		errors.Fail(errors.Validation, "invalid routing quantity")
	}
	_, expected := fillAmounts(o, q)
	if !payment.Eq(expected) {
		errors.Fail(errors.State, "routing payment changed")
	}
	moved, paid, _ := fillOrder(cur, o, q, to, false)
	return moved, paid
}
