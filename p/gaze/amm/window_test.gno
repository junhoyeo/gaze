package amm

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

// refState is one state of a pool in the exact history: the block time it
// began, its YES probability in basis points rounded up and rounded down, its
// reserves and the smaller of them.
type refState struct {
	from      int64
	up, down  int64
	r0, r1    *uint256.Uint
	leastSide *uint256.Uint
}

// refWindow is the slow exact history that the vault window is checked
// against. It keeps every state since the pool last started to hold reserves on
// both sides under its orientation and answers a read by scanning them, with no
// intervals.
type refWindow struct {
	yesIs0 bool
	states []refState
}

// change records the state a pool holds after a change at now. A state without
// reserves on both sides ends the history.
func (h *refWindow) change(r0, r1 *uint256.Uint, now int64) {
	if r0.IsZero() || r1.IsZero() {
		h.states = nil
		return
	}
	yes, no := r0, r1
	if !h.yesIs0 {
		yes, no = r1, r0
	}
	total := math.Add(yes, no)
	bps := math.I64(math.BPS)
	h.states = append(h.states, refState{
		from:      now,
		up:        math.ToInt64(math.MulDivUp(no, bps, total)),
		down:      math.ToInt64(math.MulDiv(no, bps, total)),
		r0:        r0.Clone(),
		r1:        r1.Clone(),
		leastSide: math.Min(r0, r1),
	})
}

// turn starts the history again at now under the other orientation, with the
// current state.
func (h *refWindow) turn(now int64) {
	last := h.states[len(h.states)-1]
	h.yesIs0 = !h.yesIs0
	h.states = nil
	h.change(last.r0, last.r1, now)
}

// over returns the highest YES probability rounded up, the lowest rounded down
// and the least reserve of every state that held at some moment from from to
// now, a state that lasted no time included.
func (h *refWindow) over(from, now int64) (int64, int64, *uint256.Uint) {
	high, low := int64(0), math.BPS
	var least *uint256.Uint
	for i := len(h.states) - 1; i >= 0; i-- {
		end := now
		if i+1 < len(h.states) {
			end = h.states[i+1].from
		}
		if end < from {
			break
		}
		s := h.states[i]
		if s.up > high {
			high = s.up
		}
		if s.down < low {
			low = s.down
		}
		if least == nil || s.leastSide.Lt(least) {
			least = s.leastSide
		}
	}
	return high, low, least.Clone()
}

// read returns what the vault window must report at now: nothing until the
// history spans WindowSeconds, then the extremes over the intervals that
// overlap the last WindowSeconds.
func (h *refWindow) read(now int64) (int64, int64, *uint256.Uint, bool) {
	if len(h.states) == 0 || now-h.states[0].from < WindowSeconds {
		return math.BPS, 0, uint256.Zero(), false
	}
	from := (now/WindowInterval - (WindowSlots - 1)) * WindowInterval
	high, low, least := h.over(from, now)
	return high, low, least, true
}

// windowPool returns an empty pool of a market whose YES token is token0 or
// token1.
func windowPool(yesIs0 bool) *Pool {
	p := NewPool("id0", "id1", "30")
	p.Hook.Active = true
	p.Hook.YesIsToken0 = yesIs0
	return p
}

// expectWindow checks the vault window of p at now.
func expectWindow(t *testing.T, p *Pool, now, high, low int64, depth string, ready bool) {
	t.Helper()
	gotHigh, gotLow, gotDepth, gotReady := p.VaultWindow(now)
	if gotHigh != high || gotLow != low || gotDepth.String() != depth || gotReady != ready {
		t.Fatalf("window at %d: high %d low %d depth %s ready %v, want %d %d %s %v", now,
			gotHigh, gotLow, gotDepth.String(), gotReady, high, low, depth, ready)
	}
}

// The window is ready exactly WindowSeconds after the first liquidity, whatever
// part of an interval that falls in: the empty pool before the first deposit is
// not part of the history.
func TestWindowWaitsForAFullWindowFromTheFirstLiquidity(t *testing.T) {
	p := windowPool(true)
	start := int64(1_000_075)
	p.AddLiquidity(math.I64(1_000_000), math.I64(3_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	expectWindow(t, p, start, math.BPS, 0, "0", false)
	expectWindow(t, p, start+WindowSeconds-1, math.BPS, 0, "0", false)
	expectWindow(t, p, start+WindowSeconds, 7500, 7500, "1000000", true)
	expectWindow(t, p, start+5*WindowSeconds, 7500, 7500, "1000000", true)
}

// Every state the pool held counts, also states that lasted no time between
// updates in the same second, and the extremes round outwards: 2/3 is 6667 at
// the high and 6666 at the low.
func TestWindowKeepsEveryStateOfOneSecond(t *testing.T) {
	p := windowPool(true)
	start := int64(30_000)
	p.AddLiquidity(math.I64(2_000_000), math.I64(2_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	now := start + 2*WindowSeconds
	p.SwapExactIn(math.I64(2_000_000), uint256.Zero(), false, 0, now, 2)
	if p.Reserve0.String() != "1000000" || p.Reserve1.String() != "4000000" {
		t.Fatalf("reserves %s %s", p.Reserve0.String(), p.Reserve1.String())
	}
	p.SwapExactIn(math.I64(3_000_000), uint256.Zero(), true, 0, now, 2)
	if p.Reserve0.String() != "4000000" || p.Reserve1.String() != "1000000" {
		t.Fatalf("reserves %s %s", p.Reserve0.String(), p.Reserve1.String())
	}
	p.SwapExactIn(math.I64(1_000_000), uint256.Zero(), false, 0, now, 2)
	if p.Reserve0.String() != "2000000" || p.Reserve1.String() != "2000000" {
		t.Fatalf("reserves %s %s", p.Reserve0.String(), p.Reserve1.String())
	}
	// The pool is back where it was, and the two swings in between count.
	expectWindow(t, p, now, 8000, 2000, "1000000", true)

	q := windowPool(true)
	q.AddLiquidity(math.I64(1_000_000), math.I64(2_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	expectWindow(t, q, start+WindowSeconds, 6667, 6666, "1000000", true)
	r := windowPool(false)
	r.AddLiquidity(math.I64(1_000_000), math.I64(2_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	expectWindow(t, r, start+WindowSeconds, 3334, 3333, "1000000", true)
}

// A state stays in the window while its interval overlaps the last
// WindowSeconds: a spike at time s leaves the window at the start of the
// interval WindowSlots after the one that holds s, less than one interval after
// s + WindowSeconds.
func TestWindowExpiresAnIntervalAfterTheWindow(t *testing.T) {
	p := windowPool(true)
	start := int64(150_000)
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	spike := start + 2*WindowSeconds + 40
	p.SwapExactIn(math.I64(1_000_000), uint256.Zero(), false, 0, spike, 2)
	p.SwapExactIn(math.I64(500_000), uint256.Zero(), true, 0, spike, 2)
	expectWindow(t, p, spike, 8000, 5000, "500000", true)

	gone := (spike/WindowInterval + WindowSlots) * WindowInterval
	if gone <= spike+WindowSeconds || gone-(spike+WindowSeconds) >= WindowInterval {
		t.Fatalf("the spike leaves at %d, %d seconds after the window", gone, gone-spike-WindowSeconds)
	}
	expectWindow(t, p, spike+WindowSeconds, 8000, 5000, "500000", true)
	expectWindow(t, p, gone-1, 8000, 5000, "500000", true)
	expectWindow(t, p, gone, 5000, 5000, "1000000", true)
}

// A price that held through a long idle gap is the current state, so a read
// needs no update and the gap writes nothing. The change that ends the gap puts
// the idle state into its interval.
func TestWindowCarriesAnIdlePriceAcrossAGap(t *testing.T) {
	p := windowPool(true)
	start := int64(4_294_967_296 - 1_000)
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	p.SwapExactIn(math.I64(1_000_000), uint256.Zero(), false, 0, start+10, 2)
	idle := start + 10 + 1_000_000
	expectWindow(t, p, idle, 8000, 8000, "500000", true)
	p.SwapExactIn(math.I64(1_500_000), uint256.Zero(), true, 0, idle, 3)
	expectWindow(t, p, idle, 8000, 2000, "500000", true)
	expectWindow(t, p, idle+WindowSeconds+WindowInterval, 2000, 2000, "500000", true)
}

// A removal lowers the depth at once, and liquidity added back does not raise
// it before the interval of the removal leaves the window.
func TestWindowDepthFallsWithARemovalAndStaysLow(t *testing.T) {
	p := windowPool(true)
	start := int64(90_000)
	_, _, lp := p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	now := start + WindowSeconds
	expectWindow(t, p, now, 5000, 5000, "1000000", true)
	p.RemoveLiquidity(math.Div(math.Mul(lp, math.I64(9)), math.I64(10)), uint256.Zero(), uint256.Zero(), now, 2)
	expectWindow(t, p, now, 5000, 5000, "100900", true)
	p.AddLiquidity(math.I64(900_000), math.I64(900_000), uint256.Zero(), uint256.Zero(), now+5, 3)
	expectWindow(t, p, now+5, 5000, 5000, "100900", true)
	gone := (now/WindowInterval + WindowSlots) * WindowInterval
	expectWindow(t, p, gone-1, 5000, 5000, "100900", true)
	expectWindow(t, p, gone, 5000, 5000, "1000900", true)
}

// A pool that loses the reserves of one side has no price, and its window
// starts again with the next state that has both. The states before the gap
// leave the window, even those of the same interval.
func TestWindowStartsAgainAfterOneSidedReserves(t *testing.T) {
	p := windowPool(true)
	start := int64(60_000)
	p.Update(math.I64(10_000), math.I64(10_000), start, 1)
	expectWindow(t, p, start+WindowSeconds, 5000, 5000, "10000", true)
	gap := start + WindowSeconds + 70
	p.Update(math.I64(20_000), math.I64(10_000), gap, 2)
	p.Update(uint256.Zero(), math.I64(10_000), gap, 2)
	expectWindow(t, p, gap, math.BPS, 0, "0", false)
	back := gap + 30
	p.Update(math.I64(30_000), math.I64(10_000), back, 3)
	expectWindow(t, p, back+WindowSeconds-1, math.BPS, 0, "0", false)
	expectWindow(t, p, back+WindowSeconds, 2500, 2500, "10000", true)
}

// A market that turns the price around starts the window again: the realm
// calls RestartWindow when a market whose YES is token1 opens on a pool that
// holds liquidity. The bounds follow the new YES token, and the states before
// the turn leave the window, even those of the same interval.
func TestWindowStartsAgainWhenThePriceTurnsAround(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	start := int64(75_000)
	p.AddLiquidity(math.I64(1_000_000), math.I64(3_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	turn := start + WindowSeconds + 75
	expectWindow(t, p, turn-10, 7500, 7500, "1000000", true)
	p.SwapExactIn(math.I64(1_000_000), uint256.Zero(), true, 0, turn-10, 2)
	if p.Reserve0.String() != "2000000" || p.Reserve1.String() != "1500000" {
		t.Fatalf("reserves %s %s", p.Reserve0.String(), p.Reserve1.String())
	}
	p.Hook.Active = true
	p.Hook.YesIsToken0 = false
	p.RestartWindow(turn)
	expectWindow(t, p, turn+WindowSeconds-1, math.BPS, 0, "0", false)
	expectWindow(t, p, turn+WindowSeconds, 5715, 5714, "1500000", true)

	empty := NewPool("id0", "id1", "30")
	empty.RestartWindow(turn)
	expectWindow(t, empty, turn+WindowSeconds, math.BPS, 0, "0", false)
}

// A copy of a pool keeps its own window, and a returned depth is a new value.
func TestCloneKeepsTheWindowApart(t *testing.T) {
	p := windowPool(true)
	start := int64(45_000)
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	now := start + WindowSeconds
	c := p.Clone()
	c.SwapExactIn(math.I64(1_000_000), uint256.Zero(), false, 0, now, 2)
	c.RestartWindow(now + 1)
	_, _, depth, _ := p.VaultWindow(now)
	depth.SetUint64(7)
	expectWindow(t, p, now, 5000, 5000, "1000000", true)
	expectWindow(t, c, now+1, math.BPS, 0, "0", false)
}

// RemoveLiquidity goes through Update in one step: the accumulator adds the
// elapsed seconds at the reserves before the removal, and the last update is
// the time of the removal.
func TestRemoveLiquidityAccruesAtTheOldReserves(t *testing.T) {
	p := windowPool(true)
	start := int64(12_000)
	_, _, lp := p.AddLiquidity(math.I64(1_000_000), math.I64(3_000_000), uint256.Zero(), uint256.Zero(), start, 1)
	rate := p.YesProbability()
	p.RemoveLiquidity(math.Div(lp, math.I64(3)), uint256.Zero(), uint256.Zero(), start+100, 5)
	if want := math.Mul(rate, math.I64(100)); !p.YesCumulative.Eq(want) {
		t.Fatalf("accumulator %s, want %s", p.YesCumulative.String(), want.String())
	}
	if p.BlockTimestampLast != start+100 || p.OpenHeight != 5 {
		t.Fatalf("last update %d at height %d", p.BlockTimestampLast, p.OpenHeight)
	}
}

// trajectory drives a pool and the exact history through the same changes and
// compares the vault window with the history at the time of every change and
// at the interval boundaries around it.
type trajectory struct {
	t      *testing.T
	p      *Pool
	ref    refWindow
	now    int64
	height int64
	seed   uint64
	reads  int
}

// next returns the next value of a xorshift generator.
func (tr *trajectory) next() uint64 {
	tr.seed ^= tr.seed << 13
	tr.seed ^= tr.seed >> 7
	tr.seed ^= tr.seed << 17
	return tr.seed
}

// pick returns a value in [0, n).
func (tr *trajectory) pick(n int64) int64 {
	return int64(tr.next() % uint64(n))
}

// gaps are the steps between changes: the same second, interval boundaries,
// the window length and long idle periods.
var gaps = []int64{0, 0, 0, 0, 1, 5, 149, 150, 151, 1_799, 1_800, 1_801, 1_949, 1_950, 1_951, 3_600, 1_000_000}

func (tr *trajectory) advance() {
	switch tr.pick(4) {
	case 0:
		tr.now += tr.pick(400)
	case 1:
		// Land on an interval boundary or one second before it.
		tr.now += WindowInterval - tr.now%WindowInterval - tr.pick(2)
	default:
		tr.now += gaps[tr.pick(int64(len(gaps)))]
	}
	tr.height++
}

// change applies one random change to the pool and records it in the history.
func (tr *trajectory) change() {
	p := tr.p
	switch op := tr.pick(10); {
	case op < 6:
		zeroForOne := tr.pick(2) == 0
		reserveIn := p.Reserve1
		if zeroForOne {
			reserveIn = p.Reserve0
		}
		// Mostly small swaps, sometimes a swing far out.
		in := math.Add(math.MulDiv(reserveIn, math.I64(tr.pick(300)+1), math.I64(1_000)), uint256.One())
		if op == 5 {
			in = math.Mul(reserveIn, math.I64(tr.pick(20)+1))
		}
		if p.AmountOut(in, zeroForOne, 30).IsZero() {
			return
		}
		p.SwapExactIn(in, uint256.Zero(), zeroForOne, 30, tr.now, tr.height)
	case op < 8:
		in0 := math.Add(math.MulDiv(p.Reserve0, math.I64(tr.pick(2_000)+1), math.I64(1_000)), math.I64(1_000))
		in1 := math.Add(math.MulDiv(p.Reserve1, math.I64(tr.pick(2_000)+1), math.I64(1_000)), math.I64(1_000))
		if math.MulDiv(in0, p.Supply, p.Reserve0).IsZero() || math.MulDiv(in1, p.Supply, p.Reserve1).IsZero() {
			return
		}
		p.AddLiquidity(in0, in1, uint256.Zero(), uint256.Zero(), tr.now, tr.height)
	case op < 9:
		free := math.Sub(p.Supply, MinimumLiquidity())
		if free.IsZero() {
			return
		}
		share := math.MulDiv(free, math.I64(tr.pick(1_000)+1), math.I64(1_000))
		if share.IsZero() {
			return
		}
		p.RemoveLiquidity(share, uint256.Zero(), uint256.Zero(), tr.now, tr.height)
	default:
		return
	}
	tr.ref.change(p.Reserve0, p.Reserve1, tr.now)
}

// check compares one read with the exact history: the window reports exactly
// the extremes over the intervals it covers, and never less than the extremes
// over the last WindowSeconds.
func (tr *trajectory) check(at int64) {
	tr.t.Helper()
	high, low, depth, ready := tr.p.VaultWindow(at)
	wantHigh, wantLow, wantDepth, wantReady := tr.ref.read(at)
	if ready != wantReady || high != wantHigh || low != wantLow || !depth.Eq(wantDepth) {
		tr.t.Fatalf("read %d at %d (last change %d): got %d %d %s %v, want %d %d %s %v", tr.reads, at,
			tr.now, high, low, depth.String(), ready, wantHigh, wantLow, wantDepth.String(), wantReady)
	}
	if ready {
		exactHigh, exactLow, exactDepth := tr.ref.over(at-WindowSeconds, at)
		if high < exactHigh || low > exactLow || depth.Gt(exactDepth) {
			tr.t.Fatalf("read at %d understates the last window: %d %d %s, exact %d %d %s", at,
				high, low, depth.String(), exactHigh, exactLow, exactDepth.String())
		}
	}
	tr.reads++
}

// checkAround reads at the time of the last change and later, without a
// change in between: across interval boundaries and the expiry of every
// interval up to the window.
func (tr *trajectory) checkAround() {
	now := tr.now
	tr.check(now)
	boundary := (now/WindowInterval + 1) * WindowInterval
	for _, at := range []int64{
		now + 1, boundary - 1, boundary, now + WindowSeconds - 1, now + WindowSeconds,
		boundary + WindowSeconds - 1, boundary + WindowSeconds, boundary + WindowSeconds + 1,
		now + 1_000_000,
	} {
		tr.check(at)
	}
}

func runTrajectory(t *testing.T, seed uint64, start int64, yesIs0 bool, steps int) int {
	tr := &trajectory{t: t, p: windowPool(yesIs0), now: start, height: 1, seed: seed}
	tr.ref.yesIs0 = yesIs0
	tr.p.AddLiquidity(math.I64(1_000_000+tr.pick(1_000_000)), math.I64(1_000_000+tr.pick(1_000_000)),
		uint256.Zero(), uint256.Zero(), tr.now, tr.height)
	tr.ref.change(tr.p.Reserve0, tr.p.Reserve1, tr.now)
	tr.checkAround()
	for i := 0; i < steps; i++ {
		tr.advance()
		tr.change()
		if i == steps/2 && yesIs0 {
			// A market with YES on token1 opens on the pool.
			tr.p.Hook.YesIsToken0 = false
			tr.p.RestartWindow(tr.now)
			tr.ref.turn(tr.now)
		}
		tr.checkAround()
	}
	return tr.reads
}

// The window equals a slow scan of the exact history over pool trajectories
// with changes in the same second, on and just before interval boundaries,
// long idle gaps, swings far out, deposits and removals, for either YES token
// and a market that turns the price around halfway, from time zero, from a
// current block time and across 2^32 seconds.
func TestWindowMatchesTheExactHistory(t *testing.T) {
	reads := 0
	reads += runTrajectory(t, 0x9E3779B97F4A7C15, 0, true, 120)
	reads += runTrajectory(t, 0xD1B54A32D192ED03, 1_765_000_037, false, 120)
	reads += runTrajectory(t, 0x8CB92BA72F3D8DD7, 4_294_967_296-2_000, true, 120)
	reads += runTrajectory(t, 0x2545F4914F6CDD1D, 4_294_967_296+77, false, 120)
	if reads != 4*121*10 {
		t.Fatalf("%d reads", reads)
	}
}
