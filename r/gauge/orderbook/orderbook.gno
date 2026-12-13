// Package orderbook is the price level orderbook realm of Gauge.
//
// It ports the pooled orderbook of MasterRouter.sol. An ask pool sells one side
// of a market at a fixed price level and holds the shares it offers, and a bid
// pool buys one side at a fixed price level and holds the collateral it spends.
// Every pool distributes what it earns with an accumulator, so a liquidity
// provider that joins late cannot take the proceeds that an earlier provider
// already earned. Price levels live in an ordered index per market and side, so
// the realm answers the getOrderbook queries of the source contract and sweeps
// the levels in price order.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). The economic design is theirs; the Gno
// adaptation is described in docs/PORTING.md. See README.md for the credit.
package orderbook

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/banker"
	"chain/runtime"
	"chain/runtime/unsafe"
	"crypto/keccak256"
	"encoding/hex"
	"strconv"
	"strings"
	"time"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Denom is the collateral denom the orderbook holds.
const Denom = "ugnot"

// Bps is the basis point denominator of every price level.
const Bps int64 = math.BPS

// AskPool is an ask pool: shares offered for sale at one price level.
//
// TotalShares is the inventory that is still for sale. TotalScaled is the
// liquidity provider units issued against that inventory, and the accumulator
// AccCollPerScaled records how much collateral one LP unit has earned since the
// pool opened. CollateralEarned and CollateralClaimed only serve the backing
// check and the views.
type AskPool struct {
	MarketId          string
	IsYes             bool
	PriceBps          int64
	TotalShares       *uint256.Uint
	TotalScaled       *uint256.Uint
	AccCollPerScaled  *uint256.Uint
	CollateralEarned  *uint256.Uint
	CollateralClaimed *uint256.Uint
}

// BidPool is a bid pool: collateral offered for shares at one price level.
//
// TotalCollateral is the collateral that is still available to spend.
// AccSharesPerScaled records how many shares one LP unit has acquired since the
// pool opened.
type BidPool struct {
	MarketId           string
	BuyYes             bool
	PriceBps           int64
	TotalCollateral    *uint256.Uint
	TotalScaled        *uint256.Uint
	AccSharesPerScaled *uint256.Uint
	SharesAcquired     *uint256.Uint
	SharesClaimed      *uint256.Uint
}

// AskPosition is one liquidity provider position in an ask pool.
type AskPosition struct {
	Scaled   *uint256.Uint
	CollDebt *uint256.Uint
}

// BidPosition is one liquidity provider position in a bid pool.
type BidPosition struct {
	Scaled     *uint256.Uint
	SharesDebt *uint256.Uint
}

// Level is one price level of the orderbook.
type Level struct {
	PriceBps int64
	Depth    *uint256.Uint
}

// Book is the orderbook view of one market side. Asks and Bids hold the leading
// levels of each side, at most MaxQueryLevels of them. MoreAsks and MoreBids
// report that a side has active levels beyond the last one shown; AskPage and
// BidPage continue from the price of that last level.
type Book struct {
	MarketId     string
	IsYes        bool
	Asks         []Level // shares for sale, cheapest first
	Bids         []Level // collateral offered, highest first
	MoreAsks     bool    // more ask levels above the last one in Asks
	MoreBids     bool    // more bid levels below the last one in Bids
	BestAskPrice int64
	BestAskDepth *uint256.Uint
	BestBidPrice int64
	BestBidDepth *uint256.Uint
}

var (
	askPools     *avl.Tree // pool id -> *AskPool
	askPositions *avl.Tree // pool id + "/" + user -> *AskPosition
	bidPools     *avl.Tree // bid pool id -> *BidPool
	bidPositions *avl.Tree // bid pool id + "/" + user -> *BidPosition
	askLevels    *avl.Tree // marketId + "|" + side + "|" + price -> true
	bidLevels    *avl.Tree // marketId + "|" + side + "|" + price -> true
	owed         *avl.Tree // marketId -> collateral the realm holds for the book
	markets      *avl.Tree // marketId -> true, markets with orderbook activity
	userBook     *avl.Tree // user + "/" + kind + poolId -> true
)

func init() {
	askPools = avl.NewTree()
	askPositions = avl.NewTree()
	bidPools = avl.NewTree()
	bidPositions = avl.NewTree()
	askLevels = avl.NewTree()
	bidLevels = avl.NewTree()
	owed = avl.NewTree()
	markets = avl.NewTree()
	userBook = avl.NewTree()
}

// trackAsk records that a user holds units of an ask pool.
func trackAsk(user address, poolId string) {
	if userBook == nil {
		userBook = avl.NewTree()
	}
	userBook.Set(user.String()+"/A"+poolId, true)
}

// trackBid records that a user holds units of a bid pool.
func trackBid(user address, poolId string) {
	if userBook == nil {
		userBook = avl.NewTree()
	}
	userBook.Set(user.String()+"/B"+poolId, true)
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

func treeUint(t *avl.Tree, key string) *uint256.Uint {
	v := t.Get(key)
	if v == nil {
		return uint256.Zero()
	}
	return v.(*uint256.Uint)
}

func boolString(v bool) string {
	if v {
		return "true"
	}
	return "false"
}

func sideKey(isYes bool) string {
	if isYes {
		return "Y"
	}
	return "N"
}

func priceKey(priceBps int64) string {
	s := strconv.FormatInt(priceBps, 10)
	for len(s) < 4 {
		s = "0" + s
	}
	return s
}

func parsePrice(key string) int64 {
	v, err := strconv.ParseInt(key, 10, 64)
	if err != nil {
		errors.Fail(errors.Validation, "malformed price level key")
	}
	return v
}

// AskPoolId derives the id of an ask pool. The source contract hashes the
// market, the side, and the price with abi.encode; the Gno form hashes the same
// values with explicit separators, which keeps the id stable and unique.
func AskPoolId(marketId string, isYes bool, priceBps int64) string {
	raw := "POOL:" + marketId + ":" + sideKey(isYes) + ":" + strconv.FormatInt(priceBps, 10)
	h := keccak256.Sum256([]byte(raw))
	return hex.EncodeToString(h[:])
}

// BidPoolId derives the id of a bid pool. It carries a different prefix than an
// ask pool so that the two spaces cannot collide.
func BidPoolId(marketId string, isYes bool, priceBps int64) string {
	raw := "BID:" + marketId + ":" + sideKey(isYes) + ":" + strconv.FormatInt(priceBps, 10)
	h := keccak256.Sum256([]byte(raw))
	return hex.EncodeToString(h[:])
}

func levelKey(marketId string, isYes bool, priceBps int64) string {
	return marketId + "|" + sideKey(isYes) + "|" + priceKey(priceBps)
}

func tokenId(marketId string, isYes bool) string {
	m := pamm.GetMarket(marketId)
	if isYes {
		return m.Id
	}
	return m.NoId
}

func requireOpen(marketId string) {
	if !pamm.TradingOpen(marketId) {
		errors.Fail(errors.State, "market is not trading")
	}
}

func requirePrice(priceBps int64) {
	if priceBps <= 0 || priceBps >= Bps {
		errors.Fail(errors.Validation, "price must be between 1 and 9999 basis points")
	}
}

func requireDeadline(deadline int64) {
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "deadline passed")
	}
}

// markLevel adds or removes a price level from the ordered index. The source
// contract keeps a bitmap of active levels; an ordered tree holds the same
// information and gives the level order directly. A level leaves the index as
// soon as its depth reaches zero, so the views never report an empty level.
func markLevel(marketId string, isYes bool, isAsk bool, priceBps int64, active bool) {
	index := bidLevels
	if isAsk {
		index = askLevels
	}
	key := levelKey(marketId, isYes, priceBps)
	if active {
		index.Set(key, true)
		markets.Set(marketId, true)
		return
	}
	index.Remove(key)
}

func levelPrefix(marketId string, isYes bool) string {
	return marketId + "|" + sideKey(isYes) + "|"
}

// ---------------------------------------------------------------------------
// State access
// ---------------------------------------------------------------------------

func existingAskPool(marketId string, isYes bool, priceBps int64) *AskPool {
	v := askPools.Get(AskPoolId(marketId, isYes, priceBps))
	if v == nil {
		return nil
	}
	return v.(*AskPool)
}

func existingBidPool(marketId string, isYes bool, priceBps int64) *BidPool {
	v := bidPools.Get(BidPoolId(marketId, isYes, priceBps))
	if v == nil {
		return nil
	}
	return v.(*BidPool)
}

func newAskPool(marketId string, isYes bool, priceBps int64) *AskPool {
	p := &AskPool{
		MarketId:          marketId,
		IsYes:             isYes,
		PriceBps:          priceBps,
		TotalShares:       zero(),
		TotalScaled:       zero(),
		AccCollPerScaled:  zero(),
		CollateralEarned:  zero(),
		CollateralClaimed: zero(),
	}
	askPools.Set(AskPoolId(marketId, isYes, priceBps), p)
	markets.Set(marketId, true)
	return p
}

func newBidPool(marketId string, isYes bool, priceBps int64) *BidPool {
	p := &BidPool{
		MarketId:           marketId,
		BuyYes:             isYes,
		PriceBps:           priceBps,
		TotalCollateral:    zero(),
		TotalScaled:        zero(),
		AccSharesPerScaled: zero(),
		SharesAcquired:     zero(),
		SharesClaimed:      zero(),
	}
	bidPools.Set(BidPoolId(marketId, isYes, priceBps), p)
	markets.Set(marketId, true)
	return p
}

func askPositionFor(poolId string, user address) *AskPosition {
	key := poolId + "/" + user.String()
	v := askPositions.Get(key)
	if v == nil {
		p := &AskPosition{Scaled: zero(), CollDebt: zero()}
		askPositions.Set(key, p)
		return p
	}
	return v.(*AskPosition)
}

func bidPositionFor(poolId string, user address) *BidPosition {
	key := poolId + "/" + user.String()
	v := bidPositions.Get(key)
	if v == nil {
		p := &BidPosition{Scaled: zero(), SharesDebt: zero()}
		bidPositions.Set(key, p)
		return p
	}
	return v.(*BidPosition)
}

// ---------------------------------------------------------------------------
// Collateral custody
// ---------------------------------------------------------------------------

func selfCoin() int64 {
	return banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
}

func pammAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/pamm")
}

// originSendOf returns the collateral that the origin message carried.
func originSendOf(denom string) *uint256.Uint {
	for _, coin := range unsafe.OriginSend() {
		if coin.Denom == denom {
			return uint256.NewUint(uint64(coin.Amount))
		}
	}
	return zero()
}

// trustedVenue reports whether the caller is a deployment realm that forwards
// collateral it already holds, which is how the router pays the book.
func trustedVenue() bool {
	prev := unsafe.PreviousRealm().PkgPath()
	return prev == shares.RouterPath || prev == shares.PammPath || prev == shares.OrderbookPath
}

// requireCollateral verifies that a message delivered the collateral it is about
// to spend. A deployment realm must have transferred the coins in before the
// call. Otherwise the caller must be a direct user call that carries the coins:
// in a MsgCall the chain credits them to this realm before execution. A MsgRun
// script also reports its coins in OriginSend, but they stay with the script's
// caller, so IsUserCall is required rather than IsUser. The user must send
// exactly the amount, in this denom only, so nothing is left stranded here. An
// entry point with a spending ceiling passes the ceiling and refunds the part
// it does not spend.
//
// It reports whether a user paid. The entry point then calls
// runtime.AssertOriginCall in its own body, because that assertion counts call
// frames and fails from inside a helper. It runs at the end of the body: a
// message is atomic, so its failure reverts everything the call did.
func requireCollateral(amount *uint256.Uint) bool {
	if amount.IsZero() {
		return false
	}
	if selfCoin() < math.ToInt64(amount) {
		errors.Fail(errors.Transfer, "orderbook balance below the order size")
	}
	if trustedVenue() {
		return false
	}
	if !unsafe.PreviousRealm().IsUserCall() {
		errors.Fail(errors.Unauthorized, "collateral can only be paid by a direct user call or a deployment realm")
	}
	for _, coin := range unsafe.OriginSend() {
		if coin.Denom != Denom {
			errors.Fail(errors.Transfer, "the call sent a coin other than the collateral")
		}
	}
	if !originSendOf(Denom).Eq(amount) {
		errors.Fail(errors.Transfer, "the call must send exactly the collateral it spends")
	}
	return true
}

// sendCoins pays collateral out of the realm.
func sendCoins(cur realm, to address, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	if selfCoin() < n {
		errors.Fail(errors.Transfer, "orderbook balance below payout")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), to,
		chain.NewCoins(chain.NewCoin(Denom, n)))
}

// fundPamm moves collateral into the market realm so that it can mint against
// it. The market realm accepts the credit from the orderbook path only.
func fundPamm(cur realm, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	if selfCoin() < n {
		errors.Fail(errors.Transfer, "orderbook balance below order size")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), pammAddr(),
		chain.NewCoins(chain.NewCoin(Denom, n)))
	pamm.Credit(cross(cur), amount)
}

// adjustOwed moves the collateral obligation of a market.
func adjustOwed(marketId string, delta *uint256.Uint, out bool) {
	if delta.IsZero() {
		return
	}
	base := treeUint(owed, marketId)
	if out {
		owed.Set(marketId, math.Sub(base, delta))
		return
	}
	owed.Set(marketId, math.Add(base, delta))
}

// requireBacked verifies that the realm holds at least the collateral it owes
// to the bid pools and the unclaimed ask proceeds of a market. It replaces the
// msg.value accounting of the source contract: a message that promises
// collateral must have delivered it before the pools are credited.
func requireBacked(marketId string) {
	have := zero()
	if n := selfCoin(); n > 0 {
		have = uint256.NewUint(uint64(n))
	}
	if have.Lt(treeUint(owed, marketId)) {
		errors.Fail(errors.State, "orderbook holds less collateral than the market owes")
	}
}

// ---------------------------------------------------------------------------
// Accumulator helpers (shared shape with the source contract)
// ---------------------------------------------------------------------------

// depositShares issues LP units for shares added to an ask pool and records the
// reward debt of the new units only, so that pending proceeds of the existing
// units are preserved.
func depositShares(p *AskPool, u *AskPosition, sharesIn *uint256.Uint) {
	var mintScaled *uint256.Uint
	if p.TotalScaled.IsZero() {
		mintScaled = sharesIn.Clone()
	} else if p.TotalShares.IsZero() {
		// The pool is exhausted but its providers have not exited, so there is
		// no exchange rate to price the deposit against.
		errors.Fail(errors.State, "ask pool is depleted and still holds providers")
	} else {
		mintScaled = math.MulDiv(sharesIn, p.TotalScaled, p.TotalShares)
		if mintScaled.IsZero() {
			errors.Fail(errors.State, "deposit is too small for the pool")
		}
	}
	p.TotalShares = math.Add(p.TotalShares, sharesIn)
	p.TotalScaled = math.Add(p.TotalScaled, mintScaled)
	u.Scaled = math.Add(u.Scaled, mintScaled)
	u.CollDebt = math.Add(u.CollDebt, math.MulDiv(mintScaled, p.AccCollPerScaled, math.Q()))
}

// fillAsk removes shares from an ask pool and distributes the collateral the
// buyer paid across the LP units of the pool.
func fillAsk(p *AskPool, sharesOut, collateralIn *uint256.Uint) {
	if p.TotalScaled.IsZero() {
		errors.Fail(errors.State, "ask pool has no providers")
	}
	p.TotalShares = math.Sub(p.TotalShares, sharesOut)
	p.CollateralEarned = math.Add(p.CollateralEarned, collateralIn)
	p.AccCollPerScaled = math.Add(p.AccCollPerScaled, math.MulDiv(collateralIn, math.Q(), p.TotalScaled))
}

// claimAsk settles the collateral an ask position earned since its last claim.
func claimAsk(p *AskPool, u *AskPosition) *uint256.Uint {
	accumulated := math.MulDiv(u.Scaled, p.AccCollPerScaled, math.Q())
	if accumulated.Lte(u.CollDebt) {
		return zero()
	}
	claimable := math.Sub(accumulated, u.CollDebt)
	u.CollDebt = accumulated
	return claimable
}

// withdrawAsk burns LP units and returns the shares they can withdraw.
func withdrawAsk(p *AskPool, u *AskPosition, sharesWanted *uint256.Uint) *uint256.Uint {
	userMax := zero()
	if !p.TotalScaled.IsZero() {
		userMax = math.MulDiv(u.Scaled, p.TotalShares, p.TotalScaled)
	}
	if userMax.IsZero() {
		errors.Fail(errors.State, "no shares to withdraw")
	}
	sharesOut := userMax
	if !sharesWanted.IsZero() {
		sharesOut = sharesWanted.Clone()
	}
	if sharesOut.Gt(userMax) {
		errors.Fail(errors.Transfer, "withdrawal exceeds the withdrawable shares")
	}
	burnScaled := math.MulDivUp(sharesOut, p.TotalScaled, p.TotalShares)
	if burnScaled.Gt(u.Scaled) {
		burnScaled = u.Scaled.Clone()
	}
	p.TotalShares = math.Sub(p.TotalShares, sharesOut)
	p.TotalScaled = math.Sub(p.TotalScaled, burnScaled)
	debtToRemove := math.MulDiv(burnScaled, p.AccCollPerScaled, math.Q())
	u.Scaled = math.Sub(u.Scaled, burnScaled)
	if u.CollDebt.Gt(debtToRemove) {
		u.CollDebt = math.Sub(u.CollDebt, debtToRemove)
	} else {
		u.CollDebt = zero()
	}
	return sharesOut
}

// depositCollateral issues LP units for collateral added to a bid pool.
func depositCollateral(p *BidPool, u *BidPosition, collateralIn *uint256.Uint) {
	var mintScaled *uint256.Uint
	if p.TotalScaled.IsZero() {
		mintScaled = collateralIn.Clone()
	} else if p.TotalCollateral.IsZero() {
		errors.Fail(errors.State, "bid pool is depleted and still holds providers")
	} else {
		mintScaled = math.MulDiv(collateralIn, p.TotalScaled, p.TotalCollateral)
		if mintScaled.IsZero() {
			errors.Fail(errors.State, "deposit is too small for the pool")
		}
	}
	p.TotalCollateral = math.Add(p.TotalCollateral, collateralIn)
	p.TotalScaled = math.Add(p.TotalScaled, mintScaled)
	u.Scaled = math.Add(u.Scaled, mintScaled)
	u.SharesDebt = math.Add(u.SharesDebt, math.MulDiv(mintScaled, p.AccSharesPerScaled, math.Q()))
}

// fillBid spends bid collateral and distributes the acquired shares.
func fillBid(p *BidPool, sharesIn, collateralOut *uint256.Uint) {
	if p.TotalScaled.IsZero() {
		errors.Fail(errors.State, "bid pool has no providers")
	}
	p.TotalCollateral = math.Sub(p.TotalCollateral, collateralOut)
	p.SharesAcquired = math.Add(p.SharesAcquired, sharesIn)
	p.AccSharesPerScaled = math.Add(p.AccSharesPerScaled,
		math.MulDiv(sharesIn, math.Q(), p.TotalScaled))
}

// claimBid settles the shares a bid position acquired since its last claim.
func claimBid(p *BidPool, u *BidPosition) *uint256.Uint {
	accumulated := math.MulDiv(u.Scaled, p.AccSharesPerScaled, math.Q())
	if accumulated.Lte(u.SharesDebt) {
		return zero()
	}
	claimable := math.Sub(accumulated, u.SharesDebt)
	u.SharesDebt = accumulated
	return claimable
}

// withdrawBid burns LP units and returns the collateral they can withdraw.
func withdrawBid(p *BidPool, u *BidPosition, collateralWanted *uint256.Uint) *uint256.Uint {
	userMax := zero()
	if !p.TotalScaled.IsZero() {
		userMax = math.MulDiv(u.Scaled, p.TotalCollateral, p.TotalScaled)
	}
	if userMax.IsZero() {
		errors.Fail(errors.State, "no collateral to withdraw")
	}
	collateralOut := userMax
	if !collateralWanted.IsZero() {
		collateralOut = collateralWanted.Clone()
	}
	if collateralOut.Gt(userMax) {
		errors.Fail(errors.Transfer, "withdrawal exceeds the withdrawable collateral")
	}
	burnScaled := math.MulDivUp(collateralOut, p.TotalScaled, p.TotalCollateral)
	if burnScaled.Gt(u.Scaled) {
		burnScaled = u.Scaled.Clone()
	}
	p.TotalCollateral = math.Sub(p.TotalCollateral, collateralOut)
	p.TotalScaled = math.Sub(p.TotalScaled, burnScaled)
	debtToRemove := math.MulDiv(burnScaled, p.AccSharesPerScaled, math.Q())
	u.Scaled = math.Sub(u.Scaled, burnScaled)
	if u.SharesDebt.Gt(debtToRemove) {
		u.SharesDebt = math.Sub(u.SharesDebt, debtToRemove)
	} else {
		u.SharesDebt = zero()
	}
	return collateralOut
}

// ---------------------------------------------------------------------------
// Ask pool entry points
// ---------------------------------------------------------------------------

// MintAndPool mints a YES and a NO share per unit of collateral, hands the kept
// side to the recipient, and places the other side on sale at the given price.
func MintAndPool(cur realm, marketId string, collateralIn int64, keepYes bool,
	priceBps int64, to address) string {
	collateral := math.Amount("collateralIn", collateralIn)
	if to == (address("")) {
		to = callerAddr()
	}
	requireOpen(marketId)
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "collateral is zero")
	}
	requirePrice(priceBps)
	userPaid := requireCollateral(collateral)
	fundPamm(cur, collateral)
	pamm.Split(cross(cur), marketId, math.ToInt64(collateral), thisAddr())

	keepId := tokenId(marketId, keepYes)
	shares.Move(cross(cur), thisAddr(), to, keepId, collateral)

	poolIsYes := !keepYes
	poolId := AskPoolId(marketId, poolIsYes, priceBps)
	p := existingAskPool(marketId, poolIsYes, priceBps)
	if p == nil {
		p = newAskPool(marketId, poolIsYes, priceBps)
	}
	depositShares(p, askPositionFor(poolId, to), collateral)
	trackAsk(to, poolId)
	// The level is active as soon as it carries inventory, whether it is new or
	// was emptied and refilled.
	markLevel(marketId, poolIsYes, true, priceBps, true)
	chain.Emit("MintAndPool", "marketId", marketId, "user", to.String(),
		"poolId", poolId, "collateral", collateral.String(),
		"keepYes", boolString(keepYes), "priceBps", math.FormatI64(priceBps))
	if userPaid {
		runtime.AssertOriginCall()
	}
	return poolId
}

// DepositShares places shares that the caller already owns on sale at a price
// level.
func DepositShares(cur realm, marketId string, isYes bool, sharesIn *uint256.Uint,
	priceBps int64, to address) string {
	caller := callerAddr()
	if to == (address("")) {
		to = caller
	}
	requireOpen(marketId)
	if sharesIn.IsZero() {
		errors.Fail(errors.Validation, "shares are zero")
	}
	requirePrice(priceBps)

	// The orderbook is a deployment realm, so it moves the position of the
	// calling account in the same message, as the source contract does with
	// transferFrom.
	shares.Move(cross(cur), caller, thisAddr(), tokenId(marketId, isYes), sharesIn)

	poolId := AskPoolId(marketId, isYes, priceBps)
	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil {
		p = newAskPool(marketId, isYes, priceBps)
	}
	depositShares(p, askPositionFor(poolId, to), sharesIn)
	trackAsk(to, poolId)
	markLevel(marketId, isYes, true, priceBps, true)
	chain.Emit("SharesDeposited", "marketId", marketId, "user", caller.String(),
		"poolId", poolId, "shares", sharesIn.String(), "priceBps", math.FormatI64(priceBps))
	return poolId
}

// FillAsk buys shares from one ask level. The collateral the buyer pays must be
// credited to the realm by the message, either directly or through the router.
func FillAsk(cur realm, marketId string, isYes bool, priceBps int64, sharesWanted,
	maxCollateral int64, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	wanted := math.Amount("sharesWanted", sharesWanted)
	ceiling := math.Amount("maxCollateral", maxCollateral)
	if to == (address("")) {
		to = callerAddr()
	}
	requireDeadline(deadline)
	requireOpen(marketId)
	if wanted.IsZero() {
		errors.Fail(errors.Validation, "shares are zero")
	}
	requirePrice(priceBps)

	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil || wanted.Gt(p.TotalShares) {
		errors.Fail(errors.Liquidity, "ask level has insufficient depth")
	}
	collateralPaid := math.MulDivUp(wanted, math.I64(priceBps), math.I64(Bps))
	if collateralPaid.IsZero() {
		errors.Fail(errors.Validation, "collateral is zero")
	}
	if !ceiling.IsZero() && collateralPaid.Gt(ceiling) {
		errors.Fail(errors.Transfer, "collateral exceeds the slippage limit")
	}
	userPaid := requireCollateral(collateralPaid)

	fillAsk(p, wanted, collateralPaid)
	adjustOwed(marketId, collateralPaid, false)
	if p.TotalShares.IsZero() {
		markLevel(marketId, isYes, true, priceBps, false)
	}
	shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), wanted)
	requireBacked(marketId)
	chain.Emit("AskFilled", "marketId", marketId, "user", callerAddr().String(),
		"priceBps", math.FormatI64(priceBps), "shares", wanted.String(),
		"collateral", collateralPaid.String())
	if userPaid {
		runtime.AssertOriginCall()
	}
	return wanted, collateralPaid
}

// ClaimProceeds pays the collateral an ask position earned from fills.
func ClaimProceeds(cur realm, marketId string, isYes bool, priceBps int64, to address) *uint256.Uint {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil {
		return zero()
	}
	pos := askPositionFor(AskPoolId(marketId, isYes, priceBps), caller)
	claimable := claimAsk(p, pos)
	if claimable.IsZero() {
		return zero()
	}
	p.CollateralClaimed = math.Add(p.CollateralClaimed, claimable)
	adjustOwed(marketId, claimable, true)
	sendCoins(cur, to, claimable)
	requireBacked(marketId)
	chain.Emit("ProceedsClaimed", "user", caller.String(), "marketId", marketId,
		"priceBps", math.FormatI64(priceBps), "collateral", claimable.String())
	return claimable
}

// WithdrawFromPool cancels the unfilled part of an ask position. Pending
// proceeds are claimed before the position shrinks so that nothing is lost.
func WithdrawFromPool(cur realm, marketId string, isYes bool, priceBps int64,
	sharesToWithdraw *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil {
		errors.Fail(errors.Liquidity, "ask level has no liquidity")
	}
	pos := askPositionFor(AskPoolId(marketId, isYes, priceBps), caller)

	claimed := claimAsk(p, pos)
	if !claimed.IsZero() {
		p.CollateralClaimed = math.Add(p.CollateralClaimed, claimed)
		adjustOwed(marketId, claimed, true)
	}
	withdrawn := withdrawAsk(p, pos, sharesToWithdraw)
	if p.TotalShares.IsZero() {
		markLevel(marketId, isYes, true, priceBps, false)
	}
	if !claimed.IsZero() {
		sendCoins(cur, to, claimed)
		chain.Emit("ProceedsClaimed", "user", caller.String(), "marketId", marketId,
			"priceBps", math.FormatI64(priceBps), "collateral", claimed.String())
	}
	shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), withdrawn)
	requireBacked(marketId)
	chain.Emit("SharesWithdrawn", "user", caller.String(), "marketId", marketId,
		"priceBps", math.FormatI64(priceBps), "shares", withdrawn.String())
	return withdrawn, claimed
}

// ExitDepletedAskPool burns the units of a provider whose pool ran out of
// shares, which is the only way out of a fully filled level.
func ExitDepletedAskPool(cur realm, marketId string, isYes bool, priceBps int64,
	to address) *uint256.Uint {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil {
		errors.Fail(errors.Liquidity, "ask level has no liquidity")
	}
	if !p.TotalShares.IsZero() {
		errors.Fail(errors.State, "ask level is not depleted")
	}
	pos := askPositionFor(AskPoolId(marketId, isYes, priceBps), caller)
	if pos.Scaled.IsZero() {
		errors.Fail(errors.State, "caller has no position")
	}
	claimed := claimAsk(p, pos)
	burnScaled := pos.Scaled.Clone()
	pos.Scaled = zero()
	pos.CollDebt = zero()
	p.TotalScaled = math.Sub(p.TotalScaled, burnScaled)

	if !claimed.IsZero() {
		p.CollateralClaimed = math.Add(p.CollateralClaimed, claimed)
		adjustOwed(marketId, claimed, true)
		sendCoins(cur, to, claimed)
		requireBacked(marketId)
		chain.Emit("ProceedsClaimed", "user", caller.String(), "marketId", marketId,
			"priceBps", math.FormatI64(priceBps), "collateral", claimed.String())
	}
	if p.TotalScaled.IsZero() {
		markLevel(marketId, isYes, true, priceBps, false)
	}
	chain.Emit("DepletedPoolExited", "user", caller.String(), "marketId", marketId,
		"isAsk", "true", "priceBps", math.FormatI64(priceBps))
	return claimed
}

// MigrateAskPosition moves an ask position to another price level without
// withdrawing the shares from the realm.
func MigrateAskPosition(cur realm, marketId string, isYes bool, oldPriceBps, newPriceBps int64,
	sharesToMigrate *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	requirePrice(newPriceBps)
	if oldPriceBps == newPriceBps {
		errors.Fail(errors.Validation, "the two price levels are the same")
	}
	old := existingAskPool(marketId, isYes, oldPriceBps)
	if old == nil {
		errors.Fail(errors.Liquidity, "ask level has no liquidity")
	}
	oldId := AskPoolId(marketId, isYes, oldPriceBps)
	oldPos := askPositionFor(oldId, caller)

	claimed := claimAsk(old, oldPos)
	if !claimed.IsZero() {
		old.CollateralClaimed = math.Add(old.CollateralClaimed, claimed)
		adjustOwed(marketId, claimed, true)
	}
	migrated := withdrawAsk(old, oldPos, sharesToMigrate)
	if old.TotalShares.IsZero() {
		markLevel(marketId, isYes, true, oldPriceBps, false)
	}

	newId := AskPoolId(marketId, isYes, newPriceBps)
	p := existingAskPool(marketId, isYes, newPriceBps)
	if p == nil {
		p = newAskPool(marketId, isYes, newPriceBps)
	}
	depositShares(p, askPositionFor(newId, to), migrated)
	trackAsk(to, newId)
	markLevel(marketId, isYes, true, newPriceBps, true)
	if !claimed.IsZero() {
		sendCoins(cur, to, claimed)
		requireBacked(marketId)
		chain.Emit("ProceedsClaimed", "user", caller.String(), "marketId", marketId,
			"priceBps", math.FormatI64(oldPriceBps), "collateral", claimed.String())
	}
	chain.Emit("PositionMigrated", "user", caller.String(), "marketId", marketId,
		"isAsk", "true", "from", math.FormatI64(oldPriceBps), "to",
		math.FormatI64(newPriceBps), "amount", migrated.String())
	return migrated, claimed
}

// ---------------------------------------------------------------------------
// Bid pool entry points
// ---------------------------------------------------------------------------

// CreateBidPool places collateral on the buy side of a market at a price level.
func CreateBidPool(cur realm, marketId string, collateralIn int64, buyYes bool,
	priceBps int64, to address) string {
	collateral := math.Amount("collateralIn", collateralIn)
	if to == (address("")) {
		to = callerAddr()
	}
	requireOpen(marketId)
	if collateral.IsZero() {
		errors.Fail(errors.Validation, "collateral is zero")
	}
	requirePrice(priceBps)
	userPaid := requireCollateral(collateral)

	poolId := BidPoolId(marketId, buyYes, priceBps)
	p := existingBidPool(marketId, buyYes, priceBps)
	if p == nil {
		p = newBidPool(marketId, buyYes, priceBps)
	}
	depositCollateral(p, bidPositionFor(poolId, to), collateral)
	trackBid(to, poolId)
	adjustOwed(marketId, collateral, false)
	markLevel(marketId, buyYes, false, priceBps, true)
	requireBacked(marketId)
	chain.Emit("BidPoolCreated", "marketId", marketId, "user", callerAddr().String(),
		"bidPoolId", poolId, "collateral", collateral.String(),
		"buyYes", boolString(buyYes), "priceBps", math.FormatI64(priceBps))
	if userPaid {
		runtime.AssertOriginCall()
	}
	return poolId
}

// SellToBid sells shares into one bid level at the price the bidders offered.
func SellToBid(cur realm, marketId string, isYes bool, priceBps int64, sharesWanted,
	minCollateral *uint256.Uint, to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	caller := callerAddr()
	if to == (address("")) {
		to = caller
	}
	requireDeadline(deadline)
	requireOpen(marketId)
	if sharesWanted.IsZero() {
		errors.Fail(errors.Validation, "shares are zero")
	}
	requirePrice(priceBps)

	p := existingBidPool(marketId, isYes, priceBps)
	if p == nil {
		errors.Fail(errors.Liquidity, "bid level has no liquidity")
	}
	maxShares := math.MulDiv(p.TotalCollateral, math.I64(Bps), math.I64(priceBps))
	if sharesWanted.Gt(maxShares) {
		errors.Fail(errors.State, "bid level has insufficient collateral")
	}
	collateralReceived := math.MulDivUp(sharesWanted, math.I64(priceBps), math.I64(Bps))
	if collateralReceived.IsZero() {
		errors.Fail(errors.Validation, "collateral is zero")
	}
	if !minCollateral.IsZero() && collateralReceived.Lt(minCollateral) {
		errors.Fail(errors.Slippage, "collateral below the slippage limit")
	}

	shares.Move(cross(cur), caller, thisAddr(), tokenId(marketId, isYes), sharesWanted)
	fillBid(p, sharesWanted, collateralReceived)
	adjustOwed(marketId, collateralReceived, true)
	if p.TotalCollateral.IsZero() {
		markLevel(marketId, isYes, false, priceBps, false)
	}
	sendCoins(cur, to, collateralReceived)
	requireBacked(marketId)
	chain.Emit("BidFilled", "marketId", marketId, "user", caller.String(),
		"priceBps", math.FormatI64(priceBps), "shares", sharesWanted.String(),
		"collateral", collateralReceived.String())
	return sharesWanted, collateralReceived
}

// ClaimBidShares pays the shares a bid position acquired from fills.
func ClaimBidShares(cur realm, marketId string, isYes bool, priceBps int64,
	to address) *uint256.Uint {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	p := existingBidPool(marketId, isYes, priceBps)
	if p == nil {
		return zero()
	}
	pos := bidPositionFor(BidPoolId(marketId, isYes, priceBps), caller)
	claimable := claimBid(p, pos)
	if claimable.IsZero() {
		return zero()
	}
	p.SharesClaimed = math.Add(p.SharesClaimed, claimable)
	shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), claimable)
	chain.Emit("BidSharesClaimed", "user", caller.String(), "marketId", marketId,
		"priceBps", math.FormatI64(priceBps), "shares", claimable.String())
	return claimable
}

// WithdrawFromBidPool cancels the unspent part of a bid position. Acquired
// shares are claimed first so that the position is not lost.
func WithdrawFromBidPool(cur realm, marketId string, isYes bool, priceBps int64,
	collateralToWithdraw *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	p := existingBidPool(marketId, isYes, priceBps)
	if p == nil {
		errors.Fail(errors.Liquidity, "bid level has no liquidity")
	}
	pos := bidPositionFor(BidPoolId(marketId, isYes, priceBps), caller)

	claimed := claimBid(p, pos)
	if !claimed.IsZero() {
		p.SharesClaimed = math.Add(p.SharesClaimed, claimed)
	}
	withdrawn := withdrawBid(p, pos, collateralToWithdraw)
	adjustOwed(marketId, withdrawn, true)
	if p.TotalCollateral.IsZero() {
		markLevel(marketId, isYes, false, priceBps, false)
	}
	if !claimed.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), claimed)
		chain.Emit("BidSharesClaimed", "user", caller.String(), "marketId", marketId,
			"priceBps", math.FormatI64(priceBps), "shares", claimed.String())
	}
	sendCoins(cur, to, withdrawn)
	requireBacked(marketId)
	chain.Emit("BidCollateralWithdrawn", "user", caller.String(), "marketId", marketId,
		"priceBps", math.FormatI64(priceBps), "collateral", withdrawn.String())
	return withdrawn, claimed
}

// ExitDepletedBidPool burns the units of a provider whose bid pool spent all of
// its collateral.
func ExitDepletedBidPool(cur realm, marketId string, isYes bool, priceBps int64,
	to address) *uint256.Uint {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	p := existingBidPool(marketId, isYes, priceBps)
	if p == nil {
		errors.Fail(errors.Liquidity, "bid level has no liquidity")
	}
	if !p.TotalCollateral.IsZero() {
		errors.Fail(errors.State, "bid level is not depleted")
	}
	pos := bidPositionFor(BidPoolId(marketId, isYes, priceBps), caller)
	if pos.Scaled.IsZero() {
		errors.Fail(errors.State, "caller has no position")
	}
	claimed := claimBid(p, pos)
	burnScaled := pos.Scaled.Clone()
	pos.Scaled = zero()
	pos.SharesDebt = zero()
	p.TotalScaled = math.Sub(p.TotalScaled, burnScaled)

	if !claimed.IsZero() {
		p.SharesClaimed = math.Add(p.SharesClaimed, claimed)
		shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), claimed)
		chain.Emit("BidSharesClaimed", "user", caller.String(), "marketId", marketId,
			"priceBps", math.FormatI64(priceBps), "shares", claimed.String())
	}
	if p.TotalScaled.IsZero() {
		markLevel(marketId, isYes, false, priceBps, false)
	}
	chain.Emit("DepletedPoolExited", "user", caller.String(), "marketId", marketId,
		"isAsk", "false", "priceBps", math.FormatI64(priceBps))
	return claimed
}

// MigrateBidPosition moves a bid position to another price level.
func MigrateBidPosition(cur realm, marketId string, isYes bool, oldPriceBps, newPriceBps int64,
	collateralToMigrate *uint256.Uint, to address) (*uint256.Uint, *uint256.Uint) {
	if to == (address("")) {
		to = callerAddr()
	}
	caller := callerAddr()
	requirePrice(newPriceBps)
	if oldPriceBps == newPriceBps {
		errors.Fail(errors.Validation, "the two price levels are the same")
	}
	old := existingBidPool(marketId, isYes, oldPriceBps)
	if old == nil {
		errors.Fail(errors.Liquidity, "bid level has no liquidity")
	}
	oldId := BidPoolId(marketId, isYes, oldPriceBps)
	oldPos := bidPositionFor(oldId, caller)

	claimed := claimBid(old, oldPos)
	if !claimed.IsZero() {
		old.SharesClaimed = math.Add(old.SharesClaimed, claimed)
	}
	migrated := withdrawBid(old, oldPos, collateralToMigrate)
	adjustOwed(marketId, migrated, true)
	if old.TotalCollateral.IsZero() {
		markLevel(marketId, isYes, false, oldPriceBps, false)
	}

	newId := BidPoolId(marketId, isYes, newPriceBps)
	p := existingBidPool(marketId, isYes, newPriceBps)
	if p == nil {
		p = newBidPool(marketId, isYes, newPriceBps)
	}
	depositCollateral(p, bidPositionFor(newId, to), migrated)
	trackBid(to, newId)
	adjustOwed(marketId, migrated, false)
	markLevel(marketId, isYes, false, newPriceBps, true)
	if !claimed.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, tokenId(marketId, isYes), claimed)
		chain.Emit("BidSharesClaimed", "user", caller.String(), "marketId", marketId,
			"priceBps", math.FormatI64(oldPriceBps), "shares", claimed.String())
	}
	requireBacked(marketId)
	chain.Emit("PositionMigrated", "user", caller.String(), "marketId", marketId,
		"isAsk", "false", "from", math.FormatI64(oldPriceBps), "to",
		math.FormatI64(newPriceBps), "amount", migrated.String())
	return migrated, claimed
}

// ---------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------

// AskDepth returns the shares for sale at one price level.
func AskDepth(marketId string, isYes bool, priceBps int64) *uint256.Uint {
	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil {
		return zero()
	}
	return p.TotalShares.Clone()
}

// BidDepth returns the collateral offered at one price level.
func BidDepth(marketId string, isYes bool, priceBps int64) *uint256.Uint {
	p := existingBidPool(marketId, isYes, priceBps)
	if p == nil {
		return zero()
	}
	return p.TotalCollateral.Clone()
}

// AskDepths returns the shares for sale at a list of price levels, which is the
// getPoolDepths query of the source contract.
func AskDepths(marketId string, isYes bool, prices []int64) []*uint256.Uint {
	out := make([]*uint256.Uint, len(prices))
	for i := 0; i < len(prices); i++ {
		out[i] = AskDepth(marketId, isYes, prices[i])
	}
	return out
}

// BidDepths returns the collateral offered at a list of price levels, which is
// the getBidPoolDepths query of the source contract.
func BidDepths(marketId string, isYes bool, prices []int64) []*uint256.Uint {
	out := make([]*uint256.Uint, len(prices))
	for i := 0; i < len(prices); i++ {
		out[i] = BidDepth(marketId, isYes, prices[i])
	}
	return out
}

// DepthsAt returns the ask and bid depth of the same list of price levels, which
// is the getOrderbook query of the source contract.
func DepthsAt(marketId string, isYes bool, prices []int64) ([]*uint256.Uint, []*uint256.Uint) {
	return AskDepths(marketId, isYes, prices), BidDepths(marketId, isYes, prices)
}

// AskInfo returns the state of one ask pool.
func AskInfo(marketId string, isYes bool, priceBps int64) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := existingAskPool(marketId, isYes, priceBps)
	if p == nil {
		return zero(), zero(), zero()
	}
	return p.TotalShares.Clone(), p.TotalScaled.Clone(), p.CollateralEarned.Clone()
}

// BidInfo returns the state of one bid pool.
func BidInfo(marketId string, isYes bool, priceBps int64) (*uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := existingBidPool(marketId, isYes, priceBps)
	if p == nil {
		return zero(), zero(), zero()
	}
	return p.TotalCollateral.Clone(), p.TotalScaled.Clone(), p.SharesAcquired.Clone()
}

// bestLevel returns the price and the depth of the first level of one side in
// book order, or zero when the side is empty. It reads one entry of the index.
func bestLevel(marketId string, isYes bool, isAsk bool) (int64, *uint256.Uint) {
	priceBps, depth := int64(0), zero()
	eachLevel(marketId, isYes, isAsk, 0, 1, func(level Level) bool {
		priceBps, depth = level.PriceBps, level.Depth
		return true
	})
	return priceBps, depth
}

// BestAsk returns the lowest ask price and its depth, or zero when the side has
// no shares for sale.
func BestAsk(marketId string, isYes bool) (int64, *uint256.Uint) {
	return bestLevel(marketId, isYes, true)
}

// BestBid returns the highest bid price and its depth, or zero when the side has
// no collateral offered.
func BestBid(marketId string, isYes bool) (int64, *uint256.Uint) {
	return bestLevel(marketId, isYes, false)
}

// GetOrderbook returns the leading levels of one market side: at most
// MaxQueryLevels active ask levels from the cheapest price upward, at most
// MaxQueryLevels active bid levels from the highest price downward, and the best
// prices of both sides. MoreAsks and MoreBids report a side that goes deeper,
// and AskPage and BidPage read the rest.
func GetOrderbook(marketId string, isYes bool) Book {
	asks := AskPage(marketId, isYes, 0, MaxQueryLevels)
	bids := BidPage(marketId, isYes, 0, MaxQueryLevels)
	book := Book{
		MarketId:     marketId,
		IsYes:        isYes,
		Asks:         asks.Levels,
		Bids:         bids.Levels,
		MoreAsks:     asks.More,
		MoreBids:     bids.More,
		BestAskPrice: 0,
		BestAskDepth: zero(),
		BestBidPrice: 0,
		BestBidDepth: zero(),
	}
	if len(book.Asks) > 0 {
		book.BestAskPrice = book.Asks[0].PriceBps
		book.BestAskDepth = book.Asks[0].Depth
	}
	if len(book.Bids) > 0 {
		book.BestBidPrice = book.Bids[0].PriceBps
		book.BestBidDepth = book.Bids[0].Depth
	}
	return book
}

// GetSpread returns the best bid and the best ask of one market side.
func GetSpread(marketId string, isYes bool) (int64, *uint256.Uint, int64, *uint256.Uint) {
	bidPrice, bidDepth := BestBid(marketId, isYes)
	askPrice, askDepth := BestAsk(marketId, isYes)
	return bidPrice, bidDepth, askPrice, askDepth
}

// AskPositionOf returns the position of a user in an ask pool.
func AskPositionOf(marketId string, isYes bool, priceBps int64, user address) (
	*uint256.Uint, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := existingAskPool(marketId, isYes, priceBps)
	v := askPositions.Get(AskPoolId(marketId, isYes, priceBps) + "/" + user.String())
	if v == nil {
		return zero(), zero(), zero(), zero()
	}
	pos := v.(*AskPosition)
	withdrawable := zero()
	if p != nil && !p.TotalScaled.IsZero() {
		withdrawable = math.MulDiv(pos.Scaled, p.TotalShares, p.TotalScaled)
	}
	pending := zero()
	if p != nil {
		accumulated := math.MulDiv(pos.Scaled, p.AccCollPerScaled, math.Q())
		if accumulated.Gt(pos.CollDebt) {
			pending = math.Sub(accumulated, pos.CollDebt)
		}
	}
	return pos.Scaled.Clone(), withdrawable, pending, pos.CollDebt.Clone()
}

// BidPositionOf returns the position of a user in a bid pool.
func BidPositionOf(marketId string, isYes bool, priceBps int64, user address) (
	*uint256.Uint, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	p := existingBidPool(marketId, isYes, priceBps)
	v := bidPositions.Get(BidPoolId(marketId, isYes, priceBps) + "/" + user.String())
	if v == nil {
		return zero(), zero(), zero(), zero()
	}
	pos := v.(*BidPosition)
	withdrawable := zero()
	if p != nil && !p.TotalScaled.IsZero() {
		withdrawable = math.MulDiv(pos.Scaled, p.TotalCollateral, p.TotalScaled)
	}
	pending := zero()
	if p != nil {
		accumulated := math.MulDiv(pos.Scaled, p.AccSharesPerScaled, math.Q())
		if accumulated.Gt(pos.SharesDebt) {
			pending = math.Sub(accumulated, pos.SharesDebt)
		}
	}
	return pos.Scaled.Clone(), withdrawable, pending, pos.SharesDebt.Clone()
}

// UserAskView is one order book position of a user.
type UserAskView struct {
	MarketId     string
	IsYes        bool
	IsBid        bool
	PriceBps     int64
	PoolId       string
	Scaled       *uint256.Uint
	Withdrawable *uint256.Uint
	Pending      *uint256.Uint
}

// PositionsOf returns every order book position of a user, up to the limit.
func PositionsOf(user address, limit int) []UserAskView {
	out := []UserAskView{}
	if userBook == nil {
		return out
	}
	prefix := user.String() + "/"
	userBook.Iterate(prefix, prefix+"\xff", func(key string, value any) bool {
		rest := key[len(prefix):]
		if len(rest) < 2 {
			return false
		}
		kind := rest[:1]
		poolId := rest[1:]
		if kind == "A" {
			v := askPools.Get(poolId)
			if v == nil {
				return false
			}
			p := v.(*AskPool)
			scaled, withdrawable, pending, _ := AskPositionOf(p.MarketId, p.IsYes, p.PriceBps, user)
			out = append(out, UserAskView{MarketId: p.MarketId, IsYes: p.IsYes, IsBid: false,
				PriceBps: p.PriceBps, PoolId: poolId, Scaled: scaled,
				Withdrawable: withdrawable, Pending: pending})
			return len(out) >= limit
		}
		v := bidPools.Get(poolId)
		if v == nil {
			return false
		}
		p := v.(*BidPool)
		scaled, withdrawable, pending, _ := BidPositionOf(p.MarketId, p.BuyYes, p.PriceBps, user)
		out = append(out, UserAskView{MarketId: p.MarketId, IsYes: p.BuyYes, IsBid: true,
			PriceBps: p.PriceBps, PoolId: poolId, Scaled: scaled,
			Withdrawable: withdrawable, Pending: pending})
		return len(out) >= limit
	})
	return out
}

// OwedOf returns the collateral the realm holds for the book of one market.
func OwedOf(marketId string) *uint256.Uint {
	return treeUint(owed, marketId).Clone()
}

// RecomputeOwed derives the collateral obligation of a market from the pools.
// The tests compare it with the running total to prove that the bookkeeping of
// every entry point stayed correct.
func RecomputeOwed(marketId string) *uint256.Uint {
	total := zero()
	askPools.Iterate("", "", func(key string, value any) bool {
		p := value.(*AskPool)
		if p.MarketId == marketId {
			total = math.Add(total, math.Sub(p.CollateralEarned, p.CollateralClaimed))
		}
		return false
	})
	bidPools.Iterate("", "", func(key string, value any) bool {
		p := value.(*BidPool)
		if p.MarketId == marketId {
			total = math.Add(total, p.TotalCollateral)
		}
		return false
	})
	return total
}

// RecomputeSharesOwed returns the shares the realm holds for the providers of a
// market side: the ask inventory plus the shares the bid pools acquired and did
// not hand out yet.
func RecomputeSharesOwed(marketId string, isYes bool) *uint256.Uint {
	total := zero()
	askPools.Iterate("", "", func(key string, value any) bool {
		p := value.(*AskPool)
		if p.MarketId == marketId && p.IsYes == isYes {
			total = math.Add(total, p.TotalShares)
		}
		return false
	})
	bidPools.Iterate("", "", func(key string, value any) bool {
		p := value.(*BidPool)
		if p.MarketId == marketId && p.BuyYes == isYes {
			total = math.Add(total, math.Sub(p.SharesAcquired, p.SharesClaimed))
		}
		return false
	})
	return total
}

// levelCount returns the number of levels a view shows for one side, or says
// that the side has more levels than one read returns.
func levelCount(levels []Level, more bool) string {
	if more {
		return "more than " + strconv.Itoa(len(levels))
	}
	return strconv.Itoa(len(levels))
}

// Render shows the books of every market, or of one market. Each side shows at
// most MaxQueryLevels levels. A side with more levels says so, and the detail
// of a market names the cursor that reads the rest.
func Render(path string) string {
	var b strings.Builder
	b.WriteString("# Gauge orderbook\n\n")
	if path == "" {
		b.WriteString("markets with levels: " + strconv.Itoa(markets.Size()) + "\n")
		markets.Iterate("", "", func(key string, value any) bool {
			book := GetOrderbook(key, true)
			no := GetOrderbook(key, false)
			b.WriteString("\n## " + key + "\n")
			b.WriteString("- yes asks: " + levelCount(book.Asks, book.MoreAsks) +
				", yes bids: " + levelCount(book.Bids, book.MoreBids) + "\n")
			b.WriteString("- no asks: " + levelCount(no.Asks, no.MoreAsks) +
				", no bids: " + levelCount(no.Bids, no.MoreBids) + "\n")
			b.WriteString("- best yes ask: " + math.FormatI64(book.BestAskPrice) +
				" bps, depth " + book.BestAskDepth.String() + "\n")
			b.WriteString("- best yes bid: " + math.FormatI64(book.BestBidPrice) +
				" bps, depth " + book.BestBidDepth.String() + "\n")
			return false
		})
		return b.String()
	}
	writeSide := func(isYes bool) {
		book := GetOrderbook(path, isYes)
		side := "NO"
		if isYes {
			side = "YES"
		}
		b.WriteString("\n## " + side + " side\n\n")
		b.WriteString("asks (shares for sale, cheapest first):\n")
		if len(book.Asks) == 0 {
			b.WriteString("- none\n")
		}
		for _, level := range book.Asks {
			b.WriteString("- " + math.FormatI64(level.PriceBps) + " bps: " +
				level.Depth.String() + " shares\n")
		}
		if book.MoreAsks {
			last := math.FormatI64(book.Asks[len(book.Asks)-1].PriceBps)
			b.WriteString("- more ask levels above " + last + " bps: AskPage with cursor " +
				last + "\n")
		}
		b.WriteString("bids (collateral offered, highest first):\n")
		if len(book.Bids) == 0 {
			b.WriteString("- none\n")
		}
		for _, level := range book.Bids {
			b.WriteString("- " + math.FormatI64(level.PriceBps) + " bps: " +
				level.Depth.String() + " collateral\n")
		}
		if book.MoreBids {
			last := math.FormatI64(book.Bids[len(book.Bids)-1].PriceBps)
			b.WriteString("- more bid levels below " + last + " bps: BidPage with cursor " +
				last + "\n")
		}
	}
	b.WriteString("\nmarket " + path + "\n")
	writeSide(true)
	writeSide(false)
	b.WriteString("\ncollateral owed: " + OwedOf(path).String() + "\n")
	return b.String()
}
