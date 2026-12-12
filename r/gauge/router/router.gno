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

// Vault is the share inventory of a market: a YES side and a NO side, each
// holding only its own token, and the rebalance budget.
type Vault struct {
	yes, no      *vaultSide
	LastActivity int64
	Budget       *uint256.Uint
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
	yes, no     *sideStake
	LastDeposit int64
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
		p := &Position{yes: newSideStake(), no: newSideStake()}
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
	feeId string, collateralForLP int64, to address,
) (string, string) {
	seed := math.Amount("collateralForLP", collateralForLP)
	if !seed.IsZero() {
		requirePayment(cur, seed)
	}
	marketId, noId := pamm.CreateMarket(cross(cur), description, resolver, Denom, close, canClose)
	if !seed.IsZero() {
		fundPamm(cur, seed)
		pamm.SplitAndAddLiquidity(cross(cur), marketId, seed, feeId,
			uint256.Zero(), uint256.Zero(), uint256.Zero(), to, 0)
	} else {
		pamm.EnsurePool(cross(cur), marketId, feeId)
	}
	markets.Set(marketId, true)
	feeIds.Set(marketId, feeId)
	vaults.Set(marketId, &Vault{
		yes:          newVaultSide(),
		no:           newVaultSide(),
		LastActivity: nowUnix(),
		Budget:       zero(),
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
	if !seed.IsZero() {
		runtime.AssertOriginCall()
	}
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

// DepositToVault moves shares of one side into the vault as a deposit of the
// receiver. It returns the shares added to the receiver's deposit; vault units
// are compounded shares, so this equals shareAmount. A receiver other than the
// caller must not hold a vault deposit or pending collateral yet, and the
// deposit starts its withdrawal cooldown.
func DepositToVault(cur realm, marketId string, isYes bool, shareAmount *uint256.Uint, receiver address) *uint256.Uint {
	return DepositToVaultWithDeadline(cur, marketId, isYes, shareAmount, receiver, 0)
}

// DepositToVaultWithDeadline is DepositToVault with a deadline.
func DepositToVaultWithDeadline(cur realm, marketId string, isYes bool, shareAmount *uint256.Uint, receiver address, deadline int64) *uint256.Uint {
	return depositFrom(cur, marketId, isYes, shareAmount, callerAddr(), receiver, deadline)
}

// depositFrom pulls shares from the owner and credits them to the receiver as a
// vault deposit.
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
	requireDepositReceiver(marketId, owner, receiver)
	pullShares(cur, owner, marketId, isYes, shareAmount)
	return depositHeld(marketId, isYes, shareAmount, receiver)
}

// pullShares moves shares of the owner into the router.
func pullShares(cur realm, owner address, marketId string, isYes bool, amount *uint256.Uint) {
	id := marketId
	if !isYes {
		id = pamm.GetMarket(marketId).NoId
	}
	shares.Move(cross(cur), owner, thisAddr(), id, amount)
}

// requireDepositReceiver lets a payer deposit for another receiver only while
// the receiver has no deposit and no pending collateral on either side.
// Otherwise the payer could restart the cooldown that the receiver's
// withdrawals and claims wait for.
func requireDepositReceiver(marketId string, payer, receiver address) {
	if receiver == payer {
		return
	}
	if p := getPositionIfAny(marketId, receiver); p != nil && p.hasPosition() {
		errors.Fail(errors.Unauthorized, "receiver already has a vault position; only the receiver can add to it")
	}
}

// depositHeld credits a deposit whose shares the router already holds, which is
// the case when the router splits collateral itself. The deposit starts the
// receiver's withdrawal cooldown. Callers check requireDepositReceiver first.
func depositHeld(marketId string, isYes bool, shareAmount *uint256.Uint, receiver address) *uint256.Uint {
	v := getVault(marketId)
	p := getPosition(marketId, receiver)
	v.side(isYes).deposit(p.stake(isYes), shareAmount)
	p.LastDeposit = nowUnix()
	v.LastActivity = nowUnix()
	chain.Emit("VaultDeposit", "marketId", marketId, "user", receiver.String(),
		"isYes", boolString(isYes), "shares", shareAmount.String())
	return shareAmount.Clone()
}

// WithdrawFromVault takes up to vaultShares of the caller's compounded deposit
// on one side, in that side's token. It returns the shares delivered and the
// collateral newly settled by the withdrawal, which stays available via
// ClaimProceeds.
func WithdrawFromVault(cur realm, marketId string, isYes bool, vaultShares *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	return WithdrawFromVaultWithDeadline(cur, marketId, isYes, vaultShares, to, 0)
}

// WithdrawFromVaultWithDeadline is WithdrawFromVault with a deadline and the
// withdrawal cooldown of the source router.
func WithdrawFromVaultWithDeadline(cur realm, marketId string, isYes bool, vaultShares *uint256.Uint, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	return withdrawFor(cur, marketId, isYes, vaultShares, callerAddr(), to, deadline)
}

// withdrawFor takes up to vaultShares of the owner's compounded deposit on one
// side and sends them to the recipient.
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
	p := getPositionIfAny(marketId, owner)
	if p == nil {
		errors.Fail(errors.State, "no vault position")
	}
	v := getVault(marketId)
	st := p.stake(isYes)
	if st.amount.IsZero() {
		errors.Fail(errors.State, "no vault deposit on this side")
	}
	// A deposit that compounded to zero pays no shares, but the withdrawal still
	// settles its collateral and removes it from the side.
	before := st.pending.Clone()
	out := v.side(isYes).withdraw(st, vaultShares)
	earned := math.Sub(st.pending, before)
	v.LastActivity = nowUnix()
	if isYes {
		moveOut(cur, marketId, to, out, zero())
	} else {
		moveOut(cur, marketId, to, zero(), out)
	}
	chain.Emit("VaultWithdraw", "marketId", marketId, "user", owner.String(),
		"isYes", boolString(isYes), "vaultShares", vaultShares.String(), "shares", out.String())
	return out, earned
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

// ClaimProceeds pays the collateral a position earned from vault sales and
// budget distributions on both sides. It does not settle: the deposits, their
// snapshots and the vault sides stay as they are, so the time of a claim does
// not change what any provider earns later, and a claim never removes a
// deposit.
func ClaimProceeds(cur realm, marketId string, to address) *uint256.Uint {
	requireBootstrapped(marketId)
	caller := callerAddr()
	requireWithdrawCooldown(marketId, caller)
	if to == (address("")) {
		to = caller
	}
	p := getPositionIfAny(marketId, caller)
	if p == nil {
		errors.Fail(errors.State, "nothing to claim")
	}
	v := getVault(marketId)
	v.yes.claim(p.yes)
	v.no.claim(p.no)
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
// spread-adjusted YES price would give the NO buyer a discount instead. The
// vault offers what the bought side has for sale: all but one share while it
// has a deposit.
func quoteVaultBuy(marketId string, buyYes bool, collateral *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	available := getVault(marketId).side(buyYes).forSale()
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

// sellToVault fills a buyer from the vault inventory of the bought side. The
// fill is a sale on that side: its depositors give up the shares and earn the
// collateral.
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
	v.side(buyYes).sale(fillShares, usedCollateral)
	v.LastActivity = nowUnix()
	shares.Move(cross(cur), thisAddr(), to, id, fillShares)
	return fillShares, usedCollateral
}

// Buy executes a buy order with vault first ordering. When the mint fallback
// serves the order, the opposite side becomes a vault deposit of the
// recipient, so a recipient other than the caller must not hold one yet.
func Buy(cur realm, marketId string, buyYes bool, collateralIn, minSharesOut int64, to address) (*uint256.Uint, string) {
	collateral := math.Amount("collateralIn", collateralIn)
	minShares := math.Amount("minSharesOut", minSharesOut)
	requirePayment(cur, collateral)
	out, source := buyFor(cur, marketId, buyYes, collateral, minShares, callerAddr(), to)
	runtime.AssertOriginCall()
	return out, source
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
		minted := mintDirect(cur, marketId, buyYes, remaining, payer, to)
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
// depositing the opposite shares into the vault for the buyer.
func mintDirect(cur realm, marketId string, buyYes bool, collateral *uint256.Uint, payer, to address) *uint256.Uint {
	requireDepositReceiver(marketId, payer, to)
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
	depositHeld(marketId, !buyYes, collateral, to)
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
	side := v.side(!sellYes)
	if side.forSale().Lt(amount) {
		errors.Fail(errors.State, "vault lacks the opposite side for the merge")
	}
	priceBps := buyPrice(midPrice(marketId, !sellYes))
	cost := collateralForShares(amount, priceBps)
	if v.Budget.Lt(cost) {
		errors.Fail(errors.State, "rebalance budget too small")
	}
	// The opposite side's depositors sell it for budget collateral.
	v.Budget = math.Sub(v.Budget, cost)
	side.sale(amount, cost)
	merged := mergePair(cur, marketId, amount, to)
	return merged
}

// FundBudget posts collateral that lets the router buy back the scarce side.
// It is allowed only while the market trades, so settlement distributes the
// budget once.
func FundBudget(cur realm, marketId string, amount int64) {
	budget := math.Amount("amount", amount)
	requirePayment(cur, budget)
	requireBootstrapped(marketId)
	requireOpen(marketId)
	v := getVault(marketId)
	v.Budget = math.Add(v.Budget, budget)
	v.LastActivity = nowUnix()
	chain.Emit("BudgetFunded", "marketId", marketId, "amount", budget.String())
	runtime.AssertOriginCall()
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

// VaultState returns the shares each vault side holds (D of the YES and the NO
// side) and the rebalance budget.
func VaultState(marketId string) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	v := getVault(marketId)
	return v.yes.total.Clone(), v.no.total.Clone(), v.Budget.Clone()
}

// PositionOf returns a user's compounded deposits on the YES and the NO side,
// in whole shares, and the collateral the user can claim.
func PositionOf(marketId string, user address) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := getPositionIfAny(marketId, user)
	if p == nil {
		return zero(), zero(), zero()
	}
	v := getVault(marketId)
	return v.yes.compounded(p.yes), v.no.compounded(p.no),
		math.Add(v.yes.claimable(p.yes), v.no.claimable(p.no))
}

// HasYesDeposit reports whether the user has a deposit recorded on the YES
// side, including one whose whole shares read zero. Such a deposit keeps
// FinalizeMarket waiting until its owner withdraws it.
func HasYesDeposit(marketId string, user address) bool {
	return hasDeposit(marketId, user, true)
}

// HasNoDeposit reports whether the user has a deposit recorded on the NO side,
// including one whose whole shares read zero.
func HasNoDeposit(marketId string, user address) bool {
	return hasDeposit(marketId, user, false)
}

func hasDeposit(marketId string, user address, isYes bool) bool {
	requireBootstrapped(marketId)
	p := getPositionIfAny(marketId, user)
	return p != nil && !p.stake(isYes).amount.IsZero()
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
	yesShares, noShares := v.yes.total, v.no.total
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
			b.WriteString("- vault yes: " + v.yes.total.String() + "\n")
			b.WriteString("- vault no: " + v.no.total.String() + "\n")
			b.WriteString("- budget: " + v.Budget.String() + "\n")
			b.WriteString("- twap bps: " + strconv.FormatInt(TwapPriceBps(key), 10) + "\n")
			return false
		})
		return b.String()
	}
	requireBootstrapped(path)
	v := getVault(path)
	b.WriteString("\nmarket " + path + "\n")
	b.WriteString("- vault yes: " + v.yes.total.String() + "\n")
	b.WriteString("- vault no: " + v.no.total.String() + "\n")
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

// requirePayment checks that the caller paid the collateral an entry point is
// about to spend. Only a direct user call can pay: in a MsgCall the chain
// credits the sent coins to this realm before execution. A MsgRun script also
// reports its coins in OriginSend, but they stay with the script's caller, so
// IsUserCall is required rather than IsUser. The coins must be exactly the
// collateral, in this denom only, so nothing is left stranded here.
//
// The entry point also calls runtime.AssertOriginCall in its own body, because
// that assertion counts call frames and fails from inside a helper. It runs at
// the end of the body: a message is atomic, so its failure reverts everything
// the call did, and the checks before it still report their own errors.
func requirePayment(cur realm, amount *uint256.Uint) {
	if !cur.Previous().IsUserCall() {
		errors.Fail(errors.Unauthorized, "collateral can only be paid by a direct user call")
	}
	for _, coin := range unsafe.OriginSend() {
		if coin.Denom != Denom {
			errors.Fail(errors.Transfer, "the call sent a coin other than the collateral")
		}
	}
	if !originSendOf(Denom).Eq(amount) {
		errors.Fail(errors.Transfer, "the call must send exactly the collateral it spends")
	}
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
// Only a direct user call has an envelope: its coins reached this realm before
// execution. For any other caller, such as a MsgRun script or a realm, the
// envelope is zero, so collateral consuming operations fail. A user call that
// sends a coin other than the collateral is refused, as for single calls, so
// that coin is not stranded here.
//
// Every operation acts for the caller: shares come from the caller's balance
// and withdrawals redeem the caller's vault position. A deposit credited to a
// recipient other than the caller requires that the recipient holds no vault
// deposit and no pending collateral. The orderbook takes
// shares from the router, so the ask and sellBid operations move the caller's
// shares to the router first.
func Multicall(cur realm, ops []Op, to address) (*uint256.Uint, *uint256.Uint) {
	caller := callerAddr()
	if to == (address("")) {
		to = caller
	}
	paid := cur.Previous().IsUserCall() && len(unsafe.OriginSend()) > 0
	envelope := zero()
	if paid {
		for _, coin := range unsafe.OriginSend() {
			if coin.Denom != Denom {
				errors.Fail(errors.Transfer, "the call sent a coin other than the collateral")
			}
		}
		envelope = originSendOf(Denom)
	}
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
			orderbook.CreateBidPool(cross(cur), op.MarketId, math.ToInt64(op.Amount), op.BuyYes, op.PriceBps, to)
			available = math.Sub(available, op.Amount)
		case "fillAsk":
			collateral := math.MulDivUp(op.Amount, math.I64(op.PriceBps), math.I64(math.BPS))
			if collateral.Gt(available) {
				errors.Fail(errors.Transfer, "multicall exceeds the collateral envelope")
			}
			fundOrderbook(cur, collateral)
			orderbook.FillAsk(cross(cur), op.MarketId, op.BuyYes, op.PriceBps, math.ToInt64(op.Amount),
				0, to, 0)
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
	if paid {
		runtime.AssertOriginCall()
	}
	return totalShares, totalCollateral
}
