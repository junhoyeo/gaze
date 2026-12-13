// Package pmrouter is the peer to peer limit order layer of Gauge.
//
// It ports PMRouter.sol. A maker escrows one side of a market at a fixed ratio
// of shares to collateral: a buy order escrows collateral and receives shares
// when a taker sells into it, and a sell order escrows shares and receives
// collateral when a taker buys from it. An order may allow partial fills, it
// expires at a deadline, and whatever the taker pays lands in a pot that the
// maker claims.
//
// In the source contract the escrow itself lives in the ZAMM order book. A Gno
// realm cannot hand custody to another realm's internal order book, so the
// escrow lives here: the realm holds the collateral and the shares, the fill
// arithmetic reproduces the ratio pricing of the ZAMM order, and the AMM is
// used directly for the swap paths.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). The economic design is theirs; the Gno
// adaptation is described in docs/PORTING.md. See README.md for the credit.
package pmrouter

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/banker"
	"chain/runtime"
	"chain/runtime/unsafe"
	"crypto/keccak256"
	"encoding/hex"
	"sort"
	"strconv"
	"strings"
	"time"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Denom is the collateral denom the order layer escrows.
const Denom = "ugnot"

// Order is one escrowed limit order.
type Order struct {
	Hash             string
	Owner            address
	MarketId         string
	IsYes            bool
	IsBuy            bool
	Shares           *uint256.Uint // total shares of the order
	Collateral       *uint256.Uint // total collateral of the order
	SharesFilled     *uint256.Uint
	CollateralFilled *uint256.Uint
	Deadline         int64
	PartialFill      bool
	Active           bool
	EscrowShares     *uint256.Uint // remaining escrowed shares of a sell order
	EscrowCollateral *uint256.Uint // remaining escrowed collateral of a buy order
	ClaimableShares  *uint256.Uint // shares a buy order acquired, waiting for the maker
	ClaimableColl    *uint256.Uint // collateral a sell order earned, waiting for the maker
}

// Level is one price level of the order book view.
type Level struct {
	PriceBps int64
	Shares   *uint256.Uint
	Collateral *uint256.Uint
	Count    int
}

var (
	admin        address   // the account that sets the fee tier of a market
	orders       *avl.Tree // order hash -> *Order
	marketOrders *avl.Tree // marketId + "/" + index -> order hash
	userOrders   *avl.Tree // user + "/" + index -> order hash
	marketCount  *avl.Tree // marketId -> int
	userCount    *avl.Tree // user -> int
	feeIds       *avl.Tree // marketId -> fee id of the canonical pool
	nonces       *avl.Tree // user -> int, makes every order hash unique
	tradeTotal   *avl.Tree // marketId -> filled shares, for the market view
)

func init() {
	orders = avl.NewTree()
	marketOrders = avl.NewTree()
	userOrders = avl.NewTree()
	marketCount = avl.NewTree()
	userCount = avl.NewTree()
	feeIds = avl.NewTree()
	nonces = avl.NewTree()
	tradeTotal = avl.NewTree()
	// Deployment and init are one transaction, so the origin caller is the
	// account that deployed the realm.
	admin = unsafe.OriginCaller()
	chain.Emit("AdminSet", "admin", admin.String())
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

func boolString(v bool) string {
	if v {
		return "true"
	}
	return "false"
}

func itoa(v int) string {
	return strconv.Itoa(v)
}

func treeInt(t *avl.Tree, key string) int {
	v := t.Get(key)
	if v == nil {
		return 0
	}
	return v.(int)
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

// Admin returns the account that registers markets and their fee tiers.
func Admin() address {
	return admin
}

// SetAdmin hands the registration of markets to a new administrator, which must
// be a valid address.
func SetAdmin(cur realm, next address) {
	requireAdmin()
	if !next.IsValid() {
		errors.Fail(errors.Validation, "invalid admin address")
	}
	admin = next
	chain.Emit("AdminSet", "admin", next.String())
}

func requireAdmin() {
	if callerAddr() != admin {
		errors.Fail(errors.Unauthorized, "caller is not the admin")
	}
}

// Register enables orders on a market and records the fee tier of its pool.
// Only the admin registers a market, so nobody else can move it to another fee
// tier.
func Register(cur realm, marketId, feeId string) {
	requireAdmin()
	GetMarketOrPanic(marketId)
	if feeId == "" {
		feeId = "30"
	}
	feeIds.Set(marketId, feeId)
	chain.Emit("MarketRegistered", "marketId", marketId, "feeId", feeId)
}

// GetMarketOrPanic returns a market that orders can serve and panics when the
// market realm does not know it. It returns the market realm's copy of the
// record, which shares no pointer with that realm's storage.
func GetMarketOrPanic(marketId string) pamm.MarketView {
	return pamm.MarketInfo(marketId)
}

// FeeIdOf returns the registered fee tier of a market.
func FeeIdOf(marketId string) string {
	v := feeIds.Get(marketId)
	if v == nil {
		return "30"
	}
	return v.(string)
}

// IsRegistered reports whether a market accepts orders.
func IsRegistered(marketId string) bool {
	return feeIds.Has(marketId)
}

func poolIdOf(marketId string) string {
	m := pamm.GetMarket(marketId)
	_, _, _, poolId := amm.PoolKey(m.Id, m.NoId, FeeIdOf(marketId))
	return poolId
}

// orderHash derives a unique id for an order of a maker.
func orderHash(owner address, marketId string, isYes, isBuy bool, sharesIn, collateralIn *uint256.Uint,
	deadline int64, partialFill bool, nonce int) string {
	raw := "ORDER:" + owner.String() + ":" + marketId + ":" + boolString(isYes) + ":" +
		boolString(isBuy) + ":" + sharesIn.String() + ":" + collateralIn.String() + ":" +
		math.FormatI64(deadline) + ":" + boolString(partialFill) + ":" + itoa(nonce)
	h := keccak256.Sum256([]byte(raw))
	return hex.EncodeToString(h[:])
}

// nextNonce hands out the per maker counter that keeps order ids unique.
func nextNonce(owner address) int {
	key := owner.String()
	n := treeInt(nonces, key)
	nonces.Set(key, n+1)
	return n
}

func getOrder(orderHash string) *Order {
	v := orders.Get(orderHash)
	if v == nil {
		errors.Fail(errors.NotFound, "order not found")
	}
	return v.(*Order)
}

// MakeOrder escrows one side of a market and posts limit order.
//
// A buy order escrows collateral and asks for shares. A sell order escrows
// shares and asks for collateral. The ratio between the two amounts is the
// price the maker accepts.
func MakeOrder(cur realm, marketId string, isYes, isBuy bool, sharesIn, collateralIn int64,
	deadline int64, partialFill bool, to address) string {
	shareAmount := math.Amount("sharesIn", sharesIn)
	collateral := math.Amount("collateralIn", collateralIn)
	owner := callerAddr()
	if to == (address("")) {
		to = owner
	}
	if !IsRegistered(marketId) {
		errors.Fail(errors.Unauthorized, "market is not registered for orders")
	}
	requireOpen(marketId)
	if shareAmount.IsZero() || collateral.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	m := pamm.GetMarket(marketId)
	if deadline <= nowUnix() {
		errors.Fail(errors.Timing, "deadline passed")
	}
	if deadline > m.Close {
		deadline = m.Close
	}

	hash := orderHash(to, marketId, isYes, isBuy, shareAmount, collateral, deadline, partialFill,
		nextNonce(to))
	if orders.Has(hash) {
		errors.Fail(errors.State, "order exists")
	}

	order := &Order{
		Hash:             hash,
		Owner:            to,
		MarketId:         marketId,
		IsYes:            isYes,
		IsBuy:            isBuy,
		Shares:           shareAmount.Clone(),
		Collateral:       collateral.Clone(),
		SharesFilled:     zero(),
		CollateralFilled: zero(),
		Deadline:         deadline,
		PartialFill:      partialFill,
		Active:           true,
		EscrowShares:     zero(),
		EscrowCollateral: zero(),
		ClaimableShares:  zero(),
		ClaimableColl:    zero(),
	}

	userPaid := false
	if isBuy {
		// The message must carry the collateral of a buy order.
		if selfCoin() < math.ToInt64(collateral) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
		}
		userPaid = requirePaid(collateral)
		order.EscrowCollateral = collateral.Clone()
	} else {
		shares.Move(cross(cur), owner, thisAddr(), tokenId(marketId, isYes), shareAmount)
		order.EscrowShares = shareAmount.Clone()
	}

	orders.Set(hash, order)
	indexOrder(marketId, hash, to)
	chain.Emit("OrderPlaced", "orderHash", hash, "marketId", marketId, "owner", to.String(),
		"isYes", boolString(isYes), "isBuy", boolString(isBuy), "shares", shareAmount.String(),
		"collateral", collateral.String(), "deadline", math.FormatI64(deadline),
		"partialFill", boolString(partialFill))
	if userPaid {
		runtime.AssertOriginCall()
	}
	return hash
}

func indexOrder(marketId, hash string, owner address) {
	mi := treeInt(marketCount, marketId)
	marketOrders.Set(marketId+"/"+padIndex(mi), hash)
	marketCount.Set(marketId, mi+1)
	ui := treeInt(userCount, owner.String())
	userOrders.Set(owner.String()+"/"+padIndex(ui), hash)
	userCount.Set(owner.String(), ui+1)
}

func padIndex(i int) string {
	s := strconv.Itoa(i)
	for len(s) < 8 {
		s = "0" + s
	}
	return s
}

// FillOrder fills an order from the taker side. A buy order is filled by a taker
// that sells shares to it, and a sell order is filled by a taker that buys
// shares from it. A zero amount fills everything that is available.
func FillOrder(cur realm, orderHash string, sharesToFill int64,
	to address) (*uint256.Uint, *uint256.Uint) {
	fillShares := math.Amount("sharesToFill", sharesToFill)
	movedShares, movedCollateral, userPaid := fillOrder(cur, orderHash, fillShares, to, true)
	if userPaid {
		runtime.AssertOriginCall()
	}
	return movedShares, movedCollateral
}

// fillOrder fills an order for the caller of the entry point. With
// checkPayment it checks that the message paid exactly this fill and reports
// whether a user paid. FillOrdersThenSwap checks its whole budget itself,
// because one payment covers several fills there.
func fillOrder(cur realm, orderHash string, sharesToFill *uint256.Uint,
	to address, checkPayment bool) (*uint256.Uint, *uint256.Uint, bool) {
	taker := callerAddr()
	if to == (address("")) {
		to = taker
	}
	order := getOrder(orderHash)
	if !order.Active {
		errors.Fail(errors.State, "order is not active")
	}
	requireOpen(order.MarketId)
	if nowUnix() > order.Deadline {
		errors.Fail(errors.Timing, "order expired")
	}

	remainingShares := math.Sub(order.Shares, order.SharesFilled)
	if remainingShares.IsZero() {
		errors.Fail(errors.State, "order is not active")
	}
	fill := remainingShares.Clone()
	if !sharesToFill.IsZero() && sharesToFill.Lt(remainingShares) {
		fill = sharesToFill.Clone()
	}
	if !order.PartialFill && fill.Lt(remainingShares) {
		errors.Fail(errors.Validation, "the order must be filled in full")
	}
	if fill.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}

	var movedShares *uint256.Uint
	var movedCollateral *uint256.Uint
	userPaid := false

	if order.IsBuy {
		// The taker sells shares and receives collateral from the escrow.
		movedShares = fill
		movedCollateral = math.MulDiv(fill, order.Collateral, order.Shares)
		if fill.Eq(remainingShares) {
			movedCollateral = order.EscrowCollateral.Clone()
		}
		if movedCollateral.IsZero() {
			errors.Fail(errors.Validation, "amount is zero")
		}
		if order.EscrowCollateral.Lt(movedCollateral) {
			movedCollateral = order.EscrowCollateral.Clone()
		}
		shares.Move(cross(cur), taker, thisAddr(), tokenId(order.MarketId, order.IsYes), movedShares)
		order.EscrowCollateral = math.Sub(order.EscrowCollateral, movedCollateral)
		order.ClaimableShares = math.Add(order.ClaimableShares, movedShares)
		sendCoins(cur, to, movedCollateral)
	} else {
		// The taker buys shares and pays collateral to the escrow.
		movedShares = fill
		// Price the cumulative filled quantity and charge only its increment.
		// This carries rounding across fills and makes the final total exact.
		totalFilled := math.Add(order.SharesFilled, fill)
		totalDue := math.MulDivUp(totalFilled, order.Collateral, order.Shares)
		movedCollateral = math.Sub(totalDue, order.CollateralFilled)
		// A partial fill must have a price and leave at least one unit of
		// collateral for the remaining shares. Otherwise fill the rest together.
		if !fill.Eq(remainingShares) && (movedCollateral.IsZero() || totalDue.Eq(order.Collateral)) {
			errors.Fail(errors.Validation, "fill too small or leaves an unpriced remainder")
		}
		if selfCoin() < math.ToInt64(movedCollateral) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
		}
		if checkPayment {
			userPaid = requirePaid(movedCollateral)
		}
		if order.EscrowShares.Lt(movedShares) {
			movedShares = order.EscrowShares.Clone()
		}
		order.EscrowShares = math.Sub(order.EscrowShares, movedShares)
		order.ClaimableColl = math.Add(order.ClaimableColl, movedCollateral)
		shares.Move(cross(cur), thisAddr(), to, tokenId(order.MarketId, order.IsYes), movedShares)
	}

	order.SharesFilled = math.Add(order.SharesFilled, movedShares)
	order.CollateralFilled = math.Add(order.CollateralFilled, movedCollateral)
	if order.SharesFilled.Eq(order.Shares) {
		order.Active = false
	}
	tradeTotal.Set(order.MarketId, math.Add(treeUint(tradeTotal, order.MarketId), movedShares))
	chain.Emit("OrderFilled", "orderHash", orderHash, "taker", taker.String(),
		"shares", movedShares.String(), "collateral", movedCollateral.String(),
		"to", to.String())
	return movedShares, movedCollateral, userPaid
}

// CancelOrder returns the escrow that is left and pays any proceeds that have
// not been claimed yet.
func CancelOrder(cur realm, orderHash string, to address) (*uint256.Uint, *uint256.Uint) {
	owner := callerAddr()
	if to == (address("")) {
		to = owner
	}
	order := getOrder(orderHash)
	if order.Owner != owner {
		errors.Fail(errors.Unauthorized, "caller is not the order owner")
	}
	refundedShares := zero()
	refundedCollateral := zero()
	if order.IsBuy {
		refundedCollateral = order.EscrowCollateral.Clone()
		order.EscrowCollateral = zero()
	} else {
		refundedShares = order.EscrowShares.Clone()
		order.EscrowShares = zero()
	}
	order.Active = false
	if !refundedCollateral.IsZero() {
		sendCoins(cur, to, refundedCollateral)
	}
	if !refundedShares.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, tokenId(order.MarketId, order.IsYes), refundedShares)
	}
	chain.Emit("OrderCancelled", "orderHash", orderHash, "owner", owner.String())
	return refundedShares, refundedCollateral
}

// ClaimProceeds pays what the order acquired or earned from its fills.
func ClaimProceeds(cur realm, orderHash string, to address) (*uint256.Uint, *uint256.Uint) {
	owner := callerAddr()
	if to == (address("")) {
		to = owner
	}
	order := getOrder(orderHash)
	if order.Owner != owner {
		errors.Fail(errors.Unauthorized, "caller is not the order owner")
	}
	sharesOut := order.ClaimableShares.Clone()
	collateralOut := order.ClaimableColl.Clone()
	order.ClaimableShares = zero()
	order.ClaimableColl = zero()
	if !sharesOut.IsZero() {
		shares.Move(cross(cur), thisAddr(), to, tokenId(order.MarketId, order.IsYes), sharesOut)
	}
	if !collateralOut.IsZero() {
		sendCoins(cur, to, collateralOut)
	}
	chain.Emit("ProceedsClaimed", "orderHash", orderHash, "to", to.String(),
		"shares", sharesOut.String(), "collateral", collateralOut.String())
	return sharesOut, collateralOut
}

// ---------------------------------------------------------------------------
// Collateral custody
// ---------------------------------------------------------------------------

func selfCoin() int64 {
	return banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
}

func originSendOf(denom string) *uint256.Uint {
	for _, coin := range unsafe.OriginSend() {
		if coin.Denom == denom {
			return uint256.NewUint(uint64(coin.Amount))
		}
	}
	return zero()
}

func trustedCaller() bool {
	prev := unsafe.PreviousRealm().PkgPath()
	return prev == shares.RouterPath || prev == shares.PammPath || prev == shares.PmRouterPath
}

// requirePaid verifies that a message delivered the collateral it is about to
// spend. A trusted deployment realm must have transferred the coins in before
// the call. Otherwise the caller must be a direct user call that carries the
// coins: in a MsgCall the chain credits them to this realm before execution. A
// MsgRun script also reports its coins in OriginSend, but they stay with the
// script's caller, so IsUserCall is required rather than IsUser. The user must
// send exactly the amount, in this denom only, so nothing is left stranded
// here. An entry point with a spending ceiling passes the ceiling and refunds
// the part it does not spend.
//
// It reports whether a user paid. The entry point then calls
// runtime.AssertOriginCall in its own body, because that assertion counts call
// frames and fails from inside a helper. It runs at the end of the body: a
// message is atomic, so its failure reverts everything the call did.
func requirePaid(amount *uint256.Uint) bool {
	if trustedCaller() {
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

func sendCoins(cur realm, to address, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	if selfCoin() < n {
		errors.Fail(errors.Transfer, "order layer balance below payout")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), to,
		chain.NewCoins(chain.NewCoin(Denom, n)))
}

func treeUint(t *avl.Tree, key string) *uint256.Uint {
	v := t.Get(key)
	if v == nil {
		return uint256.Zero()
	}
	return v.(*uint256.Uint)
}

// ---------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------

// OrderView is a copy of an order for callers outside the realm.
func OrderView(orderHash string) Order {
	return copyOrder(getOrder(orderHash))
}

func copyOrder(o *Order) Order {
	return Order{
		Hash:             o.Hash,
		Owner:            o.Owner,
		MarketId:         o.MarketId,
		IsYes:            o.IsYes,
		IsBuy:            o.IsBuy,
		Shares:           o.Shares.Clone(),
		Collateral:       o.Collateral.Clone(),
		SharesFilled:     o.SharesFilled.Clone(),
		CollateralFilled: o.CollateralFilled.Clone(),
		Deadline:         o.Deadline,
		PartialFill:      o.PartialFill,
		Active:           o.Active,
		EscrowShares:     o.EscrowShares.Clone(),
		EscrowCollateral: o.EscrowCollateral.Clone(),
		ClaimableShares:  o.ClaimableShares.Clone(),
		ClaimableColl:    o.ClaimableColl.Clone(),
	}
}

// GetOrder returns an order by id.
func GetOrder(orderHash string) Order {
	return OrderView(orderHash)
}

// IsOrderActive reports whether an order can still be filled.
func IsOrderActive(orderHash string) bool {
	v := orders.Get(orderHash)
	if v == nil {
		return false
	}
	o := v.(*Order)
	if !o.Active {
		return false
	}
	if nowUnix() > o.Deadline {
		return false
	}
	return pamm.TradingOpen(o.MarketId)
}

// GetMarketOrderCount returns the number of orders ever placed on a market.
func GetMarketOrderCount(marketId string) int {
	return treeInt(marketCount, marketId)
}

// GetUserOrderCount returns the number of orders ever placed by a user.
func GetUserOrderCount(user address) int {
	return treeInt(userCount, user.String())
}

// GetMarketOrderHashes returns a page of the order ids of a market.
func GetMarketOrderHashes(marketId string, offset, limit int) []string {
	return pageOf(marketOrders, marketId+"/", offset, limit)
}

// GetUserOrderHashes returns a page of the order ids of a user.
func GetUserOrderHashes(user address, offset, limit int) []string {
	return pageOf(userOrders, user.String()+"/", offset, limit)
}

func pageOf(t *avl.Tree, prefix string, offset, limit int) []string {
	out := []string{}
	if limit <= 0 {
		limit = 50
	}
	i := 0
	t.Iterate(prefix, prefix+"\xff", func(key string, value any) bool {
		if i < offset {
			i++
			return false
		}
		out = append(out, value.(string))
		i++
		return len(out) >= limit
	})
	return out
}

// GetActiveOrders returns up to limit live orders of one side of a market, in
// the order they were placed.
func GetActiveOrders(marketId string, isYes, isBuy bool, limit int) []Order {
	out := []Order{}
	for _, hash := range GetMarketOrderHashes(marketId, 0, GetMarketOrderCount(marketId)) {
		o := getOrder(hash)
		if !o.Active || o.IsYes != isYes || o.IsBuy != isBuy {
			continue
		}
		if nowUnix() > o.Deadline {
			continue
		}
		out = append(out, copyOrder(o))
		if len(out) >= limit {
			break
		}
	}
	return out
}

// priceBpsOf returns the price of an order in basis points of collateral per
// share.
func priceBpsOf(o *Order) int64 {
	if o.Shares.IsZero() {
		return 0
	}
	return math.ToInt64(math.MulDiv(o.Collateral, math.I64(math.BPS), o.Shares))
}

// GetOrderbook returns the aggregated bid and ask levels of one side of a
// market. Bids are the buy orders, priced high to low, and asks are the sell
// orders, priced low to high. Depth orders beyond the limit are ignored.
func GetOrderbook(marketId string, isYes bool, depth int) ([]Level, []Level) {
	if depth <= 0 {
		depth = 50
	}
	hashes := GetMarketOrderHashes(marketId, 0, GetMarketOrderCount(marketId))
	if len(hashes) > depth {
		hashes = hashes[len(hashes)-depth:]
	}
	bids := []Level{}
	asks := []Level{}
	for _, hash := range hashes {
		o := getOrder(hash)
		if !o.Active || o.IsYes != isYes || nowUnix() > o.Deadline {
			continue
		}
		price := priceBpsOf(o)
		var size *uint256.Uint
		if o.IsBuy {
			size = o.EscrowCollateral.Clone()
		} else {
			size = o.EscrowShares.Clone()
		}
		if size.IsZero() {
			continue
		}
		if o.IsBuy {
			bids = addLevel(bids, price, size, o.IsBuy)
		} else {
			asks = addLevel(asks, price, size, o.IsBuy)
		}
	}
	sortLevels(bids, false)
	sortLevels(asks, true)
	return bids, asks
}

func addLevel(levels []Level, price int64, size *uint256.Uint, isBuy bool) []Level {
	for i := 0; i < len(levels); i++ {
		if levels[i].PriceBps == price {
			if isBuy {
				levels[i].Collateral = math.Add(levels[i].Collateral, size)
			} else {
				levels[i].Shares = math.Add(levels[i].Shares, size)
			}
			levels[i].Count++
			return levels
		}
	}
	level := Level{PriceBps: price, Shares: zero(), Collateral: zero(), Count: 1}
	if isBuy {
		level.Collateral = size
	} else {
		level.Shares = size
	}
	return append(levels, level)
}

// sortLevels orders the levels by price. Insertion sort keeps the package free
// of a dependency and the level count is small.
func sortLevels(levels []Level, ascending bool) {
	for i := 1; i < len(levels); i++ {
		item := levels[i]
		j := i - 1
		for j >= 0 {
			swap := false
			if ascending {
				swap = levels[j].PriceBps > item.PriceBps
			} else {
				swap = levels[j].PriceBps < item.PriceBps
			}
			if !swap {
				break
			}
			levels[j+1] = levels[j]
			j--
		}
		levels[j+1] = item
	}
}

// FilledShares returns the shares that orders of a market have traded.
func FilledShares(marketId string) *uint256.Uint {
	return treeUint(tradeTotal, marketId).Clone()
}

// Render shows the order layer.
func Render(path string) string {
	var b strings.Builder
	b.WriteString("# Gauge limit orders\n\n")
	if path == "" {
		b.WriteString("markets: " + itoa(feeIds.Size()) + "\n")
		feeIds.Iterate("", "", func(key string, value any) bool {
			b.WriteString("\n## " + key + "\n")
			b.WriteString("- orders: " + itoa(GetMarketOrderCount(key)) + "\n")
			b.WriteString("- filled shares: " + FilledShares(key).String() + "\n")
			return false
		})
		return b.String()
	}
	marketId := path
	bids, asks := GetOrderbook(marketId, true, 20)
	b.WriteString("\nmarket " + marketId + "\n")
	b.WriteString("yes bids (buy orders, highest first):\n")
	if len(bids) == 0 {
		b.WriteString("- none\n")
	}
	for _, l := range bids {
		b.WriteString("- " + math.FormatI64(l.PriceBps) + " bps: collateral " +
			l.Collateral.String() + " in " + itoa(l.Count) + " orders\n")
	}
	b.WriteString("yes asks (sell orders, cheapest first):\n")
	if len(asks) == 0 {
		b.WriteString("- none\n")
	}
	for _, l := range asks {
		b.WriteString("- " + math.FormatI64(l.PriceBps) + " bps: shares " +
			l.Shares.String() + " in " + itoa(l.Count) + " orders\n")
	}
	return b.String()
}

// SwapShares swaps one side of a market for the other through the AMM.
func SwapShares(cur realm, marketId string, fromYes bool, amount, minOut *uint256.Uint,
	to address) *uint256.Uint {
	if to == (address("")) {
		to = callerAddr()
	}
	if amount.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	requireOpen(marketId)
	m := pamm.GetMarket(marketId)
	pamm.EnsurePool(cross(cur), marketId, FeeIdOf(marketId))
	_, id1, _, poolId := amm.PoolKey(m.Id, m.NoId, FeeIdOf(marketId))
	inId := m.Id
	if !fromYes {
		inId = m.NoId
	}
	zeroForOne := id1 != inId
	return amm.SwapExactIn(cross(cur), callerAddr(), poolId, amount, minOut, zeroForOne, to)
}

// routedOrders keeps the individual order IDs that the aggregated book view
// discards. Compare the actual ratios so sub-basis-point prices stay distinct.
type routedOrders []Order

func (r routedOrders) Len() int { return len(r) }

func (r routedOrders) Swap(i, j int) { r[i], r[j] = r[j], r[i] }

func (r routedOrders) Less(i, j int) bool {
	a, b := r[i], r[j]
	if a.IsBuy {
		a, b = b, a // higher bids first
	}
	// Compare a.collateral/a.shares < b.collateral/b.shares. Scale down
	// the larger order so the quotient always fits, rounding toward the
	// integer on the other side of the strict comparison.
	if a.Shares.Gte(b.Shares) {
		return math.MulDiv(a.Collateral, b.Shares, a.Shares).Lt(b.Collateral)
	}
	return math.MulDivUp(b.Collateral, a.Shares, b.Shares).Gt(a.Collateral)
}

// FillOrdersThenSwap fills the orders of one side of a market first and swaps the
// remainder through the AMM.
//
// When isBuy is true the caller buys shares: the sell orders of the book are
// filled from the cheapest price and the rest is bought from the AMM with the
// remaining collateral. When isBuy is false the caller sells shares: the buy
// orders are filled from the highest price and the rest is sold to the AMM.
func FillOrdersThenSwap(cur realm, marketId string, isYes, isBuy bool, amount, limit, minOut int64,
	to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	budget := math.Amount("amount", amount)
	minimum := math.Amount("minOut", minOut)
	if limit < 0 {
		errors.Fail(errors.Validation, "limit is negative")
	}
	if to == (address("")) {
		to = callerAddr()
	}
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "deadline passed")
	}
	requireOpen(marketId)
	if budget.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}

	// Check the entire budget before using any part for a fill or the AMM.
	userPaid := false
	if isBuy {
		if selfCoin() < math.ToInt64(budget) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
		}
		userPaid = requirePaid(budget)
	}

	filledShares := zero()
	filledCollateral := zero()
	remaining := budget.Clone()
	maxOrders := 50
	if limit != 0 {
		maxOrders = int(limit)
	}

	// Apply the fill limit after sorting and skipping incompatible orders.
	// Stable sorting preserves arrival order among equally priced orders.
	book := routedOrders(GetActiveOrders(marketId, isYes, !isBuy, GetMarketOrderCount(marketId)))
	sort.Stable(book)
	for _, o := range book {
		if maxOrders <= 0 || remaining.IsZero() {
			break
		}
		q := math.Sub(o.Shares, o.SharesFilled)
		if isBuy {
			if remaining.Lt(math.Sub(o.Collateral, o.CollateralFilled)) {
				if !o.PartialFill {
					continue
				}
				// Invert FillOrder's cumulative ceiling to find the largest
				// total quantity covered by the previous and current payments.
				paidThrough := math.Add(o.CollateralFilled, remaining)
				maxTotalShares := math.MulDiv(paidThrough, o.Shares, o.Collateral)
				q = math.Sub(maxTotalShares, o.SharesFilled)
			}
		} else if remaining.Lt(q) {
			if !o.PartialFill || math.MulDiv(remaining, o.Collateral, o.Shares).IsZero() {
				continue
			}
			q = remaining
		}
		if q.IsZero() {
			continue
		}
		movedShares, movedCollateral, _ := fillOrder(cur, o.Hash, q, to, false)
		filledShares = math.Add(filledShares, movedShares)
		filledCollateral = math.Add(filledCollateral, movedCollateral)
		if isBuy {
			remaining = math.Sub(remaining, movedCollateral)
		} else {
			remaining = math.Sub(remaining, movedShares)
		}
		maxOrders--
	}

	swapped := zero()
	if isBuy {
		// A completed book fill can leave too little collateral for a swap.
		// Return such dust to the payer even when the recipient differs.
		if !remaining.IsZero() {
			if !filledShares.IsZero() && buyRemainderIsDust(marketId, isYes, remaining) {
				sendCoins(cur, callerAddr(), remaining)
			} else {
				swapped = swapWithCollateral(cur, marketId, isYes, remaining, to)
			}
		}
	} else if !remaining.IsZero() {
		// The remainder is a share position that the AMM sells.
		swapped = sellSharesForCollateral(cur, marketId, isYes, remaining, to)
	}

	if isBuy {
		// A buy yields shares from the book and from the swap.
		total := math.Add(filledShares, swapped)
		if !minimum.IsZero() && total.Lt(minimum) {
			errors.Fail(errors.Slippage, "insufficient output")
		}
		if userPaid {
			runtime.AssertOriginCall()
		}
		return total, filledShares
	}
	// A sale yields collateral from the book and from the swap.
	total := math.Add(filledCollateral, swapped)
	if total.IsZero() {
		errors.Fail(errors.Liquidity, "insufficient liquidity for a sale")
	}
	if !minimum.IsZero() && total.Lt(minimum) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	return total, filledShares
}

// buyRemainderIsDust checks the opposite leg of a collateral split. Missing
// liquidity and halted markets still go through the usual AMM error path.
func buyRemainderIsDust(marketId string, buyYes bool, amount *uint256.Uint) bool {
	poolId := poolIdOf(marketId)
	now := nowUnix()
	if !amm.HasHook(poolId) || amm.CurrentFeeBps(poolId, now) >= math.BPS {
		return false
	}
	r0, r1 := amm.Reserves(poolId)
	if r0.IsZero() || r1.IsZero() {
		return false
	}
	m := pamm.GetMarket(marketId)
	zeroForOne := buyYes == (m.NoId < m.Id)
	return amm.QuoteExactIn(poolId, amount, zeroForOne, now).IsZero()
}

// sellSharesForCollateral swaps just part of the offered shares and merges
// the resulting pair. Use only this trade's amounts, never the order escrow.
func sellSharesForCollateral(cur realm, marketId string, sellYes bool, amount *uint256.Uint,
	to address) *uint256.Uint {
	feeId := FeeIdOf(marketId)
	poolId := pamm.EnsurePool(cross(cur), marketId, feeId)
	inId := tokenId(marketId, sellYes)
	outId := tokenId(marketId, !sellYes)
	zeroForOne := inId < outId
	r0, r1 := amm.Reserves(poolId)
	now := nowUnix()
	if r0.IsZero() || r1.IsZero() || amm.CurrentFeeBps(poolId, now) >= math.BPS {
		errors.Fail(errors.Liquidity, "insufficient liquidity for a sale")
	}

	// The swap output never falls as the swap grows, and the unswapped rest
	// falls by one per share. So the merged pairs, min(output, rest), never
	// fall before the output covers the rest and always fall after it. The
	// best swap is the first one whose output covers the rest, or the one
	// just below it.
	lo, hi := zero(), amount.Clone()
	for math.Sub(hi, lo).Gt(uint256.One()) {
		mid := math.Add(lo, new(uint256.Uint).Rsh(math.Sub(hi, lo), 1))
		if amm.QuoteExactIn(poolId, mid, zeroForOne, now).Lt(math.Sub(amount, mid)) {
			lo = mid
		} else {
			hi = mid
		}
	}
	swapIn, pairs := hi, math.Sub(amount, hi)
	if below := amm.QuoteExactIn(poolId, lo, zeroForOne, now); below.Gte(pairs) {
		swapIn, pairs = lo, below
	}
	if pairs.IsZero() {
		// Leave unswappable dust with the seller. The caller checks the
		// combined book and AMM proceeds against the minimum output.
		return zero()
	}
	seller := callerAddr()
	swapOut := amm.SwapExactIn(cross(cur), seller, poolId, swapIn, pairs, zeroForOne, thisAddr())
	// Pull only as many additional shares as can be paired, leaving any
	// excess on the seller's account. Return excess swap output as well.
	shares.Move(cross(cur), seller, thisAddr(), inId, pairs)
	_, collateral := pamm.Merge(cross(cur), marketId, pairs, to)
	if swapOut.Gt(pairs) {
		shares.Move(cross(cur), thisAddr(), seller, outId, math.Sub(swapOut, pairs))
	}
	return collateral
}

// pammAddr returns the address of the collateral market realm.
func pammAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/pamm")
}

// fundPamm moves collateral into the market realm so that it can mint against it.
func fundPamm(cur realm, amount *uint256.Uint) {
	if amount.IsZero() {
		return
	}
	n := math.ToInt64(amount)
	if selfCoin() < n {
		errors.Fail(errors.Transfer, "order layer balance below the order size")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), pammAddr(),
		chain.NewCoins(chain.NewCoin(Denom, n)))
	pamm.Credit(cross(cur), amount)
}

// swapWithCollateral buys shares with collateral by splitting inside the market
// realm and swapping the opposite leg, which is the AMM route of a buy. It
// spends collateral this realm holds, so only a paid entry point may call it.
func swapWithCollateral(cur realm, marketId string, buyYes bool, collateral *uint256.Uint,
	to address) *uint256.Uint {
	before := zero()
	id := pamm.GetMarket(marketId).NoId
	if buyYes {
		id = marketId
	}
	before = shares.BalanceOf(to, id)
	fundPamm(cur, collateral)
	if buyYes {
		pamm.BuyYes(cross(cur), marketId, math.ToInt64(collateral), 0, 0, FeeIdOf(marketId), to, 0)
	} else {
		pamm.BuyNo(cross(cur), marketId, math.ToInt64(collateral), 0, 0, FeeIdOf(marketId), to, 0)
	}
	after := shares.BalanceOf(to, id)
	if after.Lte(before) {
		return zero()
	}
	return math.Sub(after, before)
}
