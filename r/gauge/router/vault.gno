package router

import (
	"gno.land/p/gauge/errors"
	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
)

// Units identify a deposit side, not a promise to deliver one token. Each
// basket retains ownership of both the output of a rebalance and the proceeds
// when that output is sold. Both baskets' inventory remains available to trade.
type vaultBasket struct {
	yes, no   *uint256.Uint
	units     *uint256.Uint
	holders   *avl.Tree     // address -> true, for the transition from one holder to two
	index     *uint256.Uint // cumulative collateral per unit, scaled by indexScale
	unclaimed *uint256.Uint // collateral not yet moved to a provider's pending balance
	closed    bool          // sold out and replaced; its tokens wait for their holders
}

// maxUnitsPerToken marks a basket as sold out. Units are minted pro rata, so a
// refill of a basket that was sold down to a few tokens multiplies its units by
// the refill over the remainder. Repeated, that growth makes a whole sale add
// nothing to the proceeds index and finally overflows the units. A deposit into a
// basket with more units than this many times its tokens therefore opens a fresh
// basket instead, and the holders of the old one keep its remaining tokens.
const maxUnitsPerToken = 1_000_000

// indexScale is 2^128, the fixed point of the proceeds index. Shares are backed
// one to one by int64 coin amounts, so a basket holds fewer than 2^64 YES and NO
// tokens together. A deposit joins a basket with at most maxUnitsPerToken units
// per token and mints at most 9,999 times that rate, the price bound of a mixed
// basket, and units grow only on a deposit. A basket therefore has fewer than
// 2^64 * 10^10 < 2^98 units, and a sale loses less than 2^-30 of a token to the
// truncation of the index.
func indexScale() *uint256.Uint {
	return new(uint256.Uint).Lsh(uint256.One(), 128)
}

func newBasket() *vaultBasket {
	return &vaultBasket{yes: zero(), no: zero(), units: zero(), holders: avl.NewTree(),
		index: zero(), unclaimed: zero()}
}

func (b *vaultBasket) empty() bool {
	return b.yes.IsZero() && b.no.IsZero()
}

func (b *vaultBasket) soldOut() bool {
	tokens := math.Add(b.yes, b.no)
	return !b.units.IsZero() && math.Mul(tokens, math.I64(maxUnitsPerToken)).Lt(b.units)
}

func (b *vaultBasket) assets(isYes bool) *uint256.Uint {
	if isYes {
		return b.yes
	}
	return b.no
}

func (b *vaultBasket) add(isYes bool, amount *uint256.Uint) {
	if isYes {
		b.yes = math.Add(b.yes, amount)
	} else {
		b.no = math.Add(b.no, amount)
	}
}

func (b *vaultBasket) accrue(amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	b.index = math.Add(b.index, math.MulDiv(amount, indexScale(), b.units))
	b.unclaimed = math.Add(b.unclaimed, amount)
}

type vaultStake struct {
	basket  *vaultBasket
	units   *uint256.Uint
	paidAt  *uint256.Uint
	pending *uint256.Uint
}

func newStake(b *vaultBasket) *vaultStake {
	return &vaultStake{basket: b, units: zero(), paidAt: b.index, pending: zero()}
}

func (s *vaultStake) earned() *uint256.Uint {
	if s.units.IsZero() {
		return zero()
	}
	// The last holder takes the remainder from integer division.
	if s.units.Eq(s.basket.units) {
		return s.basket.unclaimed.Clone()
	}
	return math.MulDiv(s.units, math.Sub(s.basket.index, s.paidAt), indexScale())
}

func (s *vaultStake) claimable() *uint256.Uint {
	return math.Add(s.pending, s.earned())
}

// Settle at the old unit count before every deposit, withdrawal or claim.
func (s *vaultStake) settle() *uint256.Uint {
	earned := s.earned()
	s.basket.unclaimed = math.Sub(s.basket.unclaimed, earned)
	s.pending = math.Add(s.pending, earned)
	s.paidAt = s.basket.index
	return earned
}

func (v *Vault) refreshInventory() {
	v.YesShares = math.Add(v.yes.yes, v.no.yes)
	v.NoShares = math.Add(v.yes.no, v.no.no)
}

// A deposit buys units at the value of the remaining inventory. For a mixed
// basket use the same YES price as the router, keeping basis points in both
// numerator and denominator to avoid rounding individual token values.
func (b *vaultBasket) unitsFor(marketId string, isYes bool, amount *uint256.Uint) *uint256.Uint {
	if b.units.IsZero() {
		return amount.Clone()
	}
	if b.assets(!isYes).IsZero() {
		return math.MulDiv(amount, b.units, b.assets(isYes))
	}
	price := ClampPrice(TwapPriceBps(marketId))
	if !isYes {
		price = math.BPS - price
	}
	value := math.Add(math.Mul(b.assets(isYes), math.I64(price)),
		math.Mul(b.assets(!isYes), math.I64(math.BPS-price)))
	return math.MulDiv(math.Mul(amount, math.I64(price)), b.units, value)
}

// deposit mints units for the receiver. When the receiver still holds units of a
// closed basket, the deposit returns their tokens first, so the stake can move to
// the open basket; the caller moves the returned tokens to the receiver.
func (v *Vault) deposit(marketId string, receiver address, isYes bool, amount *uint256.Uint) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	b := v.yes
	if !isYes {
		b = v.no
	}
	if b.soldOut() {
		v.close(b)
		b = newBasket()
		if isYes {
			v.yes = b
		} else {
			v.no = b
		}
	}
	minted := b.unitsFor(marketId, isYes, amount)
	if minted.IsZero() {
		errors.Fail(errors.Validation, "deposit below one vault unit")
	}
	p := getPosition(marketId, receiver)
	s := p.stake(isYes)
	s.settle()
	yesBack, noBack := zero(), zero()
	if s.basket != b {
		if !s.units.IsZero() {
			yesBack, noBack, _ = v.withdraw(s, receiver, s.units)
		}
		s.basket = b
		s.paidAt = b.index
	}
	if s.units.IsZero() {
		// Pay the sole incumbent's exact remainder before introducing another
		// holder. It must not become rounding dust for a later depositor.
		if b.holders.Size() == 1 {
			owner, _ := b.holders.GetByIndex(0)
			getPosition(marketId, address(owner)).stake(isYes).settle()
		}
		b.holders.Set(receiver.String(), true)
	}
	s.units = math.Add(s.units, minted)
	b.units = math.Add(b.units, minted)
	b.add(isYes, amount)
	v.refreshInventory()
	p.LastDeposit = nowUnix()
	return minted, yesBack, noBack
}

// close takes a sold-out basket off the books. Its holders withdraw its tokens
// later, and the vault counts them apart so that no sweep takes them.
func (v *Vault) close(b *vaultBasket) {
	b.closed = true
	v.closedYes = math.Add(v.closedYes, b.yes)
	v.closedNo = math.Add(v.closedNo, b.no)
}

// withdraw burns units of a stake and returns the YES and NO tokens they redeem
// together with the proceeds that settled into the stake's pending balance.
func (v *Vault) withdraw(s *vaultStake, holder address, units *uint256.Uint) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	yesOut, noOut := s.preview(units)
	earned := s.settle()
	b := s.basket
	b.yes = math.Sub(b.yes, yesOut)
	b.no = math.Sub(b.no, noOut)
	b.units = math.Sub(b.units, units)
	s.units = math.Sub(s.units, units)
	if s.units.IsZero() {
		b.holders.Remove(holder.String())
	}
	if b.closed {
		v.closedYes = math.Sub(v.closedYes, yesOut)
		v.closedNo = math.Sub(v.closedNo, noOut)
	}
	v.refreshInventory()
	return yesOut, noOut, earned
}

func (s *vaultStake) preview(units *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	if units.IsZero() || units.Gt(s.units) {
		errors.Fail(errors.State, "invalid vault withdrawal amount")
	}
	b := s.basket
	return math.MulDiv(units, b.yes, b.units), math.MulDiv(units, b.no, b.units)
}

// PreviewVaultWithdrawal returns the YES and NO tokens a provider would
// receive for the specified units, excluding separately claimable collateral.
func PreviewVaultWithdrawal(marketId string, user address, isYes bool, units *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	p := getPositionIfAny(marketId, user)
	if p == nil {
		errors.Fail(errors.State, "no vault position")
	}
	return p.stake(isYes).preview(units)
}

// consume allocates an inventory reduction pro rata across the two owners.
// Split the output by the quantities actually supplied, so both legs conserve
// their exact totals even when only a few tokens move.
func (v *Vault) consume(isYes bool, amount, output *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	available := v.YesShares
	if !isYes {
		available = v.NoShares
	}
	fromYes := math.MulDiv(amount, v.yes.assets(isYes), available)
	fromNo := math.Sub(amount, fromYes)
	if isYes {
		v.yes.yes = math.Sub(v.yes.yes, fromYes)
		v.no.yes = math.Sub(v.no.yes, fromNo)
	} else {
		v.yes.no = math.Sub(v.yes.no, fromYes)
		v.no.no = math.Sub(v.no.no, fromNo)
	}
	toYes := math.MulDiv(output, fromYes, amount)
	return toYes, math.Sub(output, toYes)
}

func (v *Vault) sell(isYes bool, amount, collateral *uint256.Uint) {
	toYes, toNo := v.consume(isYes, amount, collateral)
	v.yes.accrue(toYes)
	v.no.accrue(toNo)
	v.refreshInventory()
}

func (v *Vault) rebalance(sellYes bool, amount, out *uint256.Uint) {
	toYes, toNo := v.consume(sellYes, amount, out)
	v.yes.add(!sellYes, toYes)
	v.no.add(!sellYes, toNo)
	v.refreshInventory()
}
