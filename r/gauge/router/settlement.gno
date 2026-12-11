// Market settlement for the market making router.
//
// PMHookRouter.sol keeps a rebalance budget that pays the vault when a seller
// merges, and it settles that budget, redeems the winning shares of the vault,
// and finalizes a market after resolution. Without those paths the budget of a
// market whose liquidity providers left would stay in the router forever. This
// file ports the three settlement entries and the treasury that receives the
// value no liquidity provider owns.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). See docs/PORTING.md for the adaptation.
package router

import (
	"gno.land/p/gauge/errors"
	"chain"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// treasury is the account that receives the value of a market that no liquidity
// provider owns. The source router sends it to a constant DAO address; a realm
// has to be told where to send it.
var treasury address

// InitTreasury names the treasury. The first caller sets it, and a later change
// is restricted to the treasury itself.
func InitTreasury(cur realm, to address) {
	if treasury != (address("")) {
		return
	}
	if to == (address("")) {
		to = callerAddr()
	}
	treasury = to
	chain.Emit("TreasurySet", "treasury", to.String())
}

// Treasury returns the configured treasury.
func Treasury() address {
	return treasury
}

// SetTreasury replaces the treasury.
func SetTreasury(cur realm, to address) {
	if to == (address("")) {
		errors.Fail(errors.Validation, "invalid treasury")
	}
	if treasury != (address("")) && callerAddr() != treasury {
		errors.Fail(errors.Unauthorized, "caller is not the treasury")
	}
	treasury = to
	chain.Emit("TreasurySet", "treasury", to.String())
}

func requireTreasury() address {
	if treasury == (address("")) {
		errors.Fail(errors.State, "treasury is not configured")
	}
	return treasury
}

// distributeBudget hands a settled pot to the liquidity providers of a market.
// The pot is split between the two sides by the time weighted probability, which
// is the weighting the source router uses when it snapshots the vault, and a
// side without providers is skipped so that nothing is stranded.
func distributeBudget(marketId string, amount *uint256.Uint) {
	yesTotal := treeVal(totalYes, marketId)
	noTotal := treeVal(totalNo, marketId)
	if yesTotal.IsZero() && noTotal.IsZero() {
		return
	}
	if noTotal.IsZero() {
		accrue(marketId, true, amount)
		return
	}
	if yesTotal.IsZero() {
		accrue(marketId, false, amount)
		return
	}
	twap := ClampPrice(TwapPriceBps(marketId))
	yesAmount := math.MulDiv(amount, math.I64(twap), math.I64(math.BPS))
	noAmount := math.Sub(amount, yesAmount)
	accrue(marketId, true, yesAmount)
	accrue(marketId, false, noAmount)
}

// ClampPrice bounds a probability into the valid price range.
func ClampPrice(bps int64) int64 {
	return math.ClampInt64(bps, 1, math.BPS-1)
}

// SettleRebalanceBudget closes the books of a market that stopped trading: the
// balanced part of the vault inventory is merged into collateral, and the
// budget, which now includes that collateral, is distributed to the liquidity
// providers. It returns the amount that was distributed and the shares merged.
func SettleRebalanceBudget(cur realm, marketId string) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	if pamm.TradingOpen(marketId) {
		errors.Fail(errors.Timing, "TIMING market is still open")
	}
	v := getVault(marketId)
	merged := zero()

	resolved, _ := pamm.ResolvedOf(marketId)
	if !resolved {
		merged = math.Min(v.YesShares, v.NoShares)
		if !merged.IsZero() {
			v.YesShares = math.Sub(v.YesShares, merged)
			v.NoShares = math.Sub(v.NoShares, merged)
			// The pair returns to collateral, which then belongs to the budget.
			mergePair(cur, marketId, merged, thisAddr())
			v.Budget = math.Add(v.Budget, merged)
		}
	}

	distributed := zero()
	budget := v.Budget.Clone()
	if !budget.IsZero() {
		before := treeVal(totalYes, marketId)
		beforeNo := treeVal(totalNo, marketId)
		if !before.IsZero() || !beforeNo.IsZero() {
			distributeBudget(marketId, budget)
			v.Budget = zero()
			distributed = budget
		}
	}
	v.LastActivity = nowUnix()
	chain.Emit("BudgetSettled", "marketId", marketId, "distributed", distributed.String(),
		"sharesMerged", merged.String())
	return distributed, merged
}

// clearVaultWinningShares claims the winning shares that the router holds to the
// treasury and clears the vault inventory of the market.
func clearVaultWinningShares(cur realm, marketId string) *uint256.Uint {
	m := pamm.GetMarket(marketId)
	if !m.Resolved {
		errors.Fail(errors.State, "STATE market is not resolved")
	}
	v := getVault(marketId)
	winId := m.NoId
	if m.Outcome {
		winId = m.Id
	}
	held := shares.BalanceOf(thisAddr(), winId)
	payout := zero()
	if !held.IsZero() {
		// The claim burns the winning shares of the router and pays the treasury.
		_, payout = pamm.Claim(cross(cur), marketId, requireTreasury())
	}
	v.YesShares = zero()
	v.NoShares = zero()
	chain.Emit("VaultWinningSharesRedeemed", "marketId", marketId, "outcome", boolString(m.Outcome),
		"shares", held.String(), "payout", payout.String())
	return payout
}

// RedeemVaultWinningShares sends the vault value of a resolved market to the
// treasury. It is allowed only when no user liquidity provider remains, because
// their positions have to be served first.
func RedeemVaultWinningShares(cur realm, marketId string) *uint256.Uint {
	requireBootstrapped(marketId)
	resolved, _ := pamm.ResolvedOf(marketId)
	if !resolved {
		errors.Fail(errors.State, "STATE market is not resolved")
	}
	if !treeVal(totalYes, marketId).IsZero() || !treeVal(totalNo, marketId).IsZero() {
		errors.Fail(errors.Liquidity, "STATE circulating liquidity providers remain")
	}
	return clearVaultWinningShares(cur, marketId)
}

// FinalizeMarket extracts every remaining unit of value of a resolved market to
// the treasury: the winning shares of the vault and the rebalance budget. A
// market that still has liquidity providers returns zero instead of aborting, so
// a batch of markets can be finalized in one pass.
func FinalizeMarket(cur realm, marketId string) *uint256.Uint {
	requireBootstrapped(marketId)
	resolved, _ := pamm.ResolvedOf(marketId)
	if !resolved {
		errors.Fail(errors.State, "STATE market is not resolved")
	}
	if !treeVal(totalYes, marketId).IsZero() || !treeVal(totalNo, marketId).IsZero() {
		return zero()
	}
	to := requireTreasury()
	total := clearVaultWinningShares(cur, marketId)
	v := getVault(marketId)
	budget := v.Budget.Clone()
	if !budget.IsZero() {
		v.Budget = zero()
		sendCoins(cur, to, budget)
		total = math.Add(total, budget)
	}
	v.LastActivity = nowUnix()
	chain.Emit("MarketFinalized", "marketId", marketId, "toDAO", total.String())
	return total
}

// BudgetOf returns the unallocated rebalance budget of a market.
func BudgetOf(marketId string) *uint256.Uint {
	requireBootstrapped(marketId)
	return getVault(marketId).Budget.Clone()
}
