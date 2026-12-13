// Package router is the market making router of Gauge.
//
// It ports PMHookRouter and PMRouter. Each bootstrapped market gets a vault of
// shares that liquidity providers deposit and an incentive budget that the
// providers earn by the inventory they supply over time (settlement.gno). A
// buyer is filled by the vault first, at the pool's recent high and only while
// the pool's depth covers the offer (price.gno), then by the AMM, then by a mint
// fallback. A seller is filled by the AMM: the router swaps the part of the
// position that merges the most pairs with the rest, by the pool's own quote
// and price impact rule (mergeSwap), and merges the balanced pair into
// collateral. A sale with no such route is refused, and nothing else pays for
// it.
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
// twenty four hours when the deposit landed within twelve hours of the close
// then scheduled. The deposit stores its cooldown (startCooldown), so an early
// close does not change it.
const (
	WithdrawCooldown     int64 = 6 * 3600
	LateWithdrawCooldown int64 = 24 * 3600
	LateDepositWindow    int64 = 12 * 3600
)

// depositCooldown returns the cooldown that a deposit landing now starts, from
// the market's close as currently scheduled.
func depositCooldown(marketId string) int64 {
	closeAt := pamm.GetMarket(marketId).Close
	now := nowUnix()
	if now > closeAt || closeAt-now < LateDepositWindow {
		return LateWithdrawCooldown
	}
	return WithdrawCooldown
}

// startCooldown records a deposit that lands now with the given cooldown. A
// cooldown already running ends no sooner than it did, so a later deposit never
// shortens it.
func (p *Position) startCooldown(cooldown int64) {
	now := nowUnix()
	if left := p.cooldownLeft(now); left > cooldown {
		cooldown = left
	}
	p.LastDeposit = now
	p.Cooldown = cooldown
}

// cooldownLeft returns the seconds of the position's cooldown left at now. It is
// the one rule of WithdrawCooldownRemaining, withdrawals and claims.
func (p *Position) cooldownLeft(now int64) int64 {
	left := p.LastDeposit + p.Cooldown - now
	if left < 0 {
		return 0
	}
	return left
}

// requireWithdrawCooldown rejects a withdrawal or a claim that comes before the
// cooldown of the position's last deposit has elapsed.
func requireWithdrawCooldown(marketId string, user address) {
	if WithdrawCooldownRemaining(marketId, user) > 0 {
		errors.Fail(errors.State, "WITHDRAWAL_TOO_SOON the withdrawal cooldown has not elapsed")
	}
}

// WithdrawCooldownRemaining returns the seconds left before a position may be
// withdrawn or claimed.
func WithdrawCooldownRemaining(marketId string, user address) int64 {
	p := getPositionIfAny(marketId, user)
	if p == nil {
		return 0
	}
	return p.cooldownLeft(nowUnix())
}

// Vault is the share inventory of a market: a YES side and a NO side, each
// holding only its own token, the incentive budget that is not allocated yet,
// the clock of the share-time the budget is allocated by, and whether the
// market is finalized (settlement.gno).
type Vault struct {
	yes, no      *vaultSide
	LastActivity int64
	Budget       *uint256.Uint
	budgetClock  budgetState
	finalized    bool
}

// Position is one provider's stake in each side of the vault, the time of its
// last deposit and the cooldown that deposit started.
type Position struct {
	yes, no     *sideStake
	LastDeposit int64
	Cooldown    int64
}

var (
	vaults      *avl.Tree // marketId -> *Vault
	checkpoints *avl.Tree // marketId -> *checkpointLog
	positions   *avl.Tree // "marketId/user" -> *Position
	feeIds      *avl.Tree // marketId -> string
	markets     *avl.Tree // marketId -> true, market ids registered here
)

func init() {
	vaults = avl.NewTree()
	checkpoints = avl.NewTree()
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
// registers the vault of the market, its first price checkpoint and the start
// of its budget clock. A market seeded with no collateral has an empty pool and
// gets its first checkpoint once the pool has liquidity. The vault sells
// nothing until the pool has held liquidity for a full price window (price.gno).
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
		pamm.SplitAndAddLiquidity(cross(cur), marketId, math.ToInt64(seed), feeId, 0, 0, 0, to, 0)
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
	checkpoints.Set(marketId, &checkpointLog{})
	recordCheckpoint(marketId)
	startBudget(marketId)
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

// yesSpotPrice returns the pool's YES price from its reserves at the moment of
// the call. The market summary reports it. No vault fill or quote reads it: the
// vault prices from the pool's trailing window (price.gno).
func yesSpotPrice(poolId string, yesIs0 bool) int64 {
	r0, r1 := amm.Reserves(poolId)
	if yesIs0 {
		return feehook.ProbabilityBps(r0, r1)
	}
	return feehook.ProbabilityBps(r1, r0)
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

// buyPrice adds half the spread to the price of the side a buyer takes, so that
// the buyer pays the worse side of the spread, and caps the result at par.
func buyPrice(priceBps int64) int64 {
	return math.MinInt64(priceBps+spreadFor(priceBps)/2, math.BPS)
}

// sharesForCollateral converts collateral to whole shares at a probability
// price, rounding down.
func sharesForCollateral(collateral *uint256.Uint, priceBps int64) *uint256.Uint {
	if priceBps <= 0 {
		return uint256.Zero()
	}
	return math.MulDiv(collateral, math.I64(math.BPS), math.I64(priceBps))
}

// collateralForShares converts shares to collateral at a probability price,
// rounding down.
func collateralForShares(sharesIn *uint256.Uint, priceBps int64) *uint256.Uint {
	return math.MulDiv(sharesIn, math.I64(priceBps), math.I64(math.BPS))
}

// invoiceFor returns what a buyer pays for whole shares at a probability price:
// the collateral at that price rounded up, so that a sale is never below it.
func invoiceFor(sharesOut *uint256.Uint, priceBps int64) *uint256.Uint {
	return math.MulDivUp(sharesOut, math.I64(priceBps), math.I64(math.BPS))
}

// DepositToVault moves shares of one side into the vault as a deposit of the
// receiver. It returns the shares added to the receiver's deposit; vault units
// are compounded shares, so this equals shareAmount. A receiver other than the
// caller must not hold a vault position yet (requireDepositReceiver), and the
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
	recordCheckpoint(marketId)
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
// the receiver holds no position (Position.hasPosition): no deposit, no
// collateral to claim and no share-time on either side, including share-time
// of a deposit it already withdrew, which a budget can still reward.
// Otherwise the payer could restart the cooldown that the receiver's
// withdrawals and claims wait for.
func requireDepositReceiver(marketId string, payer, receiver address) {
	if receiver == payer {
		return
	}
	if p := getPositionIfAny(marketId, receiver); p != nil && p.hasPosition(marketId) {
		errors.Fail(errors.Unauthorized, "receiver already has a vault position; only the receiver can add to it")
	}
}

// depositHeld credits a deposit whose shares the router already holds, which is
// the case when the router splits collateral itself. Every entry that credits a
// vault deposit ends here, and the receiver must be a canonical address
// (errors.RequireAddress): only the owner of a deposit can withdraw it and claim
// what it earns, so a deposit credited to a spelling that no account acts from,
// such as a typo or an upper case address, would strand its shares and its
// earnings. The check cannot tell whether anyone controls a canonical address
// (docs/DESIGN.md, Known limits). The budget clock accrues the share-time up to
// now before the side changes (syncBudget), and the deposit starts the
// receiver's withdrawal cooldown. Callers check requireDepositReceiver first.
func depositHeld(marketId string, isYes bool, shareAmount *uint256.Uint, receiver address) *uint256.Uint {
	errors.RequireAddress("receiver", receiver)
	v := getVault(marketId)
	p := getPosition(marketId, receiver)
	syncBudget(marketId)
	v.side(isYes).deposit(p.stake(isYes), shareAmount)
	p.startCooldown(depositCooldown(marketId))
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
	recordCheckpoint(marketId)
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
	// settles its collateral and removes it from the side. The budget clock
	// accrues the share-time up to now before the side changes.
	syncBudget(marketId)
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

// ClaimProceeds pays the collateral a position earned on both sides: its sale
// proceeds and its incentive reward, which a provider keeps after it withdraws.
// It does not settle: the deposits, their snapshots and the vault sides stay as
// they are, so the time of a claim does not change what any provider earns
// later, and a claim never removes a deposit. The budget clock accrues first
// (syncBudget), which after the close freezes the share-time the budget is
// allocated by.
func ClaimProceeds(cur realm, marketId string, to address) *uint256.Uint {
	requireBootstrapped(marketId)
	recordCheckpoint(marketId)
	caller := callerAddr()
	requireWithdrawCooldown(marketId, caller)
	if to == (address("")) {
		to = caller
	}
	p := getPositionIfAny(marketId, caller)
	if p == nil {
		errors.Fail(errors.State, "nothing to claim")
	}
	syncBudget(marketId)
	v := getVault(marketId)
	// Both sides are claimed. A side's claim also realizes the stake's part of
	// the incentive pot after the close, and realizing a part of zero accounts
	// for the stake's share-time, so such a claim succeeds and pays nothing.
	yesRealized := v.yes.claim(p.yes)
	noRealized := v.no.claim(p.no)
	total := math.Add(p.yes.pending, p.no.pending)
	if total.IsZero() && !yesRealized && !noRealized {
		errors.Fail(errors.State, "nothing to claim")
	}
	p.yes.pending = zero()
	p.no.pending = zero()
	sendCoins(cur, to, total)
	chain.Emit("ProceedsClaimed", "marketId", marketId, "user", caller.String(), "amount", total.String())
	return total
}

// quoteVaultBuy returns the shares the vault sells a buyer of one side for the
// collateral and the collateral it takes, the one rule of the quote views and
// the fill. The side sells at its offer price (vaultOffer, price.gno): the
// collateral buys the whole shares it affords at that price, at most what the
// side has for sale, and pays their invoice rounded up, which never exceeds the
// collateral. A side that the pool's window does not price or cover sells
// nothing, and the buy goes on to the AMM and the mint path.
func quoteVaultBuy(marketId string, buyYes bool, collateral *uint256.Uint) (*uint256.Uint, *uint256.Uint) {
	price, available := vaultOffer(marketId, buyYes)
	if available.IsZero() || collateral.IsZero() {
		return zero(), zero()
	}
	fill := math.Min(sharesForCollateral(collateral, price), available)
	if fill.IsZero() {
		return zero(), zero()
	}
	return fill, invoiceFor(fill, price)
}

// sellToVault fills a buyer from the vault inventory of the bought side. The
// fill is a sale on that side: its depositors give up the shares and earn the
// collateral. The budget clock accrues the share-time up to now before the side
// changes.
func sellToVault(cur realm, marketId string, buyYes bool, collateralIn *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	fillShares, cost := quoteVaultBuy(marketId, buyYes, collateralIn)
	if fillShares.IsZero() {
		return zero(), zero()
	}
	syncBudget(marketId)
	v := getVault(marketId)
	id := pamm.GetMarket(marketId).NoId
	if buyYes {
		id = marketId
	}
	v.side(buyYes).sale(fillShares, cost)
	v.LastActivity = nowUnix()
	shares.Move(cross(cur), thisAddr(), to, id, fillShares)
	return fillShares, cost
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
	recordCheckpoint(marketId)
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
		return pamm.BuyYes(cross(cur), marketId, math.ToInt64(collateral), 0, 0, FeeIdOf(marketId), to, 0)
	}
	return pamm.BuyNo(cross(cur), marketId, math.ToInt64(collateral), 0, 0, FeeIdOf(marketId), to, 0)
}

// mintDirect splits collateral and hands the desired shares to the buyer while
// depositing the opposite shares into the vault for the buyer.
func mintDirect(cur realm, marketId string, buyYes bool, collateral *uint256.Uint, payer, to address) *uint256.Uint {
	requireDepositReceiver(marketId, payer, to)
	// The market realm takes the collateral and mints to the router.
	fundPamm(cur, collateral)
	pamm.Split(cross(cur), marketId, math.ToInt64(collateral), thisAddr())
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

// Sell executes a sell order through the AMM: the merge solver swaps part of the
// position for the other side and merges the balanced pair into collateral, and
// the unmerged shares return to the seller. A sale with no route aborts before
// it takes a share (requireSellRoute).
func Sell(cur realm, marketId string, sellYes bool, sharesIn, minOut *uint256.Uint, to address) (*uint256.Uint, string) {
	return sellFrom(cur, marketId, sellYes, sharesIn, minOut, callerAddr(), to)
}

// sellFrom pulls a position from the seller and sells it.
func sellFrom(cur realm, marketId string, sellYes bool, sharesIn, minOut *uint256.Uint,
	seller, to address) (*uint256.Uint, string) {
	requireBootstrapped(marketId)
	requireOpen(marketId)
	recordCheckpoint(marketId)
	if sharesIn.IsZero() {
		errors.Fail(errors.Validation, "zero shares")
	}
	if to == (address("")) {
		to = seller
	}
	requireSellRoute(marketId, sellYes, sharesIn)
	pullShares(cur, seller, marketId, sellYes, sharesIn)
	return sellHeld(cur, marketId, sellYes, sharesIn, minOut, seller, to)
}

// sellRoute plans the AMM leg of a sale of one side: the shares to swap, the
// direction of the swap in pool token order, and the pairs the sale merges into
// collateral, the smaller of the unswapped shares and the swap's output. It
// reads the pool's reserves and fee once and picks the swap with mergeSwap. A
// sale has no route, and merged is zero, when the pool is halted or lacks
// two-sided liquidity, or when no swap within the pool's price impact ceiling
// merges a pair.
func sellRoute(marketId string, sellYes bool, sharesIn *uint256.Uint) (*uint256.Uint, *uint256.Uint, bool) {
	poolId, yesIsId0 := poolFor(marketId)
	zeroForOne := sellYes == yesIsId0
	fee := amm.CurrentFeeBps(poolId, nowUnix())
	if fee > math.BPS {
		return zero(), zero(), zeroForOne
	}
	r0, r1 := amm.Reserves(poolId)
	swapAmount, merged := mergeSwap(sharesIn, r0, r1, zeroForOne, yesIsId0, fee,
		amm.MaxPriceImpactBps(poolId))
	return swapAmount, merged, zeroForOne
}

// mergeSwap returns the swap x of the sold side that merges the most pairs,
// min(sharesIn - x, out(x)), and those pairs, or zero for both when no swap
// merges a pair. out is the pool's own quote, feehook.AmountOutExactIn on the
// reserves r0 and r1 at fee, so a swap of x on the same pool returns exactly
// out(x). When limit is not zero, a swap counts only if its price impact, by
// the rule the pool enforces (feehook.PriceImpactBps), is at most limit. Of
// the swaps that merge the most pairs it returns the smallest, which leaves the
// seller the most unsold shares.
//
// out never falls as x grows and the unsold rest falls by one per share, so the
// pairs follow out up to the last x whose output does not exceed the rest, and
// fall after it. The price impact never falls as x grows either, so when the
// best swap breaches the ceiling, the largest allowed swap is the best one
// left. Each of these points is found by a binary search within 0 to sharesIn,
// so a route takes at most three searches of the bit length of sharesIn steps
// and a few single quotes.
func mergeSwap(sharesIn, r0, r1 *uint256.Uint, zeroForOne, yesIsId0 bool, fee, limit int64) (
	*uint256.Uint, *uint256.Uint) {
	rIn, rOut := r1, r0
	if zeroForOne {
		rIn, rOut = r0, r1
	}
	out := func(x *uint256.Uint) *uint256.Uint {
		return feehook.AmountOutExactIn(x, rIn, rOut, fee)
	}
	fits := func(x *uint256.Uint) bool {
		return out(x).Lte(math.Sub(sharesIn, x))
	}
	allowed := func(x *uint256.Uint) bool {
		if limit == 0 {
			return true
		}
		got := out(x)
		var r0After, r1After *uint256.Uint
		if zeroForOne {
			r0After, r1After = math.Add(r0, x), math.Sub(r1, got)
		} else {
			r0After, r1After = math.Sub(r0, got), math.Add(r1, x)
		}
		return feehook.PriceImpactBps(yesIsId0, r0, r1, r0After, r1After) <= limit
	}

	// The root of the merge quadratic leaves out the pool's rounding, which
	// only lowers the output, so the last swap that fits is at or above it,
	// and usually within a few shares. The searches check a bracket there
	// first and keep the whole range when the check fails, so the bracket
	// saves quotes and never changes the result.
	const bracket = 4
	lo, hi := zero(), sharesIn
	if root := rmath.CalcSwapAmountForMerge(sharesIn, rIn, rOut, fee); fits(root) {
		lo = root
		if above := math.Add(root, math.I64(bracket)); above.Lt(sharesIn) && !fits(above) {
			hi = above
		}
	}
	last := lastWhere(lo, hi, fits)
	swap := last
	if last.Lt(sharesIn) {
		next := math.Add(last, uint256.One())
		if math.Sub(sharesIn, next).Gt(out(last)) {
			swap = next
		}
	}
	if !allowed(swap) {
		swap = lastWhere(zero(), swap, allowed)
	}
	merged := math.Min(math.Sub(sharesIn, swap), out(swap))
	if merged.IsZero() {
		return zero(), zero()
	}
	if swap.Lte(last) {
		// Up to last the pairs are the output, so the first swap with this
		// output merges as many.
		covers := func(x *uint256.Uint) bool {
			return out(x).Gte(merged)
		}
		from := zero()
		if below := math.SubOrZero(swap, math.I64(bracket)); !covers(below) {
			from = below
		}
		swap = firstWhere(from, swap, covers)
	}
	return swap, merged
}

// lastWhere returns the largest x from lo to hi for which ok holds. ok must
// hold at lo and fail for every x above one where it fails. It evaluates ok at
// most the bit length of hi - lo plus one times.
func lastWhere(lo, hi *uint256.Uint, ok func(x *uint256.Uint) bool) *uint256.Uint {
	if ok(hi) {
		return hi.Clone()
	}
	for math.Sub(hi, lo).Gt(uint256.One()) {
		mid := math.Add(lo, new(uint256.Uint).Rsh(math.Sub(hi, lo), 1))
		if ok(mid) {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo.Clone()
}

// firstWhere returns the smallest x from lo to hi for which ok holds. ok must
// hold at hi and hold for every x above one where it holds. It evaluates ok at
// most the bit length of hi - lo plus one times.
func firstWhere(lo, hi *uint256.Uint, ok func(x *uint256.Uint) bool) *uint256.Uint {
	if ok(lo) {
		return lo.Clone()
	}
	for math.Sub(hi, lo).Gt(uint256.One()) {
		mid := math.Add(lo, new(uint256.Uint).Rsh(math.Sub(hi, lo), 1))
		if ok(mid) {
			hi = mid
		} else {
			lo = mid
		}
	}
	return hi.Clone()
}

// requireSellRoute returns the route of a sale (sellRoute), or aborts when the
// pool is halted or the sale has no route. No other venue takes the sale: the
// vault's inventory and the incentive budget never pay for it.
func requireSellRoute(marketId string, sellYes bool, sharesIn *uint256.Uint) (*uint256.Uint, *uint256.Uint, bool) {
	poolId, _ := poolFor(marketId)
	if amm.CurrentFeeBps(poolId, nowUnix()) > math.BPS {
		errors.Fail(errors.Halted, "market is halted")
	}
	swapAmount, merged, zeroForOne := sellRoute(marketId, sellYes, sharesIn)
	if merged.IsZero() {
		errors.Fail(errors.Liquidity, "no route for the sale: the pool cannot swap and merge it")
	}
	return swapAmount, merged, zeroForOne
}

// sellHeld sells a position that the router already holds for the seller
// through the AMM and the merge solver. Collateral goes to the recipient and
// unmerged shares return to the seller. The orderbook sweep calls it for the
// part of an order that the price levels did not take.
func sellHeld(cur realm, marketId string, sellYes bool, sharesIn, minOut *uint256.Uint,
	seller, to address) (*uint256.Uint, string) {
	swapAmount, _, zeroForOne := requireSellRoute(marketId, sellYes, sharesIn)
	poolId, _ := poolFor(marketId)
	amountOut := amm.SwapExactIn(cross(cur), thisAddr(), poolId, swapAmount, uint256.Zero(),
		zeroForOne, thisAddr())
	remaining := math.Sub(sharesIn, swapAmount)
	merged := math.Min(remaining, amountOut)
	// Merge the balanced pair into collateral through the market realm.
	collateralOut := mergePair(cur, marketId, merged, to)
	// Return leftovers to the seller.
	leftoverYes, leftoverNo := math.Sub(amountOut, merged), math.Sub(remaining, merged)
	if sellYes {
		leftoverYes, leftoverNo = leftoverNo, leftoverYes
	}
	if !leftoverYes.IsZero() {
		shares.Move(cross(cur), thisAddr(), seller, marketId, leftoverYes)
	}
	if !leftoverNo.IsZero() {
		shares.Move(cross(cur), thisAddr(), seller, pamm.GetMarket(marketId).NoId, leftoverNo)
	}
	if collateralOut.Lt(minOut) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	return collateralOut, "amm"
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

// FundBudget adds collateral to the incentive budget of a market. It is allowed
// only while the market trades: the budget is allocated once, at the close, by
// the inventory each vault side supplied over the market's life (budget.gno).
func FundBudget(cur realm, marketId string, amount int64) {
	budget := math.Amount("amount", amount)
	requirePayment(cur, budget)
	requireBootstrapped(marketId)
	requireOpen(marketId)
	recordCheckpoint(marketId)
	v := getVault(marketId)
	v.Budget = math.Add(v.Budget, budget)
	v.LastActivity = nowUnix()
	chain.Emit("BudgetFunded", "marketId", marketId, "amount", budget.String())
	runtime.AssertOriginCall()
}

// QuoteBuy quotes a buy order against the vault and the AMM without executing
// it. The vault leg applies the rule of a fill (quoteVaultBuy) to the pool
// state of the query, so a buy on the same state gets the quoted shares. A buy
// in a later block reads the pool's window at its own time.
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

// QuoteSell quotes a sell order: the collateral the AMM route of the sale pays
// (sellRoute), or zero when the sale has no route and Sell would abort.
func QuoteSell(marketId string, sellYes bool, sharesIn *uint256.Uint) *uint256.Uint {
	requireBootstrapped(marketId)
	_, merged, _ := sellRoute(marketId, sellYes, sharesIn)
	return merged
}

// VaultState returns the shares each vault side holds (D of the YES and the NO
// side) and the incentive budget not allocated to a side (BudgetOf).
func VaultState(marketId string) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	requireBootstrapped(marketId)
	v := getVault(marketId)
	return v.yes.total.Clone(), v.no.total.Clone(), v.Budget.Clone()
}

// PositionOf returns a user's compounded deposits on the YES and the NO side,
// in whole shares, and the collateral the user can claim: sale proceeds and,
// from the close on, the user's incentive reward, also before a transaction
// has frozen the budget (awards). A withdrawal cooldown can postpone the claim
// but does not change the amount.
func PositionOf(marketId string, user address) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := getPositionIfAny(marketId, user)
	if p == nil {
		return zero(), zero(), zero()
	}
	v := getVault(marketId)
	yes, no := awards(marketId, v)
	return v.yes.compounded(p.yes), v.no.compounded(p.no),
		math.Add(v.yes.claimable(p.yes, yes), v.no.claimable(p.no, no))
}

// HasYesDeposit reports whether the user has a deposit recorded on the YES
// side, including one whose whole shares read zero. Its owner can withdraw it,
// which removes it, also after FinalizeMarket.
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
			b.WriteString("- twap bps: " + priceText(TwapPriceBps(key)) + "\n")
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
	b.WriteString("- twap bps: " + priceText(TwapPriceBps(path)) + "\n")
	b.WriteString("- finalized: " + boolString(v.finalized) + "\n")
	b.WriteString("- invariant ok: " + boolString(invariantOk(path)) + "\n")
	return b.String()
}

// priceText shows a price in basis points, or "none" while no window qualifies.
func priceText(bps int64) string {
	if bps == 0 {
		return "none"
	}
	return strconv.FormatInt(bps, 10)
}

// Op is one operation in a multicast. Gno realms cannot accept raw calldata, so
// the master router multicall is expressed as a typed operation list. It holds
// only the unpaid operations of MasterRouter.sol's multicall.
//
// The kinds are "sell", "deposit", and "withdraw" for the vault and the router
// venues; "merge" and "claim" for the collateral market; and "ask" and
// "sellBid" for the order book. PriceBps carries the price of the order book
// kinds and is zero otherwise.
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

// Multicall executes a list of unpaid operations for the caller. It takes no
// payment: its []Op argument cannot be passed by a MsgCall, and the coins a
// MsgRun script sends stay with the script's caller. A paid call composes as its
// own MsgCall in the same transaction, so the buy, split, bid, and fillAsk
// operations are not accepted here and abort as unknown operations.
//
// Every operation acts for the caller: shares come from the caller's balance
// and withdrawals redeem the caller's vault position. A deposit credited to a
// recipient other than the caller requires that the recipient holds no vault
// position (requireDepositReceiver): no deposit, no collateral to claim, and no
// share-time or reward, also from a deposit it already withdrew. The orderbook
// takes shares from the router, so the ask and sellBid operations move the
// caller's shares to the router first.
//
// It returns the shares and the collateral the operations delivered. No
// remaining operation buys shares, so the shares total is zero.
func Multicall(cur realm, ops []Op, to address) (*uint256.Uint, *uint256.Uint) {
	caller := callerAddr()
	if to == (address("")) {
		to = caller
	}
	totalShares := zero()
	totalCollateral := zero()

	for _, op := range ops {
		switch op.Kind {
		case "sell":
			collateralOut, _ := sellFrom(cur, op.MarketId, op.BuyYes, op.Amount, op.MinOut, caller, to)
			totalCollateral = math.Add(totalCollateral, collateralOut)
		case "deposit":
			depositFrom(cur, op.MarketId, op.BuyYes, op.Amount, caller, to, 0)
		case "withdraw":
			withdrawFor(cur, op.MarketId, op.BuyYes, op.Amount, caller, to, 0)
		case "merge":
			mergeForCaller(cur, op.MarketId, op.Amount, to)
		case "claim":
			claimForCaller(cur, op.MarketId, to)
		case "ask":
			pullShares(cur, caller, op.MarketId, op.BuyYes, op.Amount)
			orderbook.DepositShares(cross(cur), op.MarketId, op.BuyYes, op.Amount, op.PriceBps, to)
		case "sellBid":
			pullShares(cur, caller, op.MarketId, op.BuyYes, op.Amount)
			_, sold := orderbook.SellToBid(cross(cur), op.MarketId, op.BuyYes, op.PriceBps,
				op.Amount, uint256.Zero(), to, 0)
			totalCollateral = math.Add(totalCollateral, sold)
		default:
			errors.Fail(errors.NotFound, "unknown multicast operation")
		}
	}
	return totalShares, totalCollateral
}
