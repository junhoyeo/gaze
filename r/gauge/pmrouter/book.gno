package pmrouter

import (
	"encoding/binary"
	"encoding/hex"
	"math/bits"
	"strconv"
	"strings"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
)

// Bounds of the live order index and of the walks that read it.
const (
	// DefaultViewOrders is the page size of a view called with zero or less.
	DefaultViewOrders = 50
	// MaxViewOrders is the largest page size of a view.
	MaxViewOrders = 100
	// MaxViewScan is the number of index entries one page visits at most,
	// counting the expired orders it skips.
	MaxViewScan = 400
)

// The live index keeps one tree per side and direction of a market. It lists
// the orders that are neither filled nor cancelled, keyed by price and then by
// position in the market, so a walk from the start meets them in the order a
// taker fills them. An expired order stays listed until its maker cancels it.
func bookKey(marketId string, isYes, isBuy bool) string {
	side := "/no"
	if isYes {
		side = "/yes"
	}
	if isBuy {
		return marketId + side + "/buy"
	}
	return marketId + side + "/sell"
}

func bookOf(marketId string, isYes, isBuy bool) *avl.Tree {
	v := books.Get(bookKey(marketId, isYes, isBuy))
	if v == nil {
		return nil
	}
	return v.(*avl.Tree)
}

// padIndex writes a non-negative integer with 19 digits, enough for any int64,
// so that keys sort in numeric order.
func padIndex(i int) string {
	s := strconv.Itoa(i)
	return strings.Repeat("0", 19-len(s)) + s
}

// priceKey places an order in its book: by exact price, collateral per share,
// best price first, then by position in the market.
//
// The price part is floor(collateral * 2^128 / shares) in 48 hex digits.
// Amounts enter as int64, so both are below 2^63, two different prices differ
// by more than 2^-126, and their scaled floors differ by more than four. Equal
// price parts therefore mean equal prices. A buy order inverts the bits so that
// the highest bid comes first.
func priceKey(o *Order) string {
	shares := o.Shares.Uint64()
	collateral := o.Collateral.Uint64()
	q2, r := collateral/shares, collateral%shares
	q1, r := bits.Div64(r, 0, shares)
	q0, _ := bits.Div64(r, 0, shares)
	if o.IsBuy {
		q2, q1, q0 = ^q2, ^q1, ^q0
	}
	var buf [32]byte
	binary.BigEndian.PutUint64(buf[0:8], q2)
	binary.BigEndian.PutUint64(buf[8:16], q1)
	binary.BigEndian.PutUint64(buf[16:24], q0)
	binary.BigEndian.PutUint64(buf[24:32], uint64(o.Index))
	return hex.EncodeToString(buf[:24]) + "/" + hex.EncodeToString(buf[24:])
}

// list adds a new order to the live index of its side and direction.
func list(o *Order) {
	b := bookOf(o.MarketId, o.IsYes, o.IsBuy)
	if b == nil {
		b = avl.NewTree()
		books.Set(bookKey(o.MarketId, o.IsYes, o.IsBuy), b)
	}
	b.Set(priceKey(o), o)
}

// unlist removes an order from the live index. Every order was listed when it
// was placed, and an order that is no longer listed stays unchanged.
func unlist(o *Order) {
	bookOf(o.MarketId, o.IsYes, o.IsBuy).Remove(priceKey(o))
}

// after returns the first key a walk that continues after cursor may visit.
func after(cursor string) string {
	if cursor == "" {
		return ""
	}
	return cursor + "\x00"
}

// GetListedOrderCount returns the number of orders of one side and direction
// of a market in the live index, expired orders that are not removed yet
// included.
func GetListedOrderCount(marketId string, isYes, isBuy bool) int {
	b := bookOf(marketId, isYes, isBuy)
	if b == nil {
		return 0
	}
	return b.Size()
}

func viewLimit(limit int) int {
	if limit <= 0 {
		return DefaultViewOrders
	}
	if limit > MaxViewOrders {
		return MaxViewOrders
	}
	return limit
}

// liveOrders returns up to limit unexpired orders of a book after the cursor,
// in book order, and the cursor of the next page. It visits at most MaxViewScan
// entries. The next cursor is empty when the walk reached the end of the book.
func liveOrders(marketId string, isYes, isBuy bool, cursor string, limit int) ([]*Order, string) {
	out := []*Order{}
	b := bookOf(marketId, isYes, isBuy)
	if b == nil {
		return out, ""
	}
	now := nowUnix()
	visited := 0
	last, next := "", ""
	b.Iterate(after(cursor), "", func(key string, value any) bool {
		if len(out) >= limit || visited >= MaxViewScan {
			next = last
			return true
		}
		visited++
		last = key
		if o := value.(*Order); now <= o.Deadline {
			out = append(out, o)
		}
		return false
	})
	return out, next
}

// GetActiveOrders returns up to limit orders of one side and direction of a
// market that can be filled now, best price first and in placement order at
// equal prices. GetActiveOrdersPage continues the list.
func GetActiveOrders(marketId string, isYes, isBuy bool, limit int) []Order {
	page, _ := GetActiveOrdersPage(marketId, isYes, isBuy, "", limit)
	return page
}

// GetActiveOrdersPage returns the orders that follow cursor in the order of
// GetActiveOrders, and the cursor of the next page. An empty cursor starts at
// the best price. A limit of zero or less returns DefaultViewOrders orders,
// and a limit above MaxViewOrders returns MaxViewOrders orders.
//
// One page visits at most MaxViewScan entries and skips expired orders that
// are still listed, so a page can be short, or empty, while the next cursor
// is not. Only an empty next cursor means that the book has no more orders.
// The book can change between calls; a page continues after the key of the
// cursor, so it never repeats an order that the previous page returned.
func GetActiveOrdersPage(marketId string, isYes, isBuy bool, cursor string, limit int) ([]Order, string) {
	orders, next := liveOrders(marketId, isYes, isBuy, cursor, viewLimit(limit))
	out := make([]Order, 0, len(orders))
	for _, o := range orders {
		out = append(out, copyOrder(o))
	}
	return out, next
}

// maxPriceBps is the largest int64. A view shows a higher price as this value.
const maxPriceBps = 1<<63 - 1

// priceBpsOf returns the price of an order in basis points of collateral per
// share, rounded down, and at most maxPriceBps.
func priceBpsOf(o *Order) int64 {
	shares := o.Shares.Uint64()
	hi, lo := bits.Mul64(o.Collateral.Uint64(), uint64(math.BPS))
	if hi >= shares {
		return maxPriceBps
	}
	bps, _ := bits.Div64(hi, lo, shares)
	if bps > maxPriceBps {
		return maxPriceBps
	}
	return int64(bps)
}

// GetOrderbook returns the aggregated bid and ask levels of one side of a
// market. Bids are the buy orders, priced high to low, and asks are the sell
// orders, priced low to high. Each list aggregates the best depth unexpired
// orders of its direction, DefaultViewOrders for a depth of zero or less and
// at most MaxViewOrders, so the last level can hold only part of the orders
// at its price. GetActiveOrdersPage lists the rest of a book.
func GetOrderbook(marketId string, isYes bool, depth int) ([]Level, []Level) {
	depth = viewLimit(depth)
	return levelsOf(marketId, isYes, true, depth), levelsOf(marketId, isYes, false, depth)
}

// levelsOf groups the best orders of a book by their price in basis points.
// The book is sorted by exact price, so orders of one level are adjacent.
func levelsOf(marketId string, isYes, isBuy bool, depth int) []Level {
	orders, _ := liveOrders(marketId, isYes, isBuy, "", depth)
	levels := []Level{}
	for _, o := range orders {
		price := priceBpsOf(o)
		n := len(levels)
		if n == 0 || levels[n-1].PriceBps != price {
			levels = append(levels, Level{PriceBps: price, Shares: zero(), Collateral: zero()})
			n++
		}
		if isBuy {
			levels[n-1].Collateral = math.Add(levels[n-1].Collateral, o.EscrowCollateral)
		} else {
			levels[n-1].Shares = math.Add(levels[n-1].Shares, o.EscrowShares)
		}
		levels[n-1].Count++
	}
	return levels
}
