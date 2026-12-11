// Condition kinds, window markets, and the create and buy helpers of the metric
// factory.
//
// GasPM.sol creates markets on a metric with a condition that the factory
// evaluates at resolution. This file ports the condition kinds and the window
// variants that the source factory exposes.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). See docs/PORTING.md for the adaptation.
package gaspm

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/banker"
	"chain/runtime"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
)

// Condition kinds of the source metric factory. GTE, LTE, RangeMarket,
// SpreadMarket and AverageMarket live in gaspm.gno; the rest are added here.
const (
	// Peak wins when the highest value of the window reaches the threshold.
	Peak Kind = iota + 10
	// Trough wins when the lowest value of the window falls to the threshold.
	Trough
	// VolatilityMarket wins when the window spread reaches the threshold.
	VolatilityMarket
	// StabilityMarket wins when the window spread stays at or below the
	// threshold.
	StabilityMarket
	// SpotMarket wins when the latest value reaches the threshold.
	SpotMarket
	// BreakoutMarket wins when the latest value passes the upper band.
	BreakoutMarket
	// ComparisonMarket wins when the latest value exceeds the value recorded
	// when the market opened by at least the threshold.
	ComparisonMarket
)

// statsSinceHeight computes count, sum, max, and min over the samples recorded
// after the supplied height. It returns a zero count when no sample qualifies.
func statsSinceHeight(height int64) (int, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	sum := zero()
	max := zero()
	min := zero()
	count := 0
	for i := 0; i < seriesCount; i++ {
		idx := seriesIndex - 1 - i
		for idx < 0 {
			idx += WindowSize
		}
		o := series[idx]
		if o.Height <= height {
			continue
		}
		sum = math.Add(sum, o.Value)
		if count == 0 {
			max = o.Value.Clone()
			min = o.Value.Clone()
		} else {
			if o.Value.Gt(max) {
				max = o.Value.Clone()
			}
			if o.Value.Lt(min) {
				min = o.Value.Clone()
			}
		}
		count++
	}
	return count, sum, max, min
}

// metricsSince returns the count, average, max, and min of the samples recorded
// after a market opened.
func metricsSince(m *Market) (int, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	count, sum, max, min := statsSinceHeight(m.StartHeight)
	avg := zero()
	if count > 0 {
		avg = math.Div(sum, math.I64(int64(count)))
	}
	return count, avg, max, min
}

// windowMetrics returns the statistics the evaluation of a market runs over. A
// window market counts only the samples recorded after it opened, which is the
// difference between createMarket and createWindowMarket in the source factory.
func windowMetrics(m *Market) (int, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	if m.Windowed {
		return metricsSince(m)
	}
	windowMax := Max(m.Window)
	windowMin := Min(m.Window)
	windowAvg := Average(m.Window)
	count := m.Window
	if count > seriesCount {
		count = seriesCount
	}
	return count, windowAvg, windowMax, windowMin
}

// createMetric opens a metric market through the shared path of every
// constructor.
func createMetric(
	cur realm, description string, kind Kind, threshold, upper *uint256.Uint, window int,
	close int64, windowed bool,
) (string, string) {
	if !publicCreation && callerAddr() != owner {
		errors.Fail(errors.State, "creation is restricted")
	}
	if close <= nowUnix() {
		errors.Fail(errors.Validation, "invalid close time")
	}
	if window <= 0 || window > WindowSize {
		errors.Fail(errors.Validation, "invalid window")
	}
	marketId, noId := pamm.CreateMarket(cross(cur), description, thisAddr(), Denom, close, true)
	m := &Market{
		MarketId:    marketId,
		Kind:        kind,
		Threshold:   threshold.Clone(),
		Upper:       upper.Clone(),
		Window:      window,
		CreatedAt:   nowUnix(),
		StartIndex:  seriesIndex,
		Windowed:    windowed,
		StartValue:  Current(),
		StartHeight: runtime.ChainHeight(),
	}
	if kind == BreakoutMarket {
		m.Threshold = upper.Clone()
	}
	markets.Set(marketId, m)
	marketIndex.Set(indexKey(marketCount), marketId)
	marketCount++
	payReward(cur)
	chain.Emit("MarketCreated", "marketId", marketId, "kind", strconvItoa(int(kind)),
		"threshold", m.Threshold.String(), "upper", m.Upper.String(),
		"window", strconvItoa(window), "windowed", boolString(windowed))
	return marketId, noId
}

func strconvItoa(v int) string {
	if v == 0 {
		return "0"
	}
	neg := v < 0
	if neg {
		v = -v
	}
	out := ""
	for v > 0 {
		out = string(rune('0'+v%10)) + out
		v /= 10
	}
	if neg {
		return "-" + out
	}
	return out
}

// CreatePeakMarket opens a market on the peak of the window.
func CreatePeakMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, Peak, threshold, zero(), window, close, false)
}

// CreateTroughMarket opens a market on the trough of the window.
func CreateTroughMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, Trough, threshold, zero(), window, close, false)
}

// CreateVolatilityMarket opens a market on the spread of the window.
func CreateVolatilityMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, VolatilityMarket, threshold, zero(), window, close, false)
}

// CreateStabilityMarket opens a market on the spread staying inside a band.
func CreateStabilityMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, StabilityMarket, threshold, zero(), window, close, false)
}

// CreateSpotMarket opens a market on the latest value.
func CreateSpotMarket(cur realm, description string, threshold *uint256.Uint,
	close int64) (string, string) {
	return createMetric(cur, description, SpotMarket, threshold, zero(), 1, close, false)
}

// CreateBreakoutMarket opens a market on a move past an upper band.
func CreateBreakoutMarket(cur realm, description string, upper *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, BreakoutMarket, upper, upper, window, close, false)
}

// CreateComparisonMarket opens a market on the move since it was created.
func CreateComparisonMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, ComparisonMarket, threshold, zero(), window, close, false)
}

// CreateWindowMarket opens a market that counts only the samples recorded after
// it opened, with a lower bound when op is GTE and an upper bound when op is LTE.
func CreateWindowMarket(cur realm, description string, op Kind, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	if op != GTE && op != LTE {
		errors.Fail(errors.State, "a window market takes GTE or LTE")
	}
	return createMetric(cur, description, op, threshold, zero(), window, close, true)
}

// CreateWindowRangeMarket opens a range market over the window since creation.
func CreateWindowRangeMarket(cur realm, description string, lower, upper *uint256.Uint,
	window int, close int64) (string, string) {
	return createMetric(cur, description, RangeMarket, lower, upper, window, close, true)
}

// CreateWindowBreakoutMarket opens a breakout market over the window since
// creation.
func CreateWindowBreakoutMarket(cur realm, description string, upper *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, BreakoutMarket, upper, upper, window, close, true)
}

// CreateWindowPeakMarket opens a peak market over the window since creation.
func CreateWindowPeakMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, Peak, threshold, zero(), window, close, true)
}

// CreateWindowTroughMarket opens a trough market over the window since creation.
func CreateWindowTroughMarket(cur realm, description string, threshold *uint256.Uint, window int,
	close int64) (string, string) {
	return createMetric(cur, description, Trough, threshold, zero(), window, close, true)
}

// CreateWindowVolatilityMarket opens a volatility market over the window since
// creation.
func CreateWindowVolatilityMarket(cur realm, description string, threshold *uint256.Uint,
	window int, close int64) (string, string) {
	return createMetric(cur, description, VolatilityMarket, threshold, zero(), window, close, true)
}

// CreateWindowStabilityMarket opens a stability market over the window since
// creation.
func CreateWindowStabilityMarket(cur realm, description string, threshold *uint256.Uint,
	window int, close int64) (string, string) {
	return createMetric(cur, description, StabilityMarket, threshold, zero(), window, close, true)
}

// fundPamm moves collateral into the market realm so that a buy can mint.
func fundPamm(cur realm, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	have := banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
	if have < n {
		errors.Fail(errors.Transfer, "factory balance below the order size")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), pammAddr(),
		chain.NewCoins(chain.NewCoin(Denom, n)))
	pamm.Credit(cross(cur), amount)
}

func pammAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/pamm")
}

// buySide buys the chosen side of a market with factory collateral.
func buySide(cur realm, marketId string, buyYes bool, collateral *uint256.Uint, feeId string) *uint256.Uint {
	fundPamm(cur, collateral)
	if buyYes {
		return pamm.BuyYes(cross(cur), marketId, collateral, uint256.Zero(), uint256.Zero(), feeId, callerAddr(), 0)
	}
	return pamm.BuyNo(cross(cur), marketId, collateral, uint256.Zero(), uint256.Zero(), feeId, callerAddr(), 0)
}

// seedAndBuy seeds the pool of a new market and buys one side of it, which is
// what the SeedAndBuy constructors of the source factory do in one message.
func seedAndBuy(cur realm, marketId string, seed *uint256.Uint, buyYes bool,
	collateral *uint256.Uint, feeId string) *uint256.Uint {
	if !seed.IsZero() {
		fundPamm(cur, seed)
		pamm.SplitAndAddLiquidity(cross(cur), marketId, seed, feeId, uint256.Zero(),
			uint256.Zero(), uint256.Zero(), callerAddr(), 0)
	}
	sharesOut := buySide(cur, marketId, buyYes, collateral, feeId)
	chain.Emit("MarketCreatedAndBought", "marketId", marketId, "buyYes", boolString(buyYes),
		"shares", sharesOut.String())
	return sharesOut
}

// CreateMarketAndBuy opens a metric market, seeds its pool, and buys one side of
// it in the same call.
func CreateMarketAndBuy(cur realm, description string, kind Kind, threshold, upper *uint256.Uint,
	window int, close int64, seed *uint256.Uint, buyYes bool, collateral *uint256.Uint,
	feeId string) (string, *uint256.Uint) {
	marketId, _ := createMetric(cur, description, kind, threshold, upper, window, close, false)
	sharesOut := seedAndBuy(cur, marketId, seed, buyYes, collateral, feeId)
	return marketId, sharesOut
}

// CreateRangeMarketAndBuy opens a range market, seeds its pool, and buys one
// side of it.
func CreateRangeMarketAndBuy(cur realm, description string, lower, upper *uint256.Uint, window int,
	close int64, seed *uint256.Uint, buyYes bool, collateral *uint256.Uint,
	feeId string) (string, *uint256.Uint) {
	marketId, _ := createMetric(cur, description, RangeMarket, lower, upper, window, close, false)
	sharesOut := seedAndBuy(cur, marketId, seed, buyYes, collateral, feeId)
	return marketId, sharesOut
}

// CreateWindowMarketAndBuy opens a window market, seeds its pool, and buys one
// side of it.
func CreateWindowMarketAndBuy(cur realm, description string, op Kind, threshold *uint256.Uint,
	window int, close int64, seed *uint256.Uint, buyYes bool, collateral *uint256.Uint,
	feeId string) (string, *uint256.Uint) {
	if op != GTE && op != LTE {
		errors.Fail(errors.State, "a window market takes GTE or LTE")
	}
	marketId, _ := createMetric(cur, description, op, threshold, zero(), window, close, true)
	sharesOut := seedAndBuy(cur, marketId, seed, buyYes, collateral, feeId)
	return marketId, sharesOut
}

// CreateWindowRangeMarketAndBuy opens a window range market, seeds its pool, and
// buys one side of it.
func CreateWindowRangeMarketAndBuy(cur realm, description string, lower, upper *uint256.Uint,
	window int, close int64, seed *uint256.Uint, buyYes bool, collateral *uint256.Uint,
	feeId string) (string, *uint256.Uint) {
	marketId, _ := createMetric(cur, description, RangeMarket, lower, upper, window, close, true)
	sharesOut := seedAndBuy(cur, marketId, seed, buyYes, collateral, feeId)
	return marketId, sharesOut
}

// SetObservationReward configures a reward paid to the reporter of every accepted
// observation, which is how the source factory rewards pokes. A zero amount
// disables it.
func SetObservationReward(cur realm, amount *uint256.Uint) {
	requireOwner()
	observationReward = amount.Clone()
	chain.Emit("ObservationRewardSet", "amount", amount.String())
}

// ObservationReward returns the reward paid per observation.
func ObservationReward() *uint256.Uint {
	return observationReward.Clone()
}

// payObservationReward sends the configured observation reward to the reporter.
func payObservationReward(cur realm, reporter address) {
	if observationReward.IsZero() {
		return
	}
	have := banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
	if uint256.NewUint(uint64(have)).Lt(observationReward) {
		return
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), reporter,
		chain.NewCoins(chain.NewCoin(Denom, math.ToInt64(observationReward))))
	chain.Emit("ObservationRewardPaid", "to", reporter.String(), "amount", observationReward.String())
}
