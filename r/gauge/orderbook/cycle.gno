package orderbook

import (
	"strconv"

	"gno.land/p/gauge/errors"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// Level accounting.
//
// A fill takes the same fraction of every position of a level and pays every
// position the same fraction of what the taker gave. The inventory is what
// providers put in (shares for an ask level, collateral for a bid level), and
// the payout is what fills give them (collateral for an ask level, shares for a
// bid level).
//
// A level runs in cycles. A cycle starts when an empty level takes a deposit
// and ends when its inventory reaches zero. The next deposit starts a new cycle
// at once, so a filled level never waits for its old providers. A position of
// an ended cycle is dormant: it holds no inventory, and its payout is fixed by
// the record of its cycle.
//
// A segment is the time between two deposits or withdrawals in a cycle.
// Fills change only the inventory D and the cycle's payout E. A position whose snapshot starts the current segment, with deposit
// d, holds d*D/D_s and has earned d*(E-E_s)/D_s, where D_s and E_s are the
// values at the start of the segment. Each reads with one rounding, so fills
// alone never cost a provider a unit.
//
// A deposit or a withdrawal folds the segment into the product P and the sum S:
// P becomes P*D/D_s, the part of a deposit the segment's fills left, and S
// grows by P*(E-E_s)/D_s, the payout per unit of deposit weighted by P. A
// position with snapshot P_d and S_d holds d*(P/P_d)*(D/D_s) and has earned
// d*(S-S_d)/P_d plus its part of the current segment. P starts at 10^45; below
// 10^36 it is multiplied by 10^9 and the scale grows, which keeps its
// precision under any number of partial fills and refills. S is kept per scale.
//
// Invoice carry resets at the beginning of a new cycle (invoice.gno).
// Rounding. Reading a position rounds down. Folding rounds P and S up, by less
// than one part in 10^36, so a deposit or a withdrawal never lowers what
// another position reads. Two caps keep the level solvent despite that: a position
// withdraws at most the inventory D, and a cycle never credits more payout than
// its fills paid. Deposits and payouts are kept in fine units (10^18 per unit),
// so settling a position loses at most one fine unit. Payouts are paid in whole
// units, and the fraction stays with the position. Claims take no snapshot and
// fold nothing, so when a provider claims never changes what it receives.
//
// Leftovers. A position that withdraws every whole unit leaves its fraction of
// a unit in the level. When the last position leaves a cycle, the inventory
// still in the level and the payout no position was credited become reserved:
// the realm keeps them, no position takes them, and the level starts a new
// cycle. The same happens to the uncredited payout of an ended cycle once its
// last dormant position has settled.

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

// minProduct is the value below which a fold rescales P, 10^36.
func minProduct() *uint256.Uint {
	return math.Mul(fineUnit(), fineUnit())
}

// startProduct is P at the start of a cycle, 10^45.
func startProduct() *uint256.Uint {
	return math.Mul(minProduct(), scaleFactor())
}

// scalePower returns 10^(9k).
func scalePower(k int) *uint256.Uint {
	out := uint256.One()
	for i := 0; i < k; i++ {
		out = math.Mul(out, scaleFactor())
	}
	return out
}

// cycleSums is what the positions of a cycle read their inventory and payout
// from: the sums per scale and the product at the start of the open segment,
// the segment's starting depth and payout, and the payout of the cycle so far.
// The scale is the index of the last sum.
type cycleSums struct {
	Sums          []*uint256.Uint
	Product       *uint256.Uint
	SegmentDepth  *uint256.Uint
	SegmentEarned *uint256.Uint
	Earned        *uint256.Uint
}

// levelAccount is the accounting that an ask pool and a bid pool share.
type levelAccount struct {
	Id                string        // the pool id, which keys the ended cycles
	Inventory         *uint256.Uint // D, the inventory left for takers
	Earned            *uint256.Uint // payout of every fill so far
	Claimed           *uint256.Uint // payout paid to providers so far
	Cycle             int           // number of the current cycle
	Remainder         int64         // ask credit or bid remainder in 1/Bps of a coin
	Providers         int           // positions of the current cycle with a deposit
	Live              *cycleSums    // the current cycle
	Credited          *uint256.Uint // payout of the current cycle credited to positions, in fine units
	ReservedInventory *uint256.Uint // inventory of closed cycles that no position owns
	ReservedPayout    *uint256.Uint // payout of closed cycles no position was credited, in fine units
}

// endedCycle keeps what the dormant positions of an ended cycle still read.
type endedCycle struct {
	Final    *cycleSums
	Open     int           // positions that have not settled the cycle yet
	Credited *uint256.Uint // payout credited to its positions, in fine units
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

func newPosition() *position {
	return &position{Amount: zero(), Product: startProduct(), Sum: zero(), Taken: zero(),
		Accrued: zero(), Paid: zero()}
}

func newCycleSums() *cycleSums {
	return &cycleSums{Sums: []*uint256.Uint{zero()}, Product: startProduct(),
		SegmentDepth: zero(), SegmentEarned: zero(), Earned: zero()}
}

func (s *cycleSums) scale() int {
	return len(s.Sums) - 1
}

// open starts a segment at depth.
func (s *cycleSums) open(depth *uint256.Uint) {
	s.SegmentDepth = depth.Clone()
	s.SegmentEarned = s.Earned.Clone()
}

// fold closes the open segment into P and S, rounding both up, and opens a new
// segment at depth, the inventory left by the segment's fills.
func (s *cycleSums) fold(depth *uint256.Uint) {
	if !s.Earned.Eq(s.SegmentEarned) {
		k := s.scale()
		s.Sums[k] = math.Add(s.Sums[k], math.MulDivUp(s.Product,
			math.Sub(s.Earned, s.SegmentEarned), s.SegmentDepth))
		num := math.Mul(s.Product, depth)
		next := math.MulDivUp(num, uint256.One(), s.SegmentDepth)
		for next.Lt(minProduct()) {
			num = math.Mul(num, scaleFactor())
			next = math.MulDivUp(num, uint256.One(), s.SegmentDepth)
			s.Sums = append(s.Sums, zero())
		}
		s.Product = next
	}
	s.open(depth)
}

// weighted returns d*(P/P_d) for the position over its scale gap, before the
// division by 10^(9*gap), and the gap. ok is false past maxScaleGap.
func (s *cycleSums) weighted(u *position) (*uint256.Uint, int, bool) {
	gap := s.scale() - u.Scale
	if gap > maxScaleGap {
		return zero(), gap, false
	}
	return math.MulDiv(u.Amount, s.Product, u.Product), gap, true
}

// holding returns the inventory the position holds at depth, in fine units.
func (s *cycleSums) holding(u *position, depth *uint256.Uint) *uint256.Uint {
	w, gap, ok := s.weighted(u)
	if !ok || s.SegmentDepth.IsZero() {
		return zero()
	}
	return math.Div(math.MulDiv(w, depth, s.SegmentDepth), scalePower(gap))
}

// gain returns the payout the position earned since its snapshot, in fine
// units: the folded sums over the scales it can still hold, then its part of
// the open segment. A position of the current scale reads the open segment
// with one rounding. A position of an earlier scale reads it as the sum it
// will be folded into, rounded the same way, so a fold never lowers its gain.
func (s *cycleSums) gain(u *position) *uint256.Uint {
	if u.Amount.IsZero() {
		return zero()
	}
	k := s.scale()
	gap := k - u.Scale
	g := math.Sub(s.Sums[u.Scale], u.Sum)
	for j := 1; j <= maxScaleGap && u.Scale+j <= k; j++ {
		g = math.Add(g, math.Div(s.Sums[u.Scale+j], scalePower(j)))
	}
	open := math.Sub(s.Earned, s.SegmentEarned)
	if gap == 0 {
		total := math.MulDiv(u.Amount, g, u.Product)
		if s.SegmentDepth.IsZero() {
			return total
		}
		w := math.MulDiv(u.Amount, s.Product, u.Product)
		return math.Add(total, math.MulDiv(w, open, s.SegmentDepth))
	}
	if gap <= maxScaleGap && !s.SegmentDepth.IsZero() {
		g = math.Add(g, math.Div(math.MulDiv(s.Product, open, s.SegmentDepth), scalePower(gap)))
	}
	return math.MulDiv(u.Amount, g, u.Product)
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
	a.Live = newCycleSums()
	a.Credited = zero()
}

// endCycle closes a cycle whose inventory reached zero while positions are
// still in it. They become dormant and read the record kept here.
func (a *levelAccount) endCycle() {
	ended.Set(cycleKey(a.Id, a.Cycle), &endedCycle{Final: a.Live, Open: a.Providers,
		Credited: a.Credited})
	a.startCycle()
}

// close ends a cycle that no position is left in. The inventory still in the
// level and the payout no position was credited become reserved.
func (a *levelAccount) close() {
	a.ReservedInventory = math.Add(a.ReservedInventory, a.Inventory)
	a.ReservedPayout = math.Add(a.ReservedPayout,
		math.Sub(math.Mul(a.Live.Earned, fineUnit()), a.Credited))
	a.Inventory = zero()
	a.startCycle()
}

// fill takes q of the inventory from every position in proportion and
// distributes the payout c over them.
func (a *levelAccount) fill(q, c *uint256.Uint) {
	if a.Providers == 0 || q.IsZero() || c.IsZero() || q.Gt(a.Inventory) {
		errors.Fail(errors.State, "level cannot fill this amount")
	}
	a.Inventory = math.Sub(a.Inventory, q)
	a.Earned = math.Add(a.Earned, c)
	a.Live.Earned = math.Add(a.Live.Earned, c)
	if a.Inventory.IsZero() {
		a.endCycle()
	}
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

// remaining returns the inventory the position holds, in fine units.
func (a *levelAccount) remaining(u *position) *uint256.Uint {
	if !a.current(u) {
		return zero()
	}
	return a.Live.holding(u, a.Inventory)
}

// withdrawable returns the whole units of inventory the position can take out,
// at most the level's inventory.
func (a *levelAccount) withdrawable(u *position) *uint256.Uint {
	return math.Min(math.Div(a.remaining(u), fineUnit()), a.Inventory)
}

// newGain returns the position's gain since its last credit, capped at the
// payout of its cycle that no position was credited yet, and the uncapped
// gain since its snapshot.
func (a *levelAccount) newGain(u *position) (*uint256.Uint, *uint256.Uint) {
	if u.Amount.IsZero() {
		return zero(), u.Taken
	}
	sums, credited := a.Live, a.Credited
	if u.Cycle != a.Cycle {
		rec := a.endedOf(u)
		sums, credited = rec.Final, rec.Credited
	}
	total := sums.gain(u)
	free := math.Sub(math.Mul(sums.Earned, fineUnit()), credited)
	return math.Min(math.Sub(total, u.Taken), free), total
}

// credit moves the gain since the position's last credit to its accrued payout
// and counts it against the position's cycle. A gain above what the cycle has
// left to credit is forfeited.
func (a *levelAccount) credit(u *position) {
	g, total := a.newGain(u)
	u.Taken = total
	if g.IsZero() {
		return
	}
	u.Accrued = math.Add(u.Accrued, g)
	if u.Cycle == a.Cycle {
		a.Credited = math.Add(a.Credited, g)
		return
	}
	rec := a.endedOf(u)
	rec.Credited = math.Add(rec.Credited, g)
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
			math.Sub(math.Mul(rec.Final.Earned, fineUnit()), rec.Credited))
		ended.Remove(cycleKey(a.Id, u.Cycle))
	}
	u.Amount = zero()
	u.Taken = zero()
}

// snapshot records amount as the position's deposit at the start of the open
// segment.
func (a *levelAccount) snapshot(u *position, amount *uint256.Uint) {
	u.Amount = amount
	u.Product = a.Live.Product.Clone()
	u.Sum = a.Live.Sums[a.Live.scale()].Clone()
	u.Scale = a.Live.scale()
	u.Cycle = a.Cycle
	u.Taken = zero()
}

// settle folds the open segment, credits the position's gain and records the
// inventory it holds as its new deposit. A dormant position leaves its ended
// cycle with no inventory.
func (a *levelAccount) settle(u *position) {
	if a.dormant(u) {
		a.settleEnded(u)
	}
	a.Live.fold(a.Inventory)
	if a.current(u) {
		a.credit(u)
		left := a.remaining(u)
		if !left.IsZero() {
			a.snapshot(u, left)
			return
		}
		a.leave(u)
	}
	a.snapshot(u, zero())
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

// deposit adds amount units of inventory to the position.
func (a *levelAccount) deposit(u *position, amount *uint256.Uint) {
	a.settle(u)
	if u.Amount.IsZero() {
		a.Providers++
	}
	u.Amount = math.Add(u.Amount, math.Mul(amount, fineUnit()))
	a.Inventory = math.Add(a.Inventory, amount)
	a.Live.open(a.Inventory)
}

// withdraw takes amount whole units of inventory out of the position, or every
// whole unit for zero, and returns the units taken. Taking every whole unit
// removes the position from the cycle, and its fraction of a unit stays in the
// level. label names the inventory in the errors.
func (a *levelAccount) withdraw(u *position, amount *uint256.Uint, label string) *uint256.Uint {
	a.settle(u)
	whole := math.Min(math.Div(u.Amount, fineUnit()), a.Inventory)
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
	if a.Providers == 0 {
		return out
	}
	// Positions whose part of the level rounds to nothing can remain when the
	// last whole unit leaves; they become dormant as after a fill.
	if a.Inventory.IsZero() {
		a.endCycle()
	} else {
		a.Live.open(a.Inventory)
	}
	return out
}

// claim credits the position's gain and pays its whole units of accrued
// payout. A dormant position also leaves its ended cycle.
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
	g, _ := a.newGain(u)
	return math.Div(math.Add(u.Accrued, g), fineUnit())
}

// levelUnits returns the liquidity units of the current cycle: the inventory
// at the start of the open segment, measured at the start of the cycle or of
// its last rescaling.
func (a *levelAccount) levelUnits() *uint256.Uint {
	return math.MulDiv(a.Live.SegmentDepth, startProduct(), a.Live.Product)
}

// positionUnits returns the liquidity units of a position of the current
// cycle: its deposit measured like levelUnits.
func (a *levelAccount) positionUnits(u *position) *uint256.Uint {
	gap := a.Live.scale() - u.Scale
	if !a.current(u) || gap > maxScaleGap {
		return zero()
	}
	units := math.MulDiv(u.Amount, startProduct(), math.Mul(u.Product, fineUnit()))
	return math.Div(units, scalePower(gap))
}
