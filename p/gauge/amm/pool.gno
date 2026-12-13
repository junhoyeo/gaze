// Package amm is the constant product pool engine at the center of Gauge.
//
// It ports the ZAMM singleton AMM core to Gno. A pool holds two share ids of a
// prediction market, keeps a geometric mean liquidity token, and accumulates
// time weighted prices exactly like the Uniswap V2 derivative that ZAMM uses.
// The dynamic fee policy of package feehook is evaluated inside the pool, which
// replaces the EVM hook callback with a deterministic function call.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). The economic design is theirs; the Gno
// adaptation is described in docs/PORTING.md. See README.md for the credit.
package amm

import (
	"gno.land/p/gauge/errors"
	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// MinimumLiquidity is locked in the pool on first deposit, as in ZAMM.
func MinimumLiquidity() *uint256.Uint {
	return uint256.NewUint(1000)
}

// TwapScale is the fixed point shift used for cumulative prices.
const TwapScale = 128

// Hook is the per pool prediction market policy record. It replaces the EVM
// transient storage caches: values live with the pool and the pool realm resets
// them as part of each swap call.
type Hook struct {
	Active      bool
	MarketId    string
	YesIsToken0 bool
	Start       int64
	Config      feehook.Config
	State       feehook.MarketState
	History     feehook.History
}

// Pool is the persisted state of one liquidity pool.
type Pool struct {
	Id    string
	Id0   string
	Id1   string
	FeeId string

	Reserve0           *uint256.Uint
	Reserve1           *uint256.Uint
	BlockTimestampLast int64
	Price0Cumulative   *uint256.Uint
	Price1Cumulative   *uint256.Uint
	KLast              *uint256.Uint
	Supply             *uint256.Uint

	// Price0CumulativeAtClose and Price1CumulativeAtClose are the accumulators at
	// the market close. The first update after the close sets them, because it
	// moves the stored accumulators past the close.
	Price0CumulativeAtClose *uint256.Uint
	Price1CumulativeAtClose *uint256.Uint

	Hook Hook
}

// NewPool creates an empty pool for the ordered id pair.
func NewPool(id0, id1, feeId string) *Pool {
	return &Pool{
		Id0:              id0,
		Id1:              id1,
		FeeId:            feeId,
		Reserve0:         uint256.Zero(),
		Reserve1:         uint256.Zero(),
		Price0Cumulative: uint256.Zero(),
		Price1Cumulative: uint256.Zero(),
		KLast:            uint256.Zero(),
		Supply:           uint256.Zero(),

		Price0CumulativeAtClose: uint256.Zero(),
		Price1CumulativeAtClose: uint256.Zero(),
	}
}

// Clone returns a copy of the pool that shares no amount with it, so a change
// to the copy leaves the pool as it was.
func (p *Pool) Clone() *Pool {
	c := *p
	c.Reserve0 = p.Reserve0.Clone()
	c.Reserve1 = p.Reserve1.Clone()
	c.Price0Cumulative = p.Price0Cumulative.Clone()
	c.Price1Cumulative = p.Price1Cumulative.Clone()
	c.Price0CumulativeAtClose = p.Price0CumulativeAtClose.Clone()
	c.Price1CumulativeAtClose = p.Price1CumulativeAtClose.Clone()
	c.KLast = p.KLast.Clone()
	c.Supply = p.Supply.Clone()
	return &c
}

// IsEmpty reports whether the pool has no liquidity.
func (p *Pool) IsEmpty() bool {
	return p.Supply.IsZero()
}

// Reserves returns both reserves.
func (p *Pool) Reserves() (*uint256.Uint, *uint256.Uint) {
	return p.Reserve0, p.Reserve1
}

// ReserveFor returns the reserve of the supplied id.
func (p *Pool) ReserveFor(id string) *uint256.Uint {
	if id == p.Id0 {
		return p.Reserve0
	}
	return p.Reserve1
}

// SpotPriceBps returns the price of id0 in basis points of the total pool, which
// is the quantity the prediction market treats as the probability of token0.
func (p *Pool) SpotPriceBps() int64 {
	return feehook.ProbabilityBps(p.Reserve0, p.Reserve1)
}

// CurrentFeeBps evaluates the pool fee policy. It returns feehook.Halted when a
// swap must be rejected.
func (p *Pool) CurrentFeeBps(now int64) int64 {
	if !p.Hook.Active {
		return 0
	}
	return feehook.ComputeFee(p.Hook.Config, feehook.Meta{
		Start:       p.Hook.Start,
		Active:      true,
		YesIsToken0: p.Hook.YesIsToken0,
	}, p.Hook.State, p.Reserve0, p.Reserve1, &p.Hook.History, now)
}

// CurrentCumulative extends the selected token's price through idle time
// without writing a checkpoint. Timestamps wrap at 32 bits as in ZAMM.
func (p *Pool) CurrentCumulative(now int64, token0 bool) *uint256.Uint {
	stored, base, quote := p.Price0Cumulative, p.Reserve0, p.Reserve1
	if !token0 {
		stored, base, quote = p.Price1Cumulative, p.Reserve1, p.Reserve0
	}
	elapsed := (now - p.BlockTimestampLast) & 0xffffffff
	if elapsed == 0 || base.IsZero() || quote.IsZero() {
		return stored.Clone()
	}
	price := math.Div(new(uint256.Uint).Lsh(quote, TwapScale), base)
	return math.Add(stored, math.Mul(price, math.I64(elapsed)))
}

// Update closes the previous price interval before replacing the reserves.
func (p *Pool) Update(balance0, balance1 *uint256.Uint, now int64) {
	if balance0.Gt(uint256.NewUint(uint64(math.MaxUint112))) ||
		balance1.Gt(uint256.NewUint(uint64(math.MaxUint112))) {
		errors.Fail(errors.State, "reserve exceeds uint112")
	}
	closeAt := p.Hook.State.Close
	if closeAt != 0 && p.BlockTimestampLast <= closeAt && closeAt < now {
		p.Price0CumulativeAtClose = p.CurrentCumulative(closeAt, true)
		p.Price1CumulativeAtClose = p.CurrentCumulative(closeAt, false)
	}
	p.Price0Cumulative = p.CurrentCumulative(now, true)
	p.Price1Cumulative = p.CurrentCumulative(now, false)
	p.BlockTimestampLast = now & 0xffffffff
	p.Reserve0 = balance0.Clone()
	p.Reserve1 = balance1.Clone()
}

// CumulativeAtClose returns the selected token's accumulator at the market
// close, for a pool whose market has closed. Swaps stop at the close, but
// liquidity can still be added and removed, and each of those updates moves the
// stored accumulator past the close and changes the reserves by rounding. Until
// the first such update the value extends the stored accumulator at the current
// reserves; after it, it is the value that update kept.
func (p *Pool) CumulativeAtClose(token0 bool) *uint256.Uint {
	closeAt := p.Hook.State.Close
	if p.BlockTimestampLast <= closeAt {
		return p.CurrentCumulative(closeAt, token0)
	}
	if token0 {
		return p.Price0CumulativeAtClose.Clone()
	}
	return p.Price1CumulativeAtClose.Clone()
}

// TwapBps returns the time weighted probability of id0 over the elapsed period
// since the supplied checkpoint.
func (p *Pool) TwapBps(cumulative0 *uint256.Uint, lastTimestamp int64, now int64) int64 {
	return TwapBetween(cumulative0, p.CurrentCumulative(now, true), lastTimestamp, now)
}

// TwapBetween converts two observations of the same token's odds to basis points.
func TwapBetween(start, end *uint256.Uint, lastTimestamp, now int64) int64 {
	if now <= lastTimestamp {
		return 0
	}
	delta := math.Sub(end, start)
	elapsed := math.I64(now - lastTimestamp)
	average := math.Div(delta, elapsed)
	// average is (r1 << 128) / r0, so the probability of token0 is
	// average / (2^128 + average) in basis points. The ratio is kept at full
	// precision: shifting it down first would truncate every price below even
	// odds to zero.
	unit := new(uint256.Uint).Lsh(uint256.One(), uint(TwapScale))
	denominator := math.Add(unit, average)
	if denominator.IsZero() {
		return 0
	}
	return math.ToInt64(math.MulDiv(average, math.I64(math.BPS), denominator))
}

// AmountOut computes the exact input quote without mutating the pool.
func (p *Pool) AmountOut(amountIn *uint256.Uint, zeroForOne bool, feeBps int64) *uint256.Uint {
	if zeroForOne {
		return feehook.AmountOutExactIn(amountIn, p.Reserve0, p.Reserve1, feeBps)
	}
	return feehook.AmountOutExactIn(amountIn, p.Reserve1, p.Reserve0, feeBps)
}

// AmountIn computes the exact output quote without mutating the pool.
func (p *Pool) AmountIn(amountOut *uint256.Uint, zeroForOne bool, feeBps int64) *uint256.Uint {
	reserveIn := p.Reserve0
	reserveOut := p.Reserve1
	if !zeroForOne {
		reserveIn = p.Reserve1
		reserveOut = p.Reserve0
	}
	if amountOut.IsZero() || reserveOut.Lte(amountOut) || feeBps >= math.BPS {
		return uint256.Zero()
	}
	numerator := math.Mul(math.Mul(reserveIn, amountOut), math.I64(math.BPS))
	denominator := math.Mul(math.Sub(reserveOut, amountOut), math.I64(math.BPS-feeBps))
	return math.Add(math.Div(numerator, denominator), uint256.One())
}

// AddLiquidity deposits the optimal amounts for the current reserves and mints
// liquidity. It returns the amounts actually used and the liquidity minted.
func (p *Pool) AddLiquidity(
	amount0Desired, amount1Desired, amount0Min, amount1Min *uint256.Uint, now int64,
) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	var amount0 *uint256.Uint
	var amount1 *uint256.Uint

	if p.Supply.IsZero() {
		amount0 = amount0Desired.Clone()
		amount1 = amount1Desired.Clone()
	} else {
		amount1Optimal := math.MulDiv(amount0Desired, p.Reserve1, p.Reserve0)
		if amount1Optimal.Lte(amount1Desired) {
			if amount1Optimal.Lt(amount1Min) {
				errors.Fail(errors.State, "insufficient amount1")
			}
			amount0 = amount0Desired.Clone()
			amount1 = amount1Optimal
		} else {
			amount0Optimal := math.MulDiv(amount1Desired, p.Reserve0, p.Reserve1)
			if amount0Optimal.Gt(amount0Desired) {
				errors.Fail(errors.State, "liquidity amount exceeds desired")
			}
			if amount0Optimal.Lt(amount0Min) {
				errors.Fail(errors.State, "insufficient amount0")
			}
			amount0 = amount0Optimal
			amount1 = amount1Desired.Clone()
		}
	}

	var liquidity *uint256.Uint
	if p.Supply.IsZero() {
		product := math.Mul(amount0, amount1)
		root := math.Sqrt(product)
		if root.Lte(MinimumLiquidity()) {
			errors.Fail(errors.State, "insufficient liquidity minted")
		}
		liquidity = math.Sub(root, MinimumLiquidity())
		p.Supply = math.Add(liquidity, MinimumLiquidity())
		p.KLast = math.Mul(amount0, amount1)
	} else {
		l0 := math.MulDiv(amount0, p.Supply, p.Reserve0)
		l1 := math.MulDiv(amount1, p.Supply, p.Reserve1)
		liquidity = math.Min(l0, l1)
		if liquidity.IsZero() {
			errors.Fail(errors.State, "insufficient liquidity minted")
		}
		p.Supply = math.Add(p.Supply, liquidity)
	}

	p.Update(math.Add(p.Reserve0, amount0), math.Add(p.Reserve1, amount1), now)
	return amount0, amount1, liquidity
}

// RemoveLiquidity burns liquidity and returns the underlying amounts.
func (p *Pool) RemoveLiquidity(
	liquidity, amount0Min, amount1Min *uint256.Uint,
) (*uint256.Uint, *uint256.Uint) {
	if liquidity.IsZero() || p.Supply.IsZero() || liquidity.Gt(p.Supply) {
		errors.Fail(errors.State, "invalid liquidity amount")
	}
	amount0 := math.MulDiv(liquidity, p.Reserve0, p.Supply)
	amount1 := math.MulDiv(liquidity, p.Reserve1, p.Supply)
	if amount0.Lt(amount0Min) || amount1.Lt(amount1Min) {
		errors.Fail(errors.State, "insufficient output amount")
	}
	p.Supply = math.Sub(p.Supply, liquidity)
	p.Reserve0 = math.Sub(p.Reserve0, amount0)
	p.Reserve1 = math.Sub(p.Reserve1, amount1)
	return amount0, amount1
}

// SwapExactIn executes a swap and returns the output amount after mutating the
// pool reserves.
func (p *Pool) SwapExactIn(
	amountIn, amountOutMin *uint256.Uint, zeroForOne bool, feeBps int64, now int64,
) *uint256.Uint {
	if amountIn.IsZero() {
		errors.Fail(errors.State, "insufficient input amount")
	}
	amountOut := p.AmountOut(amountIn, zeroForOne, feeBps)
	if amountOut.IsZero() {
		errors.Fail(errors.State, "insufficient output amount")
	}
	if amountOut.Lt(amountOutMin) {
		errors.Fail(errors.State, "output below minimum")
	}
	reserveOut := p.Reserve1
	if !zeroForOne {
		reserveOut = p.Reserve0
	}
	if amountOut.Gte(reserveOut) {
		errors.Fail(errors.State, "insufficient liquidity")
	}
	if zeroForOne {
		p.Update(math.Add(p.Reserve0, amountIn), math.Sub(p.Reserve1, amountOut), now)
	} else {
		p.Update(math.Sub(p.Reserve0, amountOut), math.Add(p.Reserve1, amountIn), now)
	}
	return amountOut
}

// SwapExactOut executes a swap for an exact output and returns the input spent.
func (p *Pool) SwapExactOut(
	amountOut, amountInMax *uint256.Uint, zeroForOne bool, feeBps int64, now int64,
) *uint256.Uint {
	amountIn := p.AmountIn(amountOut, zeroForOne, feeBps)
	if amountIn.IsZero() {
		errors.Fail(errors.State, "insufficient input amount")
	}
	if amountIn.Gt(amountInMax) {
		errors.Fail(errors.State, "required input above maximum")
	}
	reserveOut := p.Reserve1
	if !zeroForOne {
		reserveOut = p.Reserve0
	}
	if amountOut.Gte(reserveOut) {
		errors.Fail(errors.State, "insufficient liquidity")
	}
	if zeroForOne {
		p.Update(math.Add(p.Reserve0, amountIn), math.Sub(p.Reserve1, amountOut), now)
	} else {
		p.Update(math.Sub(p.Reserve0, amountOut), math.Add(p.Reserve1, amountIn), now)
	}
	return amountIn
}

// RecordSnapshot stores the current probability in the volatility buffer.
func (p *Pool) RecordSnapshot(now, block int64) {
	if !p.Hook.Active {
		return
	}
	p.Hook.History.Record(now, block, p.SpotPriceBps())
}

// EnforcePriceImpact aborts a swap that would push the probability further than
// the policy allows. The source contract installs this ceiling in its after hook,
// where a swap that breaches the limit reverts the whole transaction, so every
// swap path carries the limit and not only the router.
func (p *Pool) EnforcePriceImpact(amountIn *uint256.Uint, zeroForOne bool, feeBps int64) {
	if !p.Hook.Active {
		return
	}
	c := p.Hook.Config
	if !c.Enabled(feehook.FlagPriceImpact) || c.MaxPriceImpactBps <= 0 {
		return
	}
	if p.PriceImpactBps(amountIn, zeroForOne, feeBps) > c.MaxPriceImpactBps {
		errors.Fail(errors.State, "PRICE_IMPACT price impact above the ceiling")
	}
}

// PriceImpactBps returns the probability change caused by a hypothetical swap.
func (p *Pool) PriceImpactBps(amountIn *uint256.Uint, zeroForOne bool, feeBps int64) int64 {
	after := p.AmountOut(amountIn, zeroForOne, feeBps)
	r0 := p.Reserve0
	r1 := p.Reserve1
	var r0After *uint256.Uint
	var r1After *uint256.Uint
	if zeroForOne {
		r0After = math.Add(r0, amountIn)
		r1After = math.Sub(r1, after)
	} else {
		r0After = math.Sub(r0, after)
		r1After = math.Add(r1, amountIn)
	}
	yesIsToken0 := true
	if p.Hook.Active {
		yesIsToken0 = p.Hook.YesIsToken0
	}
	return feehook.PriceImpactBps(yesIsToken0, r0, r1, r0After, r1After)
}
