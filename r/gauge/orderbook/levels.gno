package orderbook

import (
	"gno.land/p/onbloc/uint256/v0"
)

// MaxSweepLevels is the most price levels that one sweep walks. SweepAsks and
// SweepBids take the best active levels of a side in price order and stop after
// this many, so the cost of a sweep does not grow with the depth of the book.
// The part of an order that those levels cannot fill stays with the caller:
// SweepAsks refunds the collateral and SweepBids takes only the shares it
// sells. The router routes that rest through its other venues, and a later
// sweep starts from the levels that are the best at that time.
const MaxSweepLevels = 16

// eachLevel calls visit with the active levels of one market side in book
// order, starting after the price cursor, where a cursor of 0 starts at the best
// price. It reads at most maxEntries entries of the level index and stops as
// soon as visit returns true. Both limits apply inside the tree iteration, so a
// read costs at most maxEntries levels however deep the book is. The index
// holds exactly the levels with depth (markLevel), so every level it visits is
// live.
func eachLevel(marketId string, isYes bool, isAsk bool, cursor int64, maxEntries int,
	visit func(level Level) bool) {
	if maxEntries < 1 {
		return
	}
	prefix := levelPrefix(marketId, isYes)
	read := 0
	step := func(key string, value any) bool {
		read++
		priceBps := parsePrice(key[len(prefix):])
		var depth *uint256.Uint
		if isAsk {
			depth = AskDepth(marketId, isYes, priceBps)
		} else {
			depth = BidDepth(marketId, isYes, priceBps)
		}
		return visit(Level{PriceBps: priceBps, Depth: depth}) || read >= maxEntries
	}
	if isAsk {
		start := prefix
		if cursor > 0 {
			if cursor >= Bps-1 {
				return
			}
			start = prefix + priceKey(cursor+1)
		}
		askLevels.Iterate(start, prefix+"\xff", step)
		return
	}
	end := prefix + "\xff"
	if cursor > 0 && cursor < Bps {
		// A reverse iteration includes its end key, so the read ends one
		// price below the cursor. Below a cursor of 1 the end is "0000",
		// which no level has.
		end = prefix + priceKey(cursor-1)
	}
	bidLevels.ReverseIterate(prefix, end, step)
}

// SweepAskLevels returns the ask levels that SweepAsks walks with the same
// ceiling in the current state: the active levels of one market side from the
// cheapest price up to maxPriceBps inclusive, at most MaxSweepLevels of them,
// cheapest first. A ceiling outside 1 to 9999 skips the book, so it returns no
// level. A quote that walks these levels with the arithmetic of the sweep
// returns what the sweep would fill.
func SweepAskLevels(marketId string, isYes bool, maxPriceBps int64) []Level {
	out := []Level{}
	if maxPriceBps <= 0 || maxPriceBps >= Bps {
		return out
	}
	eachLevel(marketId, isYes, true, 0, MaxSweepLevels, func(level Level) bool {
		if level.PriceBps > maxPriceBps {
			return true
		}
		out = append(out, level)
		return false
	})
	return out
}

// SweepBidLevels returns the bid levels that SweepBids walks with the same floor
// in the current state: the active levels of one market side from the highest
// price down to minPriceBps inclusive, at most MaxSweepLevels of them, highest
// first. A floor outside 1 to 9999 skips the book, so it returns no level.
func SweepBidLevels(marketId string, isYes bool, minPriceBps int64) []Level {
	out := []Level{}
	if minPriceBps <= 0 || minPriceBps >= Bps {
		return out
	}
	eachLevel(marketId, isYes, false, 0, MaxSweepLevels, func(level Level) bool {
		if level.PriceBps < minPriceBps {
			return true
		}
		out = append(out, level)
		return false
	})
	return out
}
