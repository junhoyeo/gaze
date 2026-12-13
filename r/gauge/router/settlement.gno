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

// distributeBudget hands a settled pot to the depositors of a market as a gain
// with no shares leaving. A side takes part when it can take gains: it has a
// deposit and its deposits own at least 10^-18 share. When both sides take part, the pot is
// split by the value of each side's owned inventory, as the source router splits
// by inventory value: the YES side gets
// amount * yesOwned * p / (yesOwned * p + noOwned * (10000 - p)), with p the
// clamped TWAP YES price and yesOwned, noOwned the owned inventories (D * F - U)
// before the settlement merge, and the NO side the rest. Ownerless inventory
// counts in neither part. When one side takes part it gets all. The caller
// ensures that at least one side takes part.
func distributeBudget(marketId string, amount, yesOwned, noOwned *uint256.Uint) {
	v := getVault(marketId)
	if !v.no.takesGains() {
		v.yes.gainOnly(amount)
		return
	}
	if !v.yes.takesGains() {
		v.no.gainOnly(amount)
		return
	}
	twap := ClampPrice(TwapPriceBps(marketId))
	yesValue := math.Mul(yesOwned, math.I64(twap))
	noValue := math.Mul(noOwned, math.I64(math.BPS-twap))
	yesAmount := math.MulDiv(amount, yesValue, math.Add(yesValue, noValue))
	v.yes.gainOnly(yesAmount)
	v.no.gainOnly(math.Sub(amount, yesAmount))
}

// ClampPrice bounds a probability into the valid price range.
func ClampPrice(bps int64) int64 {
	return math.ClampInt64(bps, 1, math.BPS-1)
}

// SettleRebalanceBudget closes the books of a market that stopped trading.
// Before resolution it merges the pairs both vault sides have for sale, as
// RebalanceBootstrapVault does, and then it distributes the budget to the sides
// that can take gains, weighted by the value of their owned inventory before
// the merge. It returns the total collateral distributed (merged collateral
// plus budget) and the pairs merged.
func SettleRebalanceBudget(cur realm, marketId string) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	if pamm.TradingOpen(marketId) {
		errors.Fail(errors.Timing, "TIMING market is still open")
	}
	v := getVault(marketId)
	merged := zero()
	yesOwned, noOwned := v.yes.owned(), v.no.owned()

	resolved, _ := pamm.ResolvedOf(marketId)
	if !resolved {
		merged, _ = mergeVaultPairs(cur, marketId)
	}

	distributed := merged.Clone()
	if !v.Budget.IsZero() && (v.yes.takesGains() || v.no.takesGains()) {
		distributeBudget(marketId, v.Budget, yesOwned, noOwned)
		distributed = math.Add(distributed, v.Budget)
		v.Budget = zero()
	}
	v.LastActivity = nowUnix()
	chain.Emit("BudgetSettled", "marketId", marketId, "distributed", distributed.String(),
		"sharesMerged", merged.String())
	return distributed, merged
}

// clearVaultWinningShares claims the winning shares that the router holds to the
// treasury and clears the vault inventory of the market, D and U of both sides.
// Callers run it only when neither side has a deposit, so every share left is
// rounding dust that nobody owns.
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
		_, payout = pamm.ClaimAmount(cross(cur), marketId, held, requireTreasury())
	}
	for _, s := range []*vaultSide{v.yes, v.no} {
		s.total = zero()
		s.unowned = zero()
	}
	chain.Emit("VaultWinningSharesRedeemed", "marketId", marketId, "outcome", boolString(m.Outcome),
		"shares", held.String(), "payout", payout.String())
	return payout
}

// RedeemVaultWinningShares sends the vault value of a resolved market to the
// treasury. It is allowed only when neither vault side has a deposit, because
// depositors have to be served first.
func RedeemVaultWinningShares(cur realm, marketId string) *uint256.Uint {
	requireBootstrapped(marketId)
	resolved, _ := pamm.ResolvedOf(marketId)
	if !resolved {
		errors.Fail(errors.State, "STATE market is not resolved")
	}
	v := getVault(marketId)
	if v.hasDeposits() {
		errors.Fail(errors.Liquidity, "STATE circulating liquidity providers remain")
	}
	return clearVaultWinningShares(cur, marketId)
}

// FinalizeMarket extracts every remaining unit of value of a resolved market to
// the treasury: the winning shares of the vault, the rebalance budget, and the
// collateral each vault side received but never moved to a depositor's
// pending collateral. With no deposits left that collateral is rounding dust
// that nobody owns. Pending collateral stays claimable. A market with a deposit
// on either vault side returns zero instead of aborting, so a batch of markets
// can be finalized in one pass.
func FinalizeMarket(cur realm, marketId string) *uint256.Uint {
	requireBootstrapped(marketId)
	resolved, _ := pamm.ResolvedOf(marketId)
	if !resolved {
		errors.Fail(errors.State, "STATE market is not resolved")
	}
	v := getVault(marketId)
	if v.hasDeposits() {
		return zero()
	}
	to := requireTreasury()
	total := clearVaultWinningShares(cur, marketId)
	unowned := math.Add(v.Budget, math.Add(v.yes.collateral, v.no.collateral))
	if !unowned.IsZero() {
		v.Budget = zero()
		v.yes.collateral = zero()
		v.no.collateral = zero()
		sendCoins(cur, to, unowned)
		total = math.Add(total, unowned)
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
