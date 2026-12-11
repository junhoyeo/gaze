// Package router is the market making router of Gauge.
//
// It ports PMHookRouter and PMRouter. Each bootstrapped market gets a vault of
// shares that liquidity providers deposit, a collateral budget that pays the
// scarce side, and a two checkpoint TWAP of the pool price. A buyer is filled
// by the vault first, then by the AMM, then by a mint fallback. A seller is
// filled by the vault when selling the scarce side, otherwise by the AMM, and
// whatever remains is merged into collateral with the quadratic solver of
// package p/gauge/router.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). The economic design is theirs; the Gno
// adaptation is described in docs/PORTING.md. See README.md for the credit.
package router

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/banker"
	"chain/runtime"
	"chain/runtime/unsafe"
	"strconv"
	"strings"
	"time"

	poolmath "gno.land/p/gauge/amm"
	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	rmath "gno.land/p/gauge/router"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/orderbook"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Denom is the collateral denom the router moves.
const Denom = "ugnot"

// Router spread constants, in basis points.
const (
	MinSpreadBps    int64 = 100
	MaxSpreadBps    int64 = 500
	MinTwapInterval int64 = 1800
)

// Withdrawal cooldown of the source router: six hours after a normal deposit and
// twenty four hours when the deposit landed within twelve hours of the close.
const (
	WithdrawCooldown     int64 = 6 * 3600
	LateWithdrawCooldown int64 = 24 * 3600
	LateDepositWindow    int64 = 12 * 3600
)

// requireWithdrawCooldown rejects a withdrawal or a harvest that comes too soon
// after the last deposit of the position.
func requireWithdrawCooldown(marketId string, user address) {
	p := getPositionIfAny(marketId, user)
	if p == nil || p.LastDeposit == 0 {
		return
	}
	closeAt := pamm.GetMarket(marketId).Close
	required := WithdrawCooldown
	if p.LastDeposit > closeAt || closeAt-p.LastDeposit < LateDepositWindow {
		required = LateWithdrawCooldown
	}
	if nowUnix()-p.LastDeposit < required {
		errors.Fail(errors.State, "WITHDRAWAL_TOO_SOON the withdrawal cooldown has not elapsed")
	}
}

// WithdrawCooldownRemaining returns the seconds left before a position may be
// withdrawn or harvested.
func WithdrawCooldownRemaining(marketId string, user address) int64 {
	p := getPositionIfAny(marketId, user)
	if p == nil || p.LastDeposit == 0 {
		return 0
	}
	closeAt := pamm.GetMarket(marketId).Close
	required := WithdrawCooldown
	if p.LastDeposit > closeAt || closeAt-p.LastDeposit < LateDepositWindow {
		required = LateWithdrawCooldown
	}
	elapsed := nowUnix() - p.LastDeposit
	if elapsed >= required {
		return 0
	}
	return required - elapsed
}

// Vault is the share inventory of a market.
type Vault struct {
	yes, no      *vaultBasket // inventory by original deposit side
	YesShares    *uint256.Uint
	NoShares     *uint256.Uint
	LastActivity int64
	Budget       *uint256.Uint
	// Tokens of closed baskets that their holders have not withdrawn yet. They
	// are not for sale and no settlement sweep may take them.
	closedYes, closedNo *uint256.Uint
}

// TwapObs holds the two checkpoints used for time weighted pricing.
type TwapObs struct {
	T0         int64
	T1         int64
	C0         *uint256.Uint
	C1         *uint256.Uint
	CachedBps  int64
	CacheBlock int64
}

// Position is one provider's stake in each side of the vault.
type Position struct {
	yes, no     *vaultStake
	LastDeposit int64
}

func (p *Position) stake(isYes bool) *vaultStake {
	if isYes {
		return p.yes
	}
	return p.no
}

var (
	vaults       *avl.Tree // marketId -> *Vault
	observations *avl.Tree // marketId -> *TwapObs
	positions    *avl.Tree // "marketId/user" -> *Position
	feeIds       *avl.Tree // marketId -> string
	markets      *avl.Tree // marketId -> true, market ids registered here
)

func init() {
	vaults = avl.NewTree()
	observations = avl.NewTree()
	positions = avl.NewTree()
	feeIds = avl.NewTree()
	markets = avl.NewTree()
}

func thisAddr() address {
	return unsafe.CurrentRealm().Address()
}

func callerAddr() address {
	return unsafe.PreviousRealm().Address()
}

func nowUnix() int64 {
	return time.Now().Unix()
}

func zero() *uint256.Uint {
	return uint256.Zero()
}

func getVault(marketId string) *Vault {
	v := vaults.Get(marketId)
	if v == nil {
		errors.Fail(errors.State, "market is not bootstrapped")
	}
	return v.(*Vault)
}

func getObs(marketId string) *TwapObs {
	v := observations.Get(marketId)
	if v == nil {
		errors.Fail(errors.State, "market is not bootstrapped")
	}
	return v.(*TwapObs)
}

func getPosition(marketId string, user address) *Position {
	key := marketId + "/" + user.String()
	v := positions.Get(key)
	if v == nil {
		vault := getVault(marketId)
		p := &Position{yes: newStake(vault.yes), no: newStake(vault.no)}
		positions.Set(key, p)
		return p
	}
	return v.(*Position)
}

// getPositionIfAny returns the vault position of a user, or nil.
func getPositionIfAny(marketId string, user address) *Position {
	v := positions.Get(marketId + "/" + user.String())
	if v == nil {
		return nil
	}
	return v.(*Position)
}

// FeeIdOf returns the fee tier of a bootstrapped market.
func FeeIdOf(marketId string) string {
	v := feeIds.Get(marketId)
	if v == nil {
		errors.Fail(errors.State, "market is not bootstrapped")
	}
	return v.(string)
}

// IsBootstrapped reports whether the router manages a market.
func IsBootstrapped(marketId string) bool {
	return markets.Has(marketId)
}

func requireBootstrapped(marketId string) {
	if !markets.Has(marketId) {
		errors.Fail(errors.State, "market is not bootstrapped")
	}
}

func requireOpen(marketId string) {
	if !pamm.TradingOpen(marketId) {
		errors.Fail(errors.State, "market closed")
	}
}

// bank sends collateral out of the router.
func sendCoins(cur realm, to address, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	have := banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
	if have < n {
		errors.Fail(errors.Transfer, "router balance below payout")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), to,
		chain.NewCoins(chain.NewCoin(Denom, n)))
}

// pammAddr returns the collateral market realm address. The address is derived
// from the package path by the chain, so no lookup call is needed.
func pammAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/pamm")
}

// fundPamm moves collateral into the market realm so that the market can mint
// against it. Every mint path goes through this helper.
func fundPamm(cur realm, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	if selfCoin() < n {
		errors.Fail(errors.Transfer, "router balance below order size")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), pammAddr(),
		chain.NewCoins(chain.NewCoin(Denom, n)))
	pamm.Credit(cross(cur), amount)
}

func selfCoin() int64 {
	return banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
}

// BootstrapMarket creates a market through the market realm, seeds the pool, and
// registers the vault and the TWAP observation of the market.
func BootstrapMarket(
	cur realm, description string, resolver address, close int64, canClose bool,
	feeId string, collateralForLP *uint256.Uint, to address,
) (string, string) {
	marketId, noId := pamm.CreateMarket(cross(cur), description, resolver, Denom, close, canClose)
	if !collateralForLP.IsZero() {
		fundPamm(cur, collateralForLP)
		pamm.SplitAndAddLiquidity(cross(cur), marketId, collateralForLP, feeId,
			uint256.Zero(), uint256.Zero(), uint256.Zero(), to, 0)
	} else {
		pamm.EnsurePool(cross(cur), marketId, feeId)
	}
	markets.Set(marketId, true)
	feeIds.Set(marketId, feeId)
	vaults.Set(marketId, &Vault{
		yes:          newBasket(),
		no:           newBasket(),
		YesShares:    zero(),
		NoShares:     zero(),
		LastActivity: nowUnix(),
		Budget:       zero(),
		closedYes:    zero(),
		closedNo:     zero(),
	})
	obs := &TwapObs{
		T0:         0,
		T1:         0,
		C0:         zero(),
		C1:         zero(),
		CachedBps:  0,
		CacheBlock: 0,
	}
	observations.Set(marketId, obs)
	return marketId, noId
}

// SwapIdFor returns the pool id and the direction flag for a market.
func poolFor(marketId string) (string, bool) {
	feeId := FeeIdOf(marketId)
	id0, _, _, poolId := amm.PoolKey(marketId, pamm.GetMarket(marketId).NoId, feeId)
	return poolId, id0 == marketId
}

func yesSpotPrice(poolId string, yesIs0 bool) int64 {
	r0, r1 := amm.Reserves(poolId)
	if yesIs0 {
		return feehook.ProbabilityBps(r0, r1)
	}
	return feehook.ProbabilityBps(r1, r0)
}

// UpdateTwap records a new observation. Permissionless, but only one update per
// interval is accepted.
func UpdateTwap(cur realm, marketId string) int64 {
	requireBootstrapped(marketId)
	obs := getObs(marketId)
	now := nowUnix()
	if obs.T1 != 0 && now-obs.T1 < MinTwapInterval {
		return obs.CachedBps
	}
	poolId, yesIs0 := poolFor(marketId)
	if amm.LpSupply(poolId).IsZero() {
		return 5000
	}
	// Observe YES odds at both endpoints, even when YES sorts second.
	cumulative := amm.CumulativeAt(poolId, now, yesIs0)
	if obs.T1 == 0 {
		obs.T0 = now
		obs.C0 = cumulative.Clone()
		obs.T1 = now
		obs.C1 = cumulative.Clone()
		obs.CachedBps = yesSpotPrice(poolId, yesIs0)
		return obs.CachedBps
	}
	obs.T0 = obs.T1
	obs.C0 = obs.C1.Clone()
	obs.T1 = now
	obs.C1 = cumulative.Clone()
	obs.CachedBps = poolmath.TwapBetween(obs.C0, obs.C1, obs.T0, now)
	return obs.CachedBps
}

// TwapPriceBps returns the time weighted YES probability.
func TwapPriceBps(marketId string) int64 {
	requireBootstrapped(marketId)
	obs := getObs(marketId)
	poolId, yesIs0 := poolFor(marketId)
	if obs.T1 == 0 {
		return yesSpotPrice(poolId, yesIs0)
	}
	now := nowUnix()
	if now-obs.T1 >= MinTwapInterval {
		return poolmath.TwapBetween(obs.C1, amm.CumulativeAt(poolId, now, yesIs0), obs.T1, now)
	}
	return obs.CachedBps
}

// spreadFor returns the vault spread for a probability.
func spreadFor(priceBps int64) int64 {
	// The spread widens as the price moves away from even odds.
	deviation := (priceBps - 5000)
	if deviation < 0 {
		deviation = -deviation
	}
	spread := MinSpreadBps + (deviation*(MaxSpreadBps-MinSpreadBps))/5000
	return math.ClampInt64(spread, MinSpreadBps, MaxSpreadBps)
}

// spreadPrice applies the spread to a probability so that the buyer pays the
// worse side of the spread.
func buyPrice(priceBps int64) int64 {
	spread := spreadFor(priceBps)
	price := priceBps + spread/2
	return math.ClampInt64(price, 1, 9999)
}

// sharesForCollateral converts collateral to shares at a probability price.
func sharesForCollateral(collateral *uint256.Uint, priceBps int64) *uint256.Uint {
	if priceBps <= 0 {
		return uint256.Zero()
	}
	return math.MulDiv(collateral, math.I64(math.BPS), math.I64(priceBps))
}

// collateralForShares converts shares to collateral at a probability price.
func collateralForShares(sharesIn *uint256.Uint, priceBps int64) *uint256.Uint {
	return math.MulDiv(sharesIn, math.I64(priceBps), math.I64(math.BPS))
}

// DepositToVault moves share inventory into the vault and mints vault shares.
func DepositToVault(cur realm, marketId string, isYes bool, shareAmount *uint256.Uint, receiver address) *uint256.Uint {
	return DepositToVaultWithDeadline(cur, marketId, isYes, shareAmount, receiver, 0)
}

// DepositToVaultWithDeadline is DepositToVault with a deadline.
func DepositToVaultWithDeadline(cur realm, marketId string, isYes bool, shareAmount *uint256.Uint, receiver address, deadline int64) *uint256.Uint {
	return depositFrom(cur, marketId, isYes, shareAmount, callerAddr(), receiver, deadline)
}

// depositFrom pulls shares from the owner and credits them to the receiver as a
// vault position.
func depositFrom(cur realm, marketId string, isYes bool, shareAmount *uint256.Uint,
	owner, receiver address, deadline int64) *uint256.Uint {
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if shareAmount.IsZero() {
		errors.Fail(errors.Validation, "zero shares")
	}
	if receiver == (address("")) {
		receiver = owner
	}
	pullShares(cur, owner, marketId, isYes, shareAmount)
	return depositHeld(cur, marketId, isYes, shareAmount, receiver)
}

// pullShares moves shares of the owner into the router.
func pullShares(cur realm, owner address, marketId string, isYes bool, amount *uint256.Uint) {
	id := marketId
	if !isYes {
		id = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), owner, thisAddr(), id, amount)
}

// depositHeld credits a deposit whose shares the router already holds, which is
// the case when the router splits collateral itself.
func depositHeld(cur realm, marketId string, isYes bool, shareAmount *uint256.Uint,
	receiver address) *uint256.Uint {
	v := getVault(marketId)
	minted, yesBack, noBack := v.deposit(marketId, receiver, isYes, shareAmount)
	moveOut(cur, marketId, receiver, yesBack, noBack)
	v.LastActivity = nowUnix()
	chain.Emit("VaultDeposit", "marketId", marketId, "user", receiver.String(),
		"isYes", boolString(isYes), "shares", shareAmount.String())
	return minted
}

// WithdrawFromVault redeems both assets in kind. It returns the quantity
// of the deposited token delivered and newly accrued collateral, which stays
// available via ClaimProceeds. PreviewVaultWithdrawal quotes both tokens.
func WithdrawFromVault(cur realm, marketId string, isYes bool, vaultShares *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	return WithdrawFromVaultWithDeadline(cur, marketId, isYes, vaultShares, to, 0)
}

// WithdrawFromVaultWithDeadline is WithdrawFromVault with a deadline and the
// withdrawal cooldown of the source router.
func WithdrawFromVaultWithDeadline(cur realm, marketId string, isYes bool, vaultShares *uint256.Uint, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	return withdrawFor(cur, marketId, isYes, vaultShares, callerAddr(), to, deadline)
}

// withdrawFor redeems units of the owner's position and sends the tokens to the
// recipient.
func withdrawFor(cur realm, marketId string, isYes bool, vaultShares *uint256.Uint,
	owner, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "TIMING deadline passed")
	}
	requireWithdrawCooldown(marketId, owner)
	if vaultShares.IsZero() {
		errors.Fail(errors.Validation, "zero shares")
	}
	if to == (address("")) {
		to = owner
	}
	v := getVault(marketId)
	yesOut, noOut, fees := v.withdraw(getPosition(marketId, owner).stake(isYes), owner, vaultShares)
	v.LastActivity = nowUnix()
	moveOut(cur, marketId, to, yesOut, noOut)
	chain.Emit("VaultWithdraw", "marketId", marketId, "user", owner.String(),
		"isYes", boolString(isYes), "vaultShares", vaultShares.String(),
		"yesOut", yesOut.String(), "noOut", noOut.String())
	if isYes {
		return yesOut, fees
	}
	return noOut, fees
}

// moveOut sends redeemed vault tokens from the router to a holder.
func moveOut(cur realm, marketId string, to address, yesOut, noOut *uint256.Uint) {
	if !yesOut.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, marketId, yesOut)
	}
	if !noOut.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, pamm.GetMarket(marketId).NoId, noOut)
	}
}

// ClaimProceeds pays the collateral a position earned from vault sales.
func ClaimProceeds(cur realm, marketId string, to address) *uint256.Uint {
	requireBootstrapped(marketId)
	caller := callerAddr()
	requireWithdrawCooldown(marketId, caller)
	if to == (address("")) {
		to = caller
	}
	p := getPosition(marketId, caller)
	p.yes.settle()
	p.no.settle()
	total := math.Add(p.yes.pending, p.no.pending)
	if total.IsZero() {
		errors.Fail(errors.State, "nothing to claim")
	}
	p.yes.pending = zero()
	p.no.pending = zero()
	sendCoins(cur, to, total)
	chain.Emit("ProceedsClaimed", "marketId", marketId, "user", caller.String(), "amount", total.String())
	return total
}

func midPrice(marketId string, isYes bool) int64 {
	yes := TwapPriceBps(marketId)
	if isYes {
		return yes
	}
	return math.BPS - yes
}

// Apply the spread after selecting the buyer's side. A complement of the
// spread-adjusted YES price would give the NO buyer a discount instead.
func quoteVaultBuy(marketId string, buyYes bool, collateral *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	v := getVault(marketId)
	available := v.NoShares
	if buyYes {
		available = v.YesShares
	}
	if available.IsZero() || collateral.IsZero() {
		return zero(), zero()
	}
	price := buyPrice(midPrice(marketId, buyYes))
	fill := math.Min(sharesForCollateral(collateral, price), available)
	cost := collateralForShares(fill, price)
	if cost.IsZero() {
		return zero(), zero()
	}
	return fill, cost
}

// sellToVault fills a buyer from the vault inventory of the bought side.
func sellToVault(cur realm, marketId string, buyYes bool, collateralIn *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	fillShares, usedCollateral := quoteVaultBuy(marketId, buyYes, collateralIn)
	if fillShares.IsZero() {
		return zero(), zero()
	}
	v := getVault(marketId)
	id := pamm.GetMarket(marketId).NoId
	if buyYes {
		id = marketId
	}
	v.sell(buyYes, fillShares, usedCollateral)
	v.LastActivity = nowUnix()
	shares.Move(cross(cur), thisAddr(), to, id, fillShares)
	return fillShares, usedCollateral
}

// Buy executes a buy order with vault first ordering.
func Buy(cur realm, marketId string, buyYes bool, collateralIn, minSharesOut *uint256.Uint, to address) (*uint256.Uint, string) {
	return buyFor(cur, marketId, buyYes, collateralIn, minSharesOut, callerAddr(), to)
}

// buyFor executes a buy order paid with collateral that the router holds for the
// payer.
func buyFor(cur realm, marketId string, buyYes bool, collateralIn, minSharesOut *uint256.Uint,
	payer, to address) (*uint256.Uint, string) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if collateralIn.IsZero() {
		errors.Fail(errors.Validation, "zero collateral")
	}
	if to == (address("")) {
		to = payer
	}
	return buyWithCollateral(cur, marketId, buyYes, collateralIn, minSharesOut, payer, to)
}

// buyWithCollateral routes collateral that the router already holds through the
// vault, the AMM, and the mint path, and refunds what no venue takes to the
// payer. The orderbook sweep calls it for the part of an order that the price
// levels did not fill.
func buyWithCollateral(cur realm, marketId string, buyYes bool, collateralIn, minSharesOut *uint256.Uint,
	payer, to address) (*uint256.Uint, string) {
	total := zero()
	source := ""

	// Venue 1: vault inventory of the bought side.
	otcShares, otcCollateral := sellToVault(cur, marketId, buyYes, collateralIn, to)
	remaining := math.Sub(collateralIn, otcCollateral)
	total = math.Add(total, otcShares)
	if !otcShares.IsZero() {
		source = "otc"
	}

	// Venue 2: route only if the actual opposite-leg swap would produce shares.
	if !quoteAmmBuy(marketId, buyYes, remaining).IsZero() {
		amt := mintAndSwap(cur, marketId, buyYes, remaining, to)
		total = math.Add(total, amt)
		if source == "" {
			source = "amm"
		} else {
			source = "mult"
		}
		remaining = zero()
	}

	// Venue 3: mint, which splits collateral and deposits the opposite side. The
	// mint is closed near the close time and while the vault runs a large
	// imbalance, so the remainder returns to the payer instead.
	if !remaining.IsZero() && shouldUseVaultMint(marketId, buyYes) {
		minted := mintDirect(cur, marketId, buyYes, remaining, to)
		total = math.Add(total, minted)
		if source == "" {
			source = "mint"
		} else if source != "mint" {
			source = "mult"
		}
		remaining = zero()
	} else if !remaining.IsZero() {
		sendCoins(cur, payer, remaining)
		if source == "" {
			source = "refund"
		} else {
			source = "mult"
		}
		remaining = zero()
	}

	if total.Lt(minSharesOut) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	return total, source
}

// mintAndSwap splits collateral inside the market realm and swaps the opposite
// leg for the desired side.
func mintAndSwap(cur realm, marketId string, buyYes bool, collateral *uint256.Uint, to address) *uint256.Uint {
	fundPamm(cur, collateral)
	if buyYes {
		return pamm.BuyYes(cross(cur), marketId, collateral, zero(), zero(), FeeIdOf(marketId), to, 0)
	}
	return pamm.BuyNo(cross(cur), marketId, collateral, zero(), zero(), FeeIdOf(marketId), to, 0)
}

// mintDirect splits collateral and hands the desired shares to the buyer while
// depositing the opposite shares into the vault.
func mintDirect(cur realm, marketId string, buyYes bool, collateral *uint256.Uint, to address) *uint256.Uint {
	// The market realm takes the collateral and mints to the router.
	fundPamm(cur, collateral)
	pamm.Split(cross(cur), marketId, collateral, thisAddr())
	desiredId := marketId
	if !buyYes {
		desiredId = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), thisAddr(), to, desiredId, collateral)
	// The opposite side is deposited into the vault for the buyer, which keeps
	// the vault inventory backed and lets the buyer earn the spread later.
	depositHeld(cur, marketId, !buyYes, collateral, to)
	chain.Emit("MintAndVault", "marketId", marketId, "user", to.String(),
		"isYes", boolString(buyYes), "shares", collateral.String())
	return collateral
}

// Sell executes a sell order: AMM first, then merge, with a vault OTC leg when
// the seller holds the scarce side.
func Sell(cur realm, marketId string, sellYes bool, sharesIn, minOut *uint256.Uint, to address) (*uint256.Uint, string) {
	return sellFrom(cur, marketId, sellYes, sharesIn, minOut, callerAddr(), to)
}

// sellFrom pulls a position from the seller and sells it.
func sellFrom(cur realm, marketId string, sellYes bool, sharesIn, minOut *uint256.Uint,
	seller, to address) (*uint256.Uint, string) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	if sharesIn.IsZero() {
		errors.Fail(errors.Validation, "zero shares")
	}
	if to == (address("")) {
		to = seller
	}
	pullShares(cur, seller, marketId, sellYes, sharesIn)
	return sellHeld(cur, marketId, sellYes, sharesIn, minOut, seller, to)
}

// sellHeld routes a position that the router already holds for the seller
// through the AMM, the merge solver, and the vault inventory. Collateral goes to
// the recipient and unmerged shares return to the seller. The orderbook sweep
// calls it for the part of an order that the price levels did not take.
func sellHeld(cur realm, marketId string, sellYes bool, sharesIn, minOut *uint256.Uint,
	seller, to address) (*uint256.Uint, string) {
	poolId, yesIsId0 := poolFor(marketId)
	// The pool reserves of the two sides in token order.
	r0, r1 := amm.Reserves(poolId)
	sellIsToken0 := yesIsId0
	if !sellYes {
		sellIsToken0 = !yesIsId0
	}
	rIn := r1
	rOut := r0
	if sellIsToken0 {
		rIn = r0
		rOut = r1
	}
	feeBps := amm.CurrentFeeBps(poolId, nowUnix())
	if feeBps > math.BPS {
		errors.Fail(errors.Halted, "market is halted")
	}

	source := "amm"
	collateralOut := zero()
	if rIn.IsZero() || rOut.IsZero() {
		// No pool liquidity, so the whole position is merged by minting the
		// opposite side. This can only succeed when the market is open, and the
		// opposite side is bought with fresh collateral.
		collateralOut = mergeByMint(cur, marketId, sellYes, sharesIn, to)
		source = "mint"
	} else {
		swapAmount := rmath.CalcSwapAmountForMerge(sharesIn, rIn, rOut, feeBps)
		if swapAmount.IsZero() {
			collateralOut = mergeByMint(cur, marketId, sellYes, sharesIn, to)
			source = "mint"
		} else {
			zeroForOne := sellIsToken0
			amountOut := amm.SwapExactIn(cross(cur), thisAddr(), poolId, swapAmount, uint256.Zero(),
				zeroForOne, thisAddr(), nowUnix(), runtime.ChainHeight())
			remaining := math.Sub(sharesIn, swapAmount)
			merged := math.Min(remaining, amountOut)
			// Merge the balanced pair into collateral through the market realm.
			collateralOut = mergePair(cur, marketId, merged, to)
			// Return leftovers to the seller.
			leftoverYes := zero()
			leftoverNo := zero()
			if sellYes {
				leftoverYes = math.Sub(remaining, merged)
				leftoverNo = math.Sub(amountOut, merged)
			} else {
				leftoverNo = math.Sub(remaining, merged)
				leftoverYes = math.Sub(amountOut, merged)
			}
			if !leftoverYes.IsZero() {
				shares.Move(cross(cur), thisAddr(), seller, marketId, leftoverYes)
			}
			if !leftoverNo.IsZero() {
				shares.Move(cross(cur), thisAddr(), seller, pamm.GetMarket(marketId).NoId, leftoverNo)
			}
			source = "amm"
		}
	}
	if collateralOut.Lt(minOut) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	return collateralOut, source
}

// mergePair burns a balanced pair held by the router and pays collateral to the
// seller.
func mergePair(cur realm, marketId string, amount *uint256.Uint, to address) *uint256.Uint {
	if amount.IsZero() {
		return zero()
	}
	merged, out := pamm.Merge(cross(cur), marketId, amount, to)
	_ = out
	return merged
}

// mergeByMint acquires the opposite side from the vault inventory and merges
// the pair. The budget pays the vault LPs at the spread price, so the market
// maker ends flat and the seller receives collateral without a pool.
func mergeByMint(cur realm, marketId string, sellYes bool, amount *uint256.Uint, to address) *uint256.Uint {
	v := getVault(marketId)
	available := v.NoShares
	if !sellYes {
		available = v.YesShares
	}
	if available.Lt(amount) {
		errors.Fail(errors.State, "vault lacks the opposite side for the merge")
	}
	priceBps := buyPrice(midPrice(marketId, !sellYes))
	cost := collateralForShares(amount, priceBps)
	if v.Budget.Lt(cost) {
		errors.Fail(errors.State, "rebalance budget too small")
	}
	// The vault LPs sell the opposite side for budget collateral.
	v.Budget = math.Sub(v.Budget, cost)
	v.sell(!sellYes, amount, cost)
	merged := mergePair(cur, marketId, amount, to)
	return merged
}

// FundBudget posts collateral that lets the router buy back the scarce side.
func FundBudget(cur realm, marketId string, amount *uint256.Uint) {
	requireBootstrapped(marketId)
	v := getVault(marketId)
	v.Budget = math.Add(v.Budget, amount)
	v.LastActivity = nowUnix()
	chain.Emit("BudgetFunded", "marketId", marketId, "amount", amount.String())
}

// QuoteBuy quotes a buy order against vault and AMM without executing it.
func QuoteBuy(marketId string, buyYes bool, collateral *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	vaultShares, used := quoteVaultBuy(marketId, buyYes, collateral)
	ammShares := quoteAmmBuy(marketId, buyYes, math.Sub(collateral, used))
	return math.Add(vaultShares, ammShares), vaultShares
}

// A buy keeps one side of a split and swaps the opposite side into it.
// Use the pool's quote so execution and both router views round identically.
func quoteAmmBuy(marketId string, buyYes bool, collateral *uint256.Uint) *uint256.Uint {
	if collateral.IsZero() {
		return zero()
	}
	poolId, yesIs0 := poolFor(marketId)
	zeroForOne := buyYes != yesIs0
	now := nowUnix()
	swapped := amm.QuoteExactIn(poolId, collateral, zeroForOne, now)
	if swapped.IsZero() {
		return zero()
	}
	limit := amm.MaxPriceImpactBps(poolId)
	if limit != 0 && amm.PriceImpactOf(poolId, collateral, zeroForOne, now) > limit {
		return zero()
	}
	return math.Add(collateral, swapped)
}

// QuoteSell quotes a sell order.
func QuoteSell(marketId string, sellYes bool, sharesIn *uint256.Uint) *uint256.Uint {
	requireBootstrapped(marketId)
	poolId, yesIsId0 := poolFor(marketId)
	r0, r1 := amm.Reserves(poolId)
	sellIsToken0 := yesIsId0
	if !sellYes {
		sellIsToken0 = !yesIsId0
	}
	rIn := r1
	rOut := r0
	if sellIsToken0 {
		rIn = r0
		rOut = r1
	}
	fee := amm.CurrentFeeBps(poolId, nowUnix())
	if fee > math.BPS {
		return zero()
	}
	swapAmount := rmath.CalcSwapAmountForMerge(sharesIn, rIn, rOut, fee)
	if swapAmount.IsZero() {
		return zero()
	}
	amountOut := amm.QuoteExactIn(poolId, swapAmount, sellIsToken0, nowUnix())
	remaining := math.Sub(sharesIn, swapAmount)
	merged := math.Min(remaining, amountOut)
	return merged
}

// VaultState returns the vault inventory.
func VaultState(marketId string) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	v := getVault(marketId)
	return v.YesShares.Clone(), v.NoShares.Clone(), v.Budget.Clone()
}

// PositionOf returns the vault position of a user.
func PositionOf(marketId string, user address) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := getPositionIfAny(marketId, user)
	if p == nil {
		return zero(), zero(), zero()
	}
	return p.yes.units.Clone(), p.no.units.Clone(), math.Add(p.yes.claimable(), p.no.claimable())
}

// Every token belongs to exactly one deposit basket, including after swaps.
func invariantOk(marketId string) bool {
	v := getVault(marketId)
	return (!v.yes.units.IsZero() || v.yes.empty()) &&
		(!v.no.units.IsZero() || v.no.empty()) &&
		v.YesShares.Eq(math.Add(v.yes.yes, v.no.yes)) &&
		v.NoShares.Eq(math.Add(v.yes.no, v.no.no))
}

// BootstrapWindow is the window before the close time in which the mint path is
// closed. It is BOOTSTRAP_WINDOW of the source router, four hours.
const BootstrapWindow int64 = 4 * 3600

// shouldUseVaultMint decides whether the mint fallback may serve a buy. The
// source router applies three rules: no mint inside the bootstrap window, no
// mint that deepens an imbalance beyond twice the smaller side, and a mint that
// replenishes an empty side only when the buy takes the scarce side.
func shouldUseVaultMint(marketId string, buyYes bool) bool {
	return canMintAfterFill(marketId, buyYes, zero())
}

// A quote must simulate inventory already consumed by the vault leg.
func canMintAfterFill(marketId string, buyYes bool, filled *uint256.Uint) bool {
	m := pamm.GetMarket(marketId)
	if m.Close < nowUnix()+BootstrapWindow {
		return false
	}
	v := getVault(marketId)
	yesShares, noShares := v.YesShares, v.NoShares
	if buyYes {
		yesShares = math.Sub(yesShares, filled)
	} else {
		noShares = math.Sub(noShares, filled)
	}
	if yesShares.IsZero() && noShares.IsZero() {
		return true
	}
	if yesShares.IsZero() {
		return !buyYes
	}
	if noShares.IsZero() {
		return buyYes
	}
	larger := yesShares
	smaller := noShares
	if noShares.Gt(yesShares) {
		larger = noShares
		smaller = yesShares
	}
	if larger.Gt(math.Mul(smaller, math.I64(2))) {
		return false
	}
	if yesShares.Eq(noShares) {
		return true
	}
	// Only a buy of the abundant side may mint, because the deposit lands on the
	// scarce side and narrows the imbalance.
	return buyYes != yesShares.Lt(noShares)
}

func boolString(v bool) string {
	if v {
		return "true"
	}
	return "false"
}

// Render shows the router state of one market.
func Render(path string) string {
	var b strings.Builder
	b.WriteString("# Gauge router\n\n")
	if path == "" {
		b.WriteString("bootstrapped markets: " + strconv.Itoa(markets.Size()) + "\n")
		markets.Iterate("", "", func(key string, value any) bool {
			v := getVault(key)
			b.WriteString("\n## " + key + "\n")
			b.WriteString("- vault yes: " + v.YesShares.String() + "\n")
			b.WriteString("- vault no: " + v.NoShares.String() + "\n")
			b.WriteString("- budget: " + v.Budget.String() + "\n")
			b.WriteString("- twap bps: " + strconv.FormatInt(TwapPriceBps(key), 10) + "\n")
			return false
		})
		return b.String()
	}
	requireBootstrapped(path)
	v := getVault(path)
	b.WriteString("\nmarket " + path + "\n")
	b.WriteString("- vault yes: " + v.YesShares.String() + "\n")
	b.WriteString("- vault no: " + v.NoShares.String() + "\n")
	b.WriteString("- budget: " + v.Budget.String() + "\n")
	b.WriteString("- twap bps: " + strconv.FormatInt(TwapPriceBps(path), 10) + "\n")
	b.WriteString("- invariant ok: " + boolString(invariantOk(path)) + "\n")
	return b.String()
}

// Op is one operation in a multicast. Gno realms cannot accept raw calldata, so
// the master router multicall is expressed as a typed operation list with the
// same cumulative collateral accounting as MasterRouter.sol.
//
// The kinds are "buy", "sell", "deposit", and "withdraw" for the vault and the
// router venues; "split", "merge", and "claim" for the collateral market; and
// "ask", "bid", "fillAsk", and "sellBid" for the order book. PriceBps carries the
// price of the order book kinds and is zero otherwise.
type Op struct {
	Kind     string
	MarketId string
	BuyYes   bool
	Amount   *uint256.Uint
	MinOut   *uint256.Uint
	PriceBps int64
}

func originSendOf(denom string) *uint256.Uint {
	for _, coin := range unsafe.OriginSend() {
		if coin.Denom == denom {
			return uint256.NewUint(uint64(coin.Amount))
		}
	}
	return zero()
}

// fundOrderbook moves collateral from the router to the order book.
func fundOrderbook(cur realm, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	if selfCoin() < n {
		errors.Fail(errors.Transfer, "router balance below the order size")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), orderbookAddr(),
		chain.NewCoins(chain.NewCoin(Denom, n)))
}

// mergeForCaller pulls a balanced pair from the caller and merges it into
// collateral for the recipient.
func mergeForCaller(cur realm, marketId string, amount *uint256.Uint, to address) {
	if amount.IsZero() {
		errors.Fail(errors.Validation, "zero amount")
	}
	caller := callerAddr()
	m := pamm.GetMarket(marketId)
	shares.Move(cross(cur), caller, thisAddr(), m.Id, amount)
	shares.Move(cross(cur), caller, thisAddr(), m.NoId, amount)
	pamm.Merge(cross(cur), marketId, amount, to)
}

// claimForCaller moves the winning shares of the caller to the router and claims
// them for the recipient.
func claimForCaller(cur realm, marketId string, to address) {
	caller := callerAddr()
	m := pamm.GetMarket(marketId)
	if !m.Resolved {
		errors.Fail(errors.State, "market not resolved")
	}
	winId := m.NoId
	if m.Outcome {
		winId = m.Id
	}
	held := shares.BalanceOf(caller, winId)
	if held.IsZero() {
		errors.Fail(errors.State, "nothing to claim")
	}
	shares.Move(cross(cur), caller, thisAddr(), winId, held)
	// The router may also hold winning inventory for vault providers.
	pamm.ClaimAmount(cross(cur), marketId, held, to)
}

// Multicall executes a list of operations with one collateral envelope. Every
// collateral consuming operation draws from the sent envelope, and the unused
// remainder is refunded to the caller at the end. Returning more than the
// envelope is impossible, which is the overflow guard of MasterRouter.sol.
//
// Every operation acts for the caller: shares come from the caller's balance
// and withdrawals redeem the caller's vault position. The orderbook takes
// shares from the router, so the ask and sellBid operations move the caller's
// shares to the router first.
func Multicall(cur realm, ops []Op, to address) (*uint256.Uint, *uint256.Uint) {
	caller := callerAddr()
	if to == (address("")) {
		to = caller
	}
	envelope := originSendOf(Denom)
	available := envelope.Clone()
	totalShares := zero()
	totalCollateral := zero()

	for _, op := range ops {
		switch op.Kind {
		case "buy":
			if op.Amount.Gt(available) {
				errors.Fail(errors.Transfer, "multicall exceeds the collateral envelope")
			}
			sharesOut, _ := buyFor(cur, op.MarketId, op.BuyYes, op.Amount, op.MinOut, caller, to)
			available = math.Sub(available, op.Amount)
			totalShares = math.Add(totalShares, sharesOut)
		case "sell":
			collateralOut, _ := sellFrom(cur, op.MarketId, op.BuyYes, op.Amount, op.MinOut, caller, to)
			totalCollateral = math.Add(totalCollateral, collateralOut)
		case "deposit":
			depositFrom(cur, op.MarketId, op.BuyYes, op.Amount, caller, to, 0)
		case "withdraw":
			withdrawFor(cur, op.MarketId, op.BuyYes, op.Amount, caller, to, 0)
		case "split":
			if op.Amount.Gt(available) {
				errors.Fail(errors.Transfer, "multicall exceeds the collateral envelope")
			}
			fundPamm(cur, op.Amount)
			pamm.Split(cross(cur), op.MarketId, op.Amount, to)
			available = math.Sub(available, op.Amount)
		case "merge":
			mergeForCaller(cur, op.MarketId, op.Amount, to)
		case "claim":
			claimForCaller(cur, op.MarketId, to)
		case "ask":
			pullShares(cur, caller, op.MarketId, op.BuyYes, op.Amount)
			orderbook.DepositShares(cross(cur), op.MarketId, op.BuyYes, op.Amount, op.PriceBps, to)
		case "bid":
			if op.Amount.Gt(available) {
				errors.Fail(errors.Transfer, "multicall exceeds the collateral envelope")
			}
			fundOrderbook(cur, op.Amount)
			orderbook.CreateBidPool(cross(cur), op.MarketId, op.Amount, op.BuyYes, op.PriceBps, to)
			available = math.Sub(available, op.Amount)
		case "fillAsk":
			collateral := math.MulDivUp(op.Amount, math.I64(op.PriceBps), math.I64(math.BPS))
			if collateral.Gt(available) {
				errors.Fail(errors.Transfer, "multicall exceeds the collateral envelope")
			}
			fundOrderbook(cur, collateral)
			orderbook.FillAsk(cross(cur), op.MarketId, op.BuyYes, op.PriceBps, op.Amount,
				uint256.Zero(), to, 0)
			available = math.Sub(available, collateral)
			totalShares = math.Add(totalShares, op.Amount)
		case "sellBid":
			pullShares(cur, caller, op.MarketId, op.BuyYes, op.Amount)
			_, sold := orderbook.SellToBid(cross(cur), op.MarketId, op.BuyYes, op.PriceBps,
				op.Amount, uint256.Zero(), to, 0)
			totalCollateral = math.Add(totalCollateral, sold)
		default:
			errors.Fail(errors.NotFound, "unknown multicast operation")
		}
	}

	// Refund the unused envelope. The router holds the coins because the message
	// credited them before execution.
	if !available.IsZero() {
		if uint256.NewUint(uint64(selfCoin())).Lt(available) {
			errors.Fail(errors.Transfer, "refund exceeds the router balance")
		}
		sendCoins(cur, caller, available)
	}
	return totalShares, totalCollateral
}
