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

// Register enables orders on a market and records the fee tier of its pool.
func Register(cur realm, marketId, feeId string) {
	GetMarketOrPanic(marketId)
	if feeId == "" {
		feeId = "30"
	}
	feeIds.Set(marketId, feeId)
	chain.Emit("MarketRegistered", "marketId", marketId, "feeId", feeId)
}

// GetMarketOrPanic reports a market that cannot be served.
func GetMarketOrPanic(marketId string) *pamm.Market {
	return pamm.GetMarket(marketId)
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
func MakeOrder(cur realm, marketId string, isYes, isBuy bool, sharesIn, collateralIn *uint256.Uint,
	deadline int64, partialFill bool, to address) string {
	owner := callerAddr()
	if to == (address("")) {
		to = owner
	}
	if !IsRegistered(marketId) {
		errors.Fail(errors.Unauthorized, "market is not registered for orders")
	}
	requireOpen(marketId)
	if sharesIn.IsZero() || collateralIn.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}
	m := pamm.GetMarket(marketId)
	if deadline <= nowUnix() {
		errors.Fail(errors.Timing, "deadline passed")
	}
	if deadline > m.Close {
		deadline = m.Close
	}

	hash := orderHash(to, marketId, isYes, isBuy, sharesIn, collateralIn, deadline, partialFill,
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
		Shares:           sharesIn.Clone(),
		Collateral:       collateralIn.Clone(),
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

	if isBuy {
		// The message must carry the collateral of a buy order.
		if selfCoin() < math.ToInt64(collateralIn) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
		}
		if !trustedCaller() && originSendOf(Denom).Lt(collateralIn) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
		}
		order.EscrowCollateral = collateralIn.Clone()
	} else {
		shares.Move(cross(cur), owner, thisAddr(), tokenId(marketId, isYes), sharesIn)
		order.EscrowShares = sharesIn.Clone()
	}

	orders.Set(hash, order)
	indexOrder(marketId, hash, to)
	chain.Emit("OrderPlaced", "orderHash", hash, "marketId", marketId, "owner", to.String(),
		"isYes", boolString(isYes), "isBuy", boolString(isBuy), "shares", sharesIn.String(),
		"collateral", collateralIn.String(), "deadline", math.FormatI64(deadline),
		"partialFill", boolString(partialFill))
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
func FillOrder(cur realm, orderHash string, sharesToFill *uint256.Uint,
	to address) (*uint256.Uint, *uint256.Uint) {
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
		movedCollateral = math.MulDivUp(fill, order.Collateral, order.Shares)
		if fill.Eq(remainingShares) {
			movedCollateral = order.Collateral.Clone()
			if !order.PartialFill && movedCollateral.Lt(order.Collateral) {
				movedCollateral = order.Collateral.Clone()
			}
		}
		if selfCoin() < math.ToInt64(movedCollateral) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
		}
		if !trustedCaller() && originSendOf(Denom).Lt(movedCollateral) {
			errors.Fail(errors.Transfer, "collateral was not sent with the call")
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
	return movedShares, movedCollateral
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
	return amm.SwapExactIn(cross(cur), callerAddr(), poolId, amount, minOut, zeroForOne, to,
		nowUnix(), runtime.ChainHeight())
}

// FillOrdersThenSwap fills the orders of one side of a market first and swaps the
// remainder through the AMM.
//
// When isBuy is true the caller buys shares: the sell orders of the book are
// filled from the cheapest price and the rest is bought from the AMM with the
// remaining collateral. When isBuy is false the caller sells shares: the buy
// orders are filled from the highest price and the rest is sold to the AMM.
func FillOrdersThenSwap(cur realm, marketId string, isYes, isBuy bool, amount, limit, minOut *uint256.Uint,
	to address, deadline int64) (*uint256.Uint, *uint256.Uint) {
	if to == (address("")) {
		to = callerAddr()
	}
	if deadline != 0 && nowUnix() > deadline {
		errors.Fail(errors.Timing, "deadline passed")
	}
	requireOpen(marketId)
	if amount.IsZero() {
		errors.Fail(errors.Validation, "amount is zero")
	}

	filledShares := zero()
	filledCollateral := zero()
	remaining := amount.Clone()
	maxOrders := 50
	if !limit.IsZero() {
		maxOrders = int(math.ToInt64(limit))
	}

	// The book view is aggregated by price, so the fills walk the live orders of
	// the opposite side and let the book price each one.
	for _, hash := range GetMarketOrderHashes(marketId, 0, GetMarketOrderCount(marketId)) {
		if maxOrders <= 0 || remaining.IsZero() {
			break
		}
		o := getOrder(hash)
		if !o.Active || o.IsYes != isYes || o.IsBuy == isBuy || nowUnix() > o.Deadline {
			continue
		}
		if isBuy {
			// Buying shares from a sell order costs collateral per share.
			unitPrice := math.MulDivUp(uint256.One(), o.Collateral, o.Shares)
			affordable := math.Div(remaining, unitPrice)
			if affordable.IsZero() {
				break
			}
			q := math.Min(math.Sub(o.Shares, o.SharesFilled), affordable)
			if q.IsZero() {
				continue
			}
			movedShares, movedCollateral := FillOrder(cross(cur), hash, q, to)
			filledShares = math.Add(filledShares, movedShares)
			filledCollateral = math.Add(filledCollateral, movedCollateral)
			remaining = math.Sub(remaining, movedCollateral)
			maxOrders--
			continue
		}
		// Selling shares into a buy order yields collateral per share.
		q := math.Min(math.Sub(o.Shares, o.SharesFilled), remaining)
		if q.IsZero() {
			continue
		}
		movedShares, movedCollateral := FillOrder(cross(cur), hash, q, to)
		filledShares = math.Add(filledShares, movedShares)
		filledCollateral = math.Add(filledCollateral, movedCollateral)
		remaining = math.Sub(remaining, movedShares)
		maxOrders--
	}

	swapped := zero()
	if isBuy {
		// The remainder is collateral that the AMM turns into shares.
		if !remaining.IsZero() {
			swapped = SwapWithCollateral(cur, marketId, isYes, remaining, to)
		}
	} else if !remaining.IsZero() {
		// The remainder is a share position that the AMM sells.
		swapped = SwapShares(cur, marketId, isYes, remaining, uint256.Zero(), to)
	}

	if isBuy {
		// A buy yields shares from the book and from the swap.
		total := math.Add(filledShares, swapped)
		if !minOut.IsZero() && total.Lt(minOut) {
			errors.Fail(errors.Slippage, "insufficient output")
		}
		return total, filledShares
	}
	// A sale yields collateral from the book and from the swap.
	total := math.Add(filledCollateral, swapped)
	if !minOut.IsZero() && total.Lt(minOut) {
		errors.Fail(errors.Slippage, "insufficient output")
	}
	return total, filledShares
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

// SwapWithCollateral buys shares with collateral by splitting inside the market
// realm and swapping the opposite leg, which is the AMM route of a buy.
func SwapWithCollateral(cur realm, marketId string, buyYes bool, collateral *uint256.Uint,
	to address) *uint256.Uint {
	before := zero()
	id := pamm.GetMarket(marketId).NoId
	if buyYes {
		id = marketId
	}
	before = shares.BalanceOf(to, id)
	fundPamm(cur, collateral)
	if buyYes {
		pamm.BuyYes(cross(cur), marketId, collateral, uint256.Zero(), uint256.Zero(),
			FeeIdOf(marketId), to, 0)
	} else {
		pamm.BuyNo(cross(cur), marketId, collateral, uint256.Zero(), uint256.Zero(),
			FeeIdOf(marketId), to, 0)
	}
	after := shares.BalanceOf(to, id)
	if after.Lte(before) {
		return zero()
	}
	return math.Sub(after, before)
}
