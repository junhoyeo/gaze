// Market constructors, condition registration, and settlement previews.
//
// Resolver.sol creates numeric and ratio markets, seeds them, and settles a
// market that ended without a report. This file ports those entries.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). See docs/PORTING.md for the adaptation.
package resolver

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/banker"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
)

// OpName returns the readable form of a comparison operator.
func OpName(op Op) string {
	switch op {
	case EQ:
		return "equals"
	case GT:
		return "above"
	case LT:
		return "below"
	case GTE:
		return "at or above"
	case LTE:
		return "at or below"
	case NEQ:
		return "not equal to"
	}
	return "unknown"
}

// BuildDescription renders the condition of a market as a sentence. The source
// contract builds the same observable description from the market parameters so
// that the resolver can register a market on any target.
func BuildDescription(subject string, kind Kind, op Op, threshold, upper *uint256.Uint) string {
	switch kind {
	case Range:
		return subject + " stays between " + threshold.String() + " and " + upper.String()
	case Ratio:
		return subject + " ratio is " + OpName(op) + " " + threshold.String()
	case Boolean:
		return subject + " is " + OpName(op) + " " + threshold.String()
	}
	return subject + " is " + OpName(op) + " " + threshold.String()
}

// CreateNumericMarket opens a scalar market whose condition compares one
// reported value.
func CreateNumericMarket(cur realm, description string, op Op, threshold *uint256.Uint,
	close int64, dispute int64, canClose bool) (string, string) {
	return CreateMarket(cross(cur), description, Scalar, op, threshold, uint256.Zero(), close,
		dispute, canClose)
}

// CreateRatioMarket opens a market whose condition compares two reported values.
func CreateRatioMarket(cur realm, description string, op Op, threshold *uint256.Uint,
	close int64, dispute int64, canClose bool) (string, string) {
	return CreateMarket(cross(cur), description, Ratio, op, threshold, uint256.Zero(), close,
		dispute, canClose)
}

// fundPamm moves collateral into the market realm so that a split can mint.
func fundPamm(cur realm, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	have := banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
	if have < n {
		errors.Fail(errors.Transfer, "resolver balance below the order size")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), pammAddr(),
		chain.NewCoins(chain.NewCoin(Denom, n)))
	pamm.Credit(cross(cur), amount)
}

// Denom is the collateral denom of resolver markets.
const Denom = pamm.CollateralUgnot

func pammAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/pamm")
}

func seedPool(cur realm, marketId string, seed *uint256.Uint, feeId string) *uint256.Uint {
	if seed.IsZero() {
		return uint256.Zero()
	}
	fundPamm(cur, seed)
	_, liquidity := pamm.SplitAndAddLiquidity(cross(cur), marketId, seed, feeId,
		uint256.Zero(), uint256.Zero(), uint256.Zero(), callerAddr(), 0)
	return liquidity
}

func buySide(cur realm, marketId string, buyYes bool, collateral *uint256.Uint,
	feeId string) *uint256.Uint {
	if collateral.IsZero() {
		return uint256.Zero()
	}
	fundPamm(cur, collateral)
	if buyYes {
		return pamm.BuyYes(cross(cur), marketId, collateral, uint256.Zero(), uint256.Zero(),
			feeId, callerAddr(), 0)
	}
	return pamm.BuyNo(cross(cur), marketId, collateral, uint256.Zero(), uint256.Zero(), feeId,
		callerAddr(), 0)
}

// CreateNumericMarketAndSeed opens a scalar market and seeds its pool.
func CreateNumericMarketAndSeed(cur realm, description string, op Op, threshold *uint256.Uint,
	close int64, dispute int64, canClose bool, seed *uint256.Uint, feeId string) (string, *uint256.Uint) {
	marketId, _ := CreateNumericMarket(cross(cur), description, op, threshold, close, dispute, canClose)
	return marketId, seedPool(cur, marketId, seed, feeId)
}

// CreateRatioMarketAndSeed opens a ratio market and seeds its pool.
func CreateRatioMarketAndSeed(cur realm, description string, op Op, threshold *uint256.Uint,
	close int64, dispute int64, canClose bool, seed *uint256.Uint, feeId string) (string, *uint256.Uint) {
	marketId, _ := CreateRatioMarket(cross(cur), description, op, threshold, close, dispute, canClose)
	return marketId, seedPool(cur, marketId, seed, feeId)
}

// CreateNumericMarketSeedAndBuy opens a scalar market, seeds the pool, and buys
// one side.
func CreateNumericMarketSeedAndBuy(cur realm, description string, op Op, threshold *uint256.Uint,
	close int64, dispute int64, canClose bool, seed *uint256.Uint, buyYes bool,
	collateral *uint256.Uint, feeId string) (string, *uint256.Uint) {
	marketId, _ := CreateNumericMarket(cross(cur), description, op, threshold, close, dispute, canClose)
	seedPool(cur, marketId, seed, feeId)
	return marketId, buySide(cur, marketId, buyYes, collateral, feeId)
}

// CreateRatioMarketSeedAndBuy opens a ratio market, seeds the pool, and buys one
// side.
func CreateRatioMarketSeedAndBuy(cur realm, description string, op Op, threshold *uint256.Uint,
	close int64, dispute int64, canClose bool, seed *uint256.Uint, buyYes bool,
	collateral *uint256.Uint, feeId string) (string, *uint256.Uint) {
	marketId, _ := CreateRatioMarket(cross(cur), description, op, threshold, close, dispute, canClose)
	seedPool(cur, marketId, seed, feeId)
	return marketId, buySide(cur, marketId, buyYes, collateral, feeId)
}

// RegisterConditionForExistingMarket attaches an oracle condition to a market
// that already exists in the market realm, which is how the source resolver
// serves markets that were created elsewhere.
func RegisterConditionForExistingMarket(cur realm, marketId string, kind Kind, op Op,
	threshold, upper *uint256.Uint, dispute int64) {
	validateThreshold(kind, threshold)
	if dispute < 0 {
		errors.Fail(errors.Timing, "invalid dispute window")
	}
	if markets.Has(marketId) {
		errors.Fail(errors.State, "condition already registered")
	}
	info := pamm.MarketInfo(marketId)
	if info.Resolver != thisAddr() {
		errors.Fail(errors.Validation, "market has a different resolver")
	}
	if info.Resolved || info.Close <= nowUnix() {
		errors.Fail(errors.State, "market is already closed")
	}
	m := &Market{
		MarketId:  marketId,
		Kind:      kind,
		Op:        op,
		Threshold: threshold.Clone(),
		Upper:     upper.Clone(),
		Dispute:   dispute,
		CreatedAt: nowUnix(),
	}
	markets.Set(marketId, m)
	marketIndex.Set(indexKey(marketCount), marketId)
	marketCount++
	chain.Emit("ConditionRegistered", "marketId", marketId, "kind", math.FormatI64(int64(kind)),
		"op", math.FormatI64(int64(op)), "threshold", threshold.String(), "upper", upper.String())
}

// RegisterRatioConditionForExistingMarket attaches a ratio condition to a market
// that already exists.
func RegisterRatioConditionForExistingMarket(cur realm, marketId string, op Op,
	threshold *uint256.Uint, dispute int64) {
	RegisterConditionForExistingMarket(cross(cur), marketId, Ratio, op, threshold, uint256.Zero(),
		dispute)
}

// Preview returns what a settlement would decide right now: whether a report
// exists, whether the condition holds, the reported value, and whether the
// market is ready to settle.
func Preview(marketId string) (bool, bool, *uint256.Uint, bool) {
	m := GetMarket(marketId)
	if m.Report == nil {
		return false, false, uint256.Zero(), false
	}
	info := pamm.MarketInfo(marketId)
	outcome := evaluate(m)
	return true, outcome, m.Report.Value.Clone(), reportReady(m, info, outcome, nowUnix())
}

// ResolveExpiredFalse settles a market whose close time passed without a report.
// The source resolver pushes a resolution for a market that ended without its
// condition ever becoming observable.
func ResolveExpiredFalse(cur realm, marketId string) bool {
	m := GetMarket(marketId)
	if m.Finalized {
		errors.Fail(errors.State, "market already settled")
	}
	if m.Reported {
		errors.Fail(errors.State, "a report exists for the market")
	}
	info := pamm.MarketInfo(marketId)
	if nowUnix() < info.Close {
		errors.Fail(errors.Timing, "market is not closed yet")
	}
	m.Finalized = true
	m.Outcome = false
	pamm.Resolve(cross(cur), marketId, false)
	chain.Emit("MarketResolved", "marketId", marketId, "outcome", "false")
	return false
}
