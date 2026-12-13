package orderbook

import (
	"strconv"

	"gno.land/p/gauge/errors"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// Level accounting.
//
// A fill takes the same fraction of every position of a level, and pays every
// position the same fraction of what the taker gave. The inventory is what
// providers put in (shares for an ask level, collateral for a bid level), and
// the payout is what fills give them (collateral for an ask level, shares for a
// bid level).
//
// A level runs in cycles. A cycle starts when an empty level takes a deposit
// and ends when its inventory reaches zero, by a fill or by the last
// withdrawal. The next deposit starts a new cycle at once, so a filled level
// never waits for its old providers. A position of an ended cycle is dormant:
// it holds no inventory, and its payout is fixed by the cycle's final sums.
//
// Within a cycle the product P is the part of a deposit that the fills since
// the start of the cycle left: a fill of q out of D multiplies it by (D-q)/D.
// The sum S adds, per fill, the payout per unit of inventory times P. A
// position records its deposit d with the P and S of that moment, so it holds
// d*P/P_d and has earned d*(S-S_d)/P_d. P starts at 10^36; when a fill takes it
// below 10^27 it is multiplied by 10^9 and the scale of the cycle grows, which
// keeps its precision under any number of partial fills. S is kept per scale.
//
// Rounding. Invoices round once per cycle (invoice.gno). Every amount a provider receives rounds
// down: P and S round down, and a position reads its inventory and its payout
// rounded down. Deposits and payouts are kept in fine units (10^18 per unit),
// so settling a position loses at most one fine unit. Payouts are paid in whole
// units; the fraction stays with the position while it is in the cycle.
//
// Leftovers. What rounding keeps from the positions stays with the cycle. The
// only provider of the current cycle owns all of the level's inventory and
// every payout of the cycle that no other position was credited. A position
// that leaves a cycle gives back its fraction of a payout unit and leaves its
// fraction of an inventory unit in the level. The last position of an ended
// cycle takes the cycle's payout that no position was credited. So once every
// position of a cycle has left it and claimed, the cycle has paid out exactly
// what its takers gave.

// maxScaleGap is the largest number of scales a position reads past its own.
// Past that gap a position holds less than one fine unit of any deposit below
// 10^54 units, so it reads zero.
const maxScaleGap = 8

// fineUnit is the number of fine units per unit of inventory or payout, 10^18.
func fineUnit() *uint256.Uint {
	return math.I64(1_000_000_000_000_000_000)
}

// scaleFactor is the factor of one rescaling, 10^9.
func scaleFactor() *uint256.Uint {
	return math.I64(1_000_000_000)
}

// startProduct is P at the start of a cycle, 10^36.
func startProduct() *uint256.Uint {
	return math.Mul(fineUnit(), fineUnit())
}

// minProduct is the value below which a fill rescales P, 10^27.
func minProduct() *uint256.Uint {
	return math.Mul(fineUnit(), scaleFactor())
}

// scalePower returns 10^(9k).
func scalePower(k int) *uint256.Uint {
	out := uint256.One()
	for i := 0; i < k; i++ {
		out = math.Mul(out, scaleFactor())
	}
	return out
}

// levelAccount is the accounting that an ask pool and a bid pool share.
type levelAccount struct {
	Id            string          // the pool id, which keys the ended cycles
	Inventory     *uint256.Uint   // D, the inventory left for takers
	Earned        *uint256.Uint   // payout of every fill so far
	Claimed       *uint256.Uint   // payout paid to providers so far
	Cycle         int             // number of the current cycle
	Remainder     int64           // ask credit or bid remainder in 1/Bps of a coin
	Providers     int             // positions of the current cycle with a deposit
	Product       *uint256.Uint   // P
	Scale         int             // rescalings in the current cycle
	Sums          []*uint256.Uint // S per scale of the current cycle
	CycleEarned   *uint256.Uint   // payout of the fills of the current cycle
	CycleCredited *uint256.Uint   // the part of it credited to positions, in fine units

	ReservedInventory *uint256.Uint // inventory closed cycles left that no position owns
	ReservedPayout    *uint256.Uint // payout of closed cycles no position was credited, in fine units
}

// endedCycle keeps what the dormant positions of an ended cycle still read.
type endedCycle struct {
	Sums     []*uint256.Uint // final S per scale
	Open     int             // positions that have not settled the cycle yet
	Earned   *uint256.Uint   // payout of the cycle's fills
	Credited *uint256.Uint   // the part of it credited to positions, in fine units
}

// position is one provider's position at a level.
type position struct {
	Amount  *uint256.Uint // d, the deposit at the snapshot, in fine units
	Product *uint256.Uint // P at the snapshot
	Sum     *uint256.Uint // S of the snapshot's scale at the snapshot
	Scale   int           // scale of the snapshot
	Cycle   int           // cycle of the snapshot
	Taken   *uint256.Uint // gain since the snapshot already credited, in fine units
	Accrued *uint256.Uint // payout credited and not paid yet, in fine units
	Paid    *uint256.Uint // payout paid to the provider, in whole units
}

func cycleKey(poolId string, cycle int) string {
	s := strconv.Itoa(cycle)
	for len(s) < 10 {
		s = "0" + s
	}
	return poolId + "/" + s
}

func newLevelAccount(poolId string) *levelAccount {
	a := &levelAccount{Id: poolId, Inventory: zero(), Earned: zero(), Claimed: zero(),
		ReservedInventory: zero(), ReservedPayout: zero()}
	a.startCycle()
	return a
}

// startCycle moves the level to a new cycle with no positions.
func (a *levelAccount) startCycle() {
	a.Cycle++
	a.Remainder = 0
	a.Providers = 0
	a.Product = startProduct()
	a.Scale = 0
	a.Sums = []*uint256.Uint{zero()}
	a.CycleEarned = zero()
	a.CycleCredited = zero()
}

// endCycle closes a cycle whose inventory reached zero while positions are
// still in it. They become dormant and read the record kept here.
func (a *levelAccount) endCycle() {
	ended.Set(cycleKey(a.Id, a.Cycle), &endedCycle{Sums: a.Sums, Open: a.Providers,
		Earned: a.CycleEarned, Credited: a.CycleCredited})
	a.startCycle()
}

// fill takes q of the inventory from every position in proportion and
// distributes the payout c over them.
func (a *levelAccount) fill(q, c *uint256.Uint) {
	if a.Providers == 0 || q.IsZero() || q.Gt(a.Inventory) {
		errors.Fail(errors.State, "level cannot fill this amount")
	}
	a.Sums[a.Scale] = math.Add(a.Sums[a.Scale], math.MulDiv(c, a.Product, a.Inventory))
	a.Earned = math.Add(a.Earned, c)
	a.CycleEarned = math.Add(a.CycleEarned, c)
	rest := math.Sub(a.Inventory, q)
	if rest.IsZero() {
		a.Inventory = rest
		a.endCycle()
		return
	}
	num := math.Mul(a.Product, rest)
	next := math.Div(num, a.Inventory)
	for next.Lt(minProduct()) {
		num = math.Mul(num, scaleFactor())
		next = math.Div(num, a.Inventory)
		a.Scale++
		a.Sums = append(a.Sums, zero())
	}
	a.Product = next
	a.Inventory = rest
}

func newPosition() *position {
	return &position{Amount: zero(), Product: startProduct(), Sum: zero(), Taken: zero(),
		Accrued: zero(), Paid: zero()}
}

// current reports whether the position holds a deposit of the current cycle.
func (a *levelAccount) current(u *position) bool {
	return !u.Amount.IsZero() && u.Cycle == a.Cycle
}

// dormant reports whether the position holds a deposit of an ended cycle.
func (a *levelAccount) dormant(u *position) bool {
	return !u.Amount.IsZero() && u.Cycle != a.Cycle
}

func (a *levelAccount) endedOf(u *position) *endedCycle {
	v := ended.Get(cycleKey(a.Id, u.Cycle))
	if v == nil {
		errors.Fail(errors.State, "ended cycle record is missing")
	}
	return v.(*endedCycle)
}

// gain returns the payout the position earned since its snapshot, in fine
// units: d times the growth of S over the scales it can still hold, over P_d.
func (a *levelAccount) gain(u *position) *uint256.Uint {
	if u.Amount.IsZero() {
		return zero()
	}
	sums := a.Sums
	if u.Cycle != a.Cycle {
		sums = a.endedOf(u).Sums
	}
	growth := math.Sub(sums[u.Scale], u.Sum)
	for j := 1; j <= maxScaleGap && u.Scale+j < len(sums); j++ {
		growth = math.Add(growth, math.Div(sums[u.Scale+j], scalePower(j)))
	}
	return math.MulDiv(u.Amount, growth, u.Product)
}

// remaining returns the inventory the position holds, in fine units.
func (a *levelAccount) remaining(u *position) *uint256.Uint {
	if !a.current(u) {
		return zero()
	}
	gap := a.Scale - u.Scale
	if gap > maxScaleGap {
		return zero()
	}
	return math.Div(math.MulDiv(u.Amount, a.Product, u.Product), scalePower(gap))
}

// withdrawable returns the whole units of inventory the position can take out.
func (a *levelAccount) withdrawable(u *position) *uint256.Uint {
	return math.Div(a.remaining(u), fineUnit())
}

// credit moves the gain since the position's last credit to its accrued payout
// and counts it against the position's cycle.
func (a *levelAccount) credit(u *position) {
	if u.Amount.IsZero() {
		return
	}
	g := math.Sub(a.gain(u), u.Taken)
	u.Taken = math.Add(u.Taken, g)
	u.Accrued = math.Add(u.Accrued, g)
	if u.Cycle != a.Cycle {
		rec := a.endedOf(u)
		rec.Credited = math.Add(rec.Credited, g)
		return
	}
	a.CycleCredited = math.Add(a.CycleCredited, g)
}

// unallocated returns the payout of the current cycle that no position was
// credited, in fine units.
func (a *levelAccount) unallocated() *uint256.Uint {
	return math.Sub(math.Mul(a.CycleEarned, fineUnit()), a.CycleCredited)
}

// settleEnded credits a dormant position its payout and removes it from its
// ended cycle. When the last position has done so, the cycle's payout that no
// position was credited becomes reserved and the record is dropped.
func (a *levelAccount) settleEnded(u *position) {
	a.credit(u)
	rec := a.endedOf(u)
	rec.Open--
	if rec.Open == 0 {
		a.ReservedPayout = math.Add(a.ReservedPayout,
			math.Sub(math.Mul(rec.Earned, fineUnit()), rec.Credited))
		ended.Remove(cycleKey(a.Id, u.Cycle))
	}
	u.Amount = zero()
	u.Taken = zero()
}

// snapshot records amount as the position's deposit at the current state.
func (a *levelAccount) snapshot(u *position, amount *uint256.Uint) {
	u.Amount = amount
	u.Product = a.Product.Clone()
	u.Sum = a.Sums[a.Scale].Clone()
	u.Scale = a.Scale
	u.Cycle = a.Cycle
	u.Taken = zero()
}

// settle credits the position's gain and records the inventory it holds as a
// new deposit at the current state. A dormant position leaves its ended cycle
// with no inventory.
func (a *levelAccount) settle(u *position) {
	if a.dormant(u) {
		a.settleEnded(u)
	}
	if !a.current(u) {
		a.snapshot(u, zero())
		return
	}
	a.credit(u)
	left := a.remaining(u)
	a.snapshot(u, left)
	if left.IsZero() {
		a.leave(u)
	}
}

// leave removes a credited position from the current cycle. Its fraction of a
// payout unit stays with it. When the last position leaves, the cycle closes.
func (a *levelAccount) leave(u *position) {
	u.Amount = zero()
	a.Providers--
	if a.Providers == 0 {
		a.close()
	}
}

// close ends a cycle that no position is left in. What rounding kept from its
// positions becomes reserved: the inventory still in the level and the payout
// no position was credited. The realm keeps both, and no position takes them,
// so the level can start a new cycle right away.
func (a *levelAccount) close() {
	a.ReservedInventory = math.Add(a.ReservedInventory, a.Inventory)
	a.ReservedPayout = math.Add(a.ReservedPayout, a.unallocated())
	a.Inventory = zero()
	a.startCycle()
}

// deposit adds amount units of inventory to the position.
func (a *levelAccount) deposit(u *position, amount *uint256.Uint) {
	a.settle(u)
	if u.Amount.IsZero() {
		a.Providers++
	}
	u.Amount = math.Add(u.Amount, math.Mul(amount, fineUnit()))
	a.Inventory = math.Add(a.Inventory, amount)
}

// withdraw takes amount whole units of inventory out of the position, or every
// whole unit for zero, and returns the units taken. Taking every whole unit
// removes the position from the cycle, and its fraction of a unit stays in the
// level. label names the inventory in the errors.
func (a *levelAccount) withdraw(u *position, amount *uint256.Uint, label string) *uint256.Uint {
	a.settle(u)
	whole := math.Div(u.Amount, fineUnit())
	if whole.IsZero() {
		errors.Fail(errors.State, "no "+label+" to withdraw")
	}
	out := whole
	if !amount.IsZero() {
		out = amount.Clone()
	}
	if out.Gt(whole) {
		errors.Fail(errors.Transfer, "withdrawal exceeds the withdrawable "+label)
	}
	a.Inventory = math.Sub(a.Inventory, out)
	if out.Eq(whole) {
		a.leave(u)
	} else {
		u.Amount = math.Sub(u.Amount, math.Mul(out, fineUnit()))
	}
	// Positions whose share of the level rounded to nothing may remain when the
	// last whole unit leaves; they become dormant like after a fill.
	if a.Inventory.IsZero() && a.Providers > 0 {
		a.endCycle()
	}
	return out
}

// claim credits the position's gain and pays its whole units of accrued
// payout. A dormant position also leaves its ended cycle. Claims take no
// snapshot, so when a provider claims never changes what it receives.
func (a *levelAccount) claim(u *position) *uint256.Uint {
	if a.dormant(u) {
		a.settleEnded(u)
	} else {
		a.credit(u)
	}
	return a.pay(u)
}

// exit closes a position that holds no whole unit of inventory and pays its
// payout. label names the inventory in the errors.
func (a *levelAccount) exit(u *position, label string) *uint256.Uint {
	if !a.withdrawable(u).IsZero() {
		errors.Fail(errors.State, "position still holds "+label+" to withdraw")
	}
	if u.Amount.IsZero() && math.Div(u.Accrued, fineUnit()).IsZero() {
		errors.Fail(errors.State, "caller has no position")
	}
	if a.dormant(u) {
		a.settleEnded(u)
	} else if a.current(u) {
		a.credit(u)
		a.leave(u)
	}
	return a.pay(u)
}

// pay moves the whole units of the position's accrued payout out of the level.
func (a *levelAccount) pay(u *position) *uint256.Uint {
	out := math.Div(u.Accrued, fineUnit())
	if out.IsZero() {
		return out
	}
	u.Accrued = math.Sub(u.Accrued, math.Mul(out, fineUnit()))
	u.Paid = math.Add(u.Paid, out)
	a.Claimed = math.Add(a.Claimed, out)
	return out
}

// pending returns the whole units of payout a claim of the position would pay.
func (a *levelAccount) pending(u *position) *uint256.Uint {
	total := math.Add(u.Accrued, math.Sub(a.gain(u), u.Taken))
	return math.Div(total, fineUnit())
}

// units returns liquidity units for an inventory in fine units: the inventory
// measured at the start of the current cycle, or of its last rescaling.
func (a *levelAccount) units(inventory *uint256.Uint) *uint256.Uint {
	return math.MulDiv(inventory, startProduct(), math.Mul(a.Product, fineUnit()))
}
