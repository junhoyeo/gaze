package router

import (
	"gno.land/p/gauge/errors"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// The vault of a market has two sides, YES and NO, each a vaultSide of
// vaultside.gno. A provider's units on a side are its compounded deposit, in
// whole shares of that side; the side records it in fine units.

func (v *Vault) side(isYes bool) *vaultSide {
	if isYes {
		return v.yes
	}
	return v.no
}

// hasDeposits reports whether either side has a deposit.
func (v *Vault) hasDeposits() bool {
	return v.yes.deposits > 0 || v.no.deposits > 0
}

func (p *Position) stake(isYes bool) *sideStake {
	if isYes {
		return p.yes
	}
	return p.no
}

// hasPosition reports whether the position has a deposit or pending
// collateral on either side.
func (p *Position) hasPosition() bool {
	return !p.yes.amount.IsZero() || !p.no.amount.IsZero() ||
		!p.yes.pending.IsZero() || !p.no.pending.IsZero()
}

// claimable returns the stake's settled collateral plus the gain since its
// snapshot that it has not claimed yet.
func (v *vaultSide) claimable(st *sideStake) *uint256.Uint {
	return math.Add(st.pending, v.gain(st))
}

// PreviewVaultWithdrawal returns the YES and NO tokens a provider would
// receive for a withdrawal of units on one side: at most its compounded
// deposit in that side's token, and zero of the other token. Collateral is
// claimed separately.
func PreviewVaultWithdrawal(marketId string, user address, isYes bool, units *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	p := getPositionIfAny(marketId, user)
	if p == nil {
		errors.Fail(errors.State, "no vault position")
	}
	out := math.Min(units, getVault(marketId).side(isYes).compounded(p.stake(isYes)))
	if isYes {
		return out, zero()
	}
	return zero(), out
}

// invariantOk checks the vault books of a market. On each side P is in
// [10^27, 10^36], the deposit count matches the stakes with a recorded
// deposit, and the compounded deposits sum to at most owned = D * F - U, which
// is at most D * F.
func invariantOk(marketId string) bool {
	v := getVault(marketId)
	return sideOk(marketId, v.yes, true) && sideOk(marketId, v.no, false)
}

func sideOk(marketId string, s *vaultSide, isYes bool) bool {
	if s.product.Lt(sideMinP()) || s.product.Gt(sidePrecision()) {
		return false
	}
	sum := zero()
	n := 0
	// Position keys are "marketId/user", and '0' follows '/'.
	positions.Iterate(marketId+"/", marketId+"0", func(_ string, value any) bool {
		st := value.(*Position).stake(isYes)
		if !st.amount.IsZero() {
			n++
		}
		sum = math.Add(sum, s.compoundedFine(st))
		return false
	})
	return n == s.deposits && s.unowned.Lte(math.Mul(s.total, sideFine())) && sum.Lte(s.owned())
}
