// Product-sum accounting for one side of a bootstrap vault.
//
// The product-sum method follows "Scalable Reward Distribution with
// Compounding Stakes" (Liquity, 2020) and Liquity v1 StabilityPool.sol (MIT
// License, https://github.com/liquity/dev). The parameters (P starting at
// 10^36, rescaling by 10^9, and a floor of one share per side with deposits)
// are our design choices; Liquity v2 also uses them. This code was written from
// docs/VAULT-SPEC.md without reference to the Liquity v2 source. The process is
// recorded in docs/CLEAN-ROOM.md.

package router

import (
	"gno.land/p/gauge/errors"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// sideMaxScaleGap is the largest scale difference at which a deposit still
// reads a compounded value; older deposits read zero.
const sideMaxScaleGap = 8

// sidePrecision is the starting value of P, 10^36.
func sidePrecision() *uint256.Uint {
	return math.ParseDecimal("1000000000000000000000000000000000000")
}

// sideMinP is the value below which a sale rescales P, 10^27.
func sideMinP() *uint256.Uint {
	return math.ParseDecimal("1000000000000000000000000000")
}

// sideFine is F = 10^36, the fine units per share in which deposits are
// recorded, so settling a deposit never cuts it to whole shares.
func sideFine() *uint256.Uint {
	return math.ParseDecimal("1000000000000000000000000000000000000")
}

// sideScaleFactor is the factor of one rescaling, 10^9.
func sideScaleFactor() *uint256.Uint {
	return math.I64(1_000_000_000)
}

// pow10x9 returns 10^(9k).
func pow10x9(k uint64) *uint256.Uint {
	out := uint256.One()
	for i := uint64(0); i < k; i++ {
		out = math.Mul(out, sideScaleFactor())
	}
	return out
}

// vaultSide is one side (YES or NO) of a vault: a pool of one share token whose
// depositors lose shares to sales and earn the collateral paid for them.
type vaultSide struct {
	total      *uint256.Uint   // D, the shares the side holds
	product    *uint256.Uint   // P
	scale      uint64          // current scale
	sums       []*uint256.Uint // S per scale, indexed by scale
	collateral *uint256.Uint   // collateral received and not yet moved to a depositor's pending
	deposits   int             // stakes with a nonzero recorded deposit
	unowned    *uint256.Uint   // U, a lower bound of the shares in D that no deposit owns, in fine units
}

// sideStake is one depositor's position on a side.
type sideStake struct {
	amount  *uint256.Uint // d, the deposit when the snapshots were taken, in fine units
	product *uint256.Uint // P_t
	sum     *uint256.Uint // S_t, S[scale_t] at the snapshot
	scale   uint64        // scale_t
	pending *uint256.Uint // settled collateral not yet paid out
	claimed *uint256.Uint // collateral already claimed out of the gain since the snapshot
}

func newVaultSide() *vaultSide {
	return &vaultSide{total: zero(), product: sidePrecision(), sums: []*uint256.Uint{zero()},
		collateral: zero(), unowned: zero()}
}

func newSideStake() *sideStake {
	return &sideStake{amount: zero(), product: sidePrecision(), sum: zero(), pending: zero(), claimed: zero()}
}

// sumAt returns S for scale k, zero for a scale the side has not reached.
func (v *vaultSide) sumAt(k uint64) *uint256.Uint {
	if k >= uint64(len(v.sums)) {
		return zero()
	}
	return v.sums[k]
}

// forSale returns the shares a sale may take: all but one while the side has a
// deposit, none otherwise.
func (v *vaultSide) forSale() *uint256.Uint {
	if v.deposits == 0 || v.total.IsZero() {
		return zero()
	}
	return math.Sub(v.total, uint256.One())
}

// addGain adds ds to S of the current scale and holds e for the depositors.
func (v *vaultSide) addGain(e, ds *uint256.Uint) {
	v.sums[v.scale] = math.Add(v.sums[v.scale], ds)
	v.collateral = math.Add(v.collateral, e)
}

// sale records q shares leaving the side and e collateral arriving for them.
func (v *vaultSide) sale(q, e *uint256.Uint) {
	if q.IsZero() {
		errors.Fail(errors.Validation, "vault sale of zero shares")
	}
	if q.Gt(v.forSale()) {
		errors.Fail(errors.Validation, "vault sale exceeds the shares for sale")
	}
	v.addGain(e, math.MulDiv(v.product, e, v.total))
	num := math.Mul(v.product, math.Sub(v.total, q))
	for math.Div(num, v.total).Lt(sideMinP()) {
		num = math.Mul(num, sideScaleFactor())
		v.scale++
		v.sums = append(v.sums, zero())
	}
	v.product = math.Div(num, v.total)
	if v.product.IsZero() {
		errors.Fail(errors.State, "vault product reached zero")
	}
	v.unowned = math.MulDiv(v.unowned, math.Sub(v.total, q), v.total)
	v.total = math.Sub(v.total, q)
}

// sideMinOwned is the participation floor of a gain-only event, 10^18 fine
// units (10^-18 share). It keeps P * E * F / owned below 2^243 and the part of
// E that rounding leaves unallocated below the bound of VAULT-SPEC 3.8.
func sideMinOwned() *uint256.Uint {
	return math.I64(1_000_000_000_000_000_000)
}

// takesGains reports whether the side can take a gain-only event: it has a
// deposit and its deposits own at least the participation floor.
func (v *vaultSide) takesGains() bool {
	return v.deposits > 0 && v.owned().Gte(sideMinOwned())
}

// gainOnly records e collateral arriving with no shares leaving. It divides by
// the owned inventory, so the whole of e goes to the deposits up to rounding.
// A side without deposits, or whose deposits own less than the participation
// floor, takes no gains.
func (v *vaultSide) gainOnly(e *uint256.Uint) {
	if !v.takesGains() {
		errors.Fail(errors.Validation, "vault gain on a side below the participation floor")
	}
	v.addGain(e, math.MulDiv(math.Mul(v.product, e), sideFine(), v.owned()))
}

// compounded returns the stake's current deposit in whole shares.
func (v *vaultSide) compounded(st *sideStake) *uint256.Uint {
	return math.Div(v.compoundedFine(st), sideFine())
}

// compoundedFine returns the stake's current deposit in fine units.
func (v *vaultSide) compoundedFine(st *sideStake) *uint256.Uint {
	if st.amount.IsZero() {
		return zero()
	}
	k := v.scale - st.scale
	if k > sideMaxScaleGap {
		return zero()
	}
	return math.Div(math.MulDiv(st.amount, v.product, st.product), pow10x9(k))
}

// gainSum returns G of the stake: the growth of S at its snapshot scale plus
// S of each of the next sideMaxScaleGap scales, divided by 10^9 per scale. It
// covers every scale in which the deposit can still hold shares.
func (v *vaultSide) gainSum(st *sideStake) *uint256.Uint {
	g := math.Sub(v.sumAt(st.scale), st.sum)
	for j := uint64(1); j <= sideMaxScaleGap; j++ {
		g = math.Add(g, math.Div(v.sumAt(st.scale+j), pow10x9(j)))
	}
	return g
}

// gain returns the collateral the stake earned since its snapshot and has not
// claimed yet, capped at the collateral the side holds for depositors.
func (v *vaultSide) gain(st *sideStake) *uint256.Uint {
	if st.amount.IsZero() {
		return zero()
	}
	earned := math.MulDiv(st.amount, v.gainSum(st), math.Mul(st.product, sideFine()))
	return math.Min(math.Sub(earned, st.claimed), v.collateral)
}

// settle moves the stake's unclaimed gain to pending, sets its deposit to the
// compounded value and takes fresh snapshots. Deposits and withdrawals settle;
// claims do not.
func (v *vaultSide) settle(st *sideStake) {
	g := v.gain(st)
	st.pending = math.Add(st.pending, g)
	v.collateral = math.Sub(v.collateral, g)
	st.amount = v.compoundedFine(st)
	st.product = v.product.Clone()
	st.sum = v.sums[v.scale].Clone()
	st.scale = v.scale
	st.claimed = zero()
}

// claim moves the stake's unclaimed gain to pending and records it as claimed.
// The deposit, its snapshots and the side stay as they are, so the time of a
// claim changes no later payout, and a claim never removes a deposit.
func (v *vaultSide) claim(st *sideStake) {
	g := v.gain(st)
	st.pending = math.Add(st.pending, g)
	st.claimed = math.Add(st.claimed, g)
	v.collateral = math.Sub(v.collateral, g)
}

// finish updates the deposit count after a settle and a change of the stake,
// and resets the side when its last deposit leaves.
func (v *vaultSide) finish(st *sideStake, wasActive bool) {
	active := !st.amount.IsZero()
	if active && !wasActive {
		v.deposits++
	}
	if wasActive && !active {
		v.deposits--
		if v.deposits == 0 {
			v.reset()
		}
	}
}

// reset restarts P, the scale and S. Shares left in D and collateral left in
// the side are rounding dust that nobody owns, so U becomes D in fine units.
func (v *vaultSide) reset() {
	v.product = sidePrecision()
	v.scale = 0
	v.sums = []*uint256.Uint{zero()}
	v.unowned = math.Mul(v.total, sideFine())
}

// owned returns D * F - U, the inventory that deposits own, in fine units. It is
// at least the sum of the deposits' compounded values.
func (v *vaultSide) owned() *uint256.Uint {
	return math.Sub(math.Mul(v.total, sideFine()), v.unowned)
}

// deposit settles the stake and adds amount shares to it and to the side.
func (v *vaultSide) deposit(st *sideStake, amount *uint256.Uint) {
	wasActive := !st.amount.IsZero()
	v.settle(st)
	st.amount = math.Add(st.amount, math.Mul(amount, sideFine()))
	v.total = math.Add(v.total, amount)
	v.finish(st, wasActive)
}

// withdraw settles the stake and removes up to amount whole shares from it and
// from the side. It returns the shares removed, at most the deposit's whole
// shares. A withdrawal of every whole share removes the deposit, and the
// fraction of a share it leaves behind becomes ownerless inventory.
func (v *vaultSide) withdraw(st *sideStake, amount *uint256.Uint) *uint256.Uint {
	wasActive := !st.amount.IsZero()
	v.settle(st)
	whole := math.Div(st.amount, sideFine())
	out := math.Min(amount, whole)
	st.amount = math.Sub(st.amount, math.Mul(out, sideFine()))
	if out.Eq(whole) {
		v.unowned = math.Add(v.unowned, st.amount)
		st.amount = zero()
	}
	v.total = math.Sub(v.total, out)
	v.finish(st, wasActive)
	return out
}
