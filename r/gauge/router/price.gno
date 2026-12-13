// Price source of the vault.
//
// Every use of the YES price p in the vault reads it from the pool's
// accumulator of the YES probability over a window, never from the reserves at
// the moment of the call: the vault fill, mergeByMint, the rebalance, the
// settlement merge and the budget split (VAULT-SPEC D7). A caller can move the
// reserves inside one transaction and restore them before it ends, so a price
// read from the reserves at call time is a price the caller chose. The
// accumulator adds the YES probability, a value in [0, 1], times the seconds it
// held, so a distortion that lasts d seconds moves the average over a window of
// L seconds by at most d / L, however far it moves the pool.
//
// A window [t_a, t_b] qualifies when t_a is a recorded checkpoint and
// MinTwapInterval <= t_b - t_a <= 2 * MinTwapInterval. Before the close t_b is
// the block time; at settlement it is the market's close time. p is
// (C(t_b) - C(t_a)) / (t_b - t_a), where C is the pool's YES accumulator,
// converted to basis points and clamped to [1, 9999]. When several checkpoints
// qualify, the newest one gives the window, which is the shortest window of at
// least MinTwapInterval seconds.
//
// The window lags a real move of the pool, so vault fills and mergeByMint sell
// a side at the higher of its p and its block-open probability, plus the
// spread. The block-open probability is the pool's probability before the
// first update of the current block (amm.BlockOpenYesBps), the price at the end
// of the previous block, and no trade in the block changes it. The quote views
// floor at the pool's probability now instead: a query runs at the height of
// the last committed block, and the buy it describes runs in a later block,
// which opens at that probability when no other trade lands first. The
// rebalance merges at p, and only while p is within RebalanceToleranceBps of
// the block-open probability. The settlement merge and the budget split use p
// alone.
package router

import (
	"gno.land/p/gauge/errors"
	"strconv"

	poolmath "gno.land/p/gauge/amm"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
)

// checkpoint is one observation of a market's pool: the block time and the YES
// accumulator at that time. It holds no price.
type checkpoint struct {
	Time       int64
	Cumulative *uint256.Uint
}

// checkpointLog holds the recent checkpoints of a market, oldest first.
type checkpointLog struct {
	list []checkpoint
}

func getCheckpoints(marketId string) *checkpointLog {
	v := checkpoints.Get(marketId)
	if v == nil {
		errors.Fail(errors.State, "market is not bootstrapped")
	}
	return v.(*checkpointLog)
}

// recordCheckpoint records the YES accumulator of a market's pool at the block
// time. The router calls it at bootstrap and on every call that acts on the
// market, and UpdateTwap lets anyone add one. It records at most one checkpoint
// per block, none after the close, where settlement needs none, and none while
// the pool holds no liquidity, because the accumulator does not advance then.
//
// The log stays at most four checkpoints long. A new checkpoint replaces the
// newest one when the checkpoint before that lies within MinTwapInterval of
// the new one, and checkpoints older than 2 * MinTwapInterval are dropped.
// Replacing keeps consecutive checkpoints at most MinTwapInterval apart when
// the market has a checkpoint at least every MinTwapInterval seconds, so from
// MinTwapInterval after the first checkpoint on, every window end t_b has a
// checkpoint in [t_b - 2 * MinTwapInterval, t_b - MinTwapInterval]. Two
// checkpoints that are two places apart in the log are always more than
// MinTwapInterval apart, which bounds the log.
func recordCheckpoint(marketId string) {
	log := getCheckpoints(marketId)
	now := nowUnix()
	n := len(log.list)
	if n > 0 && log.list[n-1].Time == now {
		return
	}
	if !pamm.TradingOpen(marketId) {
		return
	}
	poolId, _ := poolFor(marketId)
	r0, r1 := amm.Reserves(poolId)
	if r0.IsZero() || r1.IsZero() {
		return
	}
	list := log.list
	if n >= 2 && now-list[n-2].Time <= MinTwapInterval {
		list = list[:n-1]
	}
	kept := make([]checkpoint, 0, len(list)+1)
	for _, c := range list {
		if now-c.Time <= 2*MinTwapInterval {
			kept = append(kept, c)
		}
	}
	log.list = append(kept, checkpoint{Time: now, Cumulative: amm.CumulativeAt(poolId)})
}

// windowPrice returns p over the newest qualifying window that ends at end,
// where cumulative is the pool's YES accumulator at end. ok is false when no
// checkpoint lies in [end - 2 * MinTwapInterval, end - MinTwapInterval].
func windowPrice(marketId string, end int64, cumulative *uint256.Uint) (int64, bool) {
	log := getCheckpoints(marketId)
	for i := len(log.list) - 1; i >= 0; i-- {
		c := log.list[i]
		age := end - c.Time
		if age < MinTwapInterval {
			continue
		}
		if age > 2*MinTwapInterval {
			break
		}
		return ClampPrice(poolmath.TwapBetween(c.Cumulative, cumulative, c.Time, end)), true
	}
	return 0, false
}

// openPrice returns p for a use before the close, over a window that ends at
// the block time.
func openPrice(marketId string) (int64, bool) {
	poolId, _ := poolFor(marketId)
	return windowPrice(marketId, nowUnix(), amm.CumulativeAt(poolId))
}

// closePrice returns p for settlement, over a window that ends at the market's
// close time. The pool keeps its accumulator at the close even when liquidity
// moves after it, so trades and checkpoints after the close change nothing.
func closePrice(marketId string) (int64, bool) {
	poolId, _ := poolFor(marketId)
	return windowPrice(marketId, pamm.GetMarket(marketId).Close, amm.CumulativeAtClose(poolId))
}

// requireOpenPrice returns p before the close, or aborts when no window
// qualifies.
func requireOpenPrice(marketId string) int64 {
	p, ok := openPrice(marketId)
	if !ok {
		errors.Fail(errors.State, "no price: the market has no checkpoint from "+
			strconv.FormatInt(MinTwapInterval, 10)+" to "+strconv.FormatInt(2*MinTwapInterval, 10)+
			" seconds ago")
	}
	return p
}

// RebalanceToleranceBps is how far the window price p may be from the pool's
// block-open YES probability for RebalanceBootstrapVault to merge.
const RebalanceToleranceBps int64 = 200

// requireRebalancePrice returns p for RebalanceBootstrapVault. It aborts when no
// window qualifies, and when p and the block-open YES probability differ by more
// than RebalanceToleranceBps: after a real move p lags for up to
// 2 * MinTwapInterval, and a merge at the lagging p would move collateral
// between the two sides for free, so from the block after the move the
// rebalance waits until p catches up. No caller can change either price within
// its transaction. A move earlier in the same block does not change the
// block-open probability, so the guard does not see it (docs/DESIGN.md, Known
// limits).
func requireRebalancePrice(marketId string) int64 {
	p := requireOpenPrice(marketId)
	open := blockOpenYesBps(marketId)
	if p-open > RebalanceToleranceBps || open-p > RebalanceToleranceBps {
		errors.Fail(errors.State, "price window lags the pool: p "+strconv.FormatInt(p, 10)+
			" is more than "+strconv.FormatInt(RebalanceToleranceBps, 10)+
			" basis points from the block-open price "+strconv.FormatInt(open, 10))
	}
	return p
}

// salePrice returns the price, before the spread, at which the vault sells one
// side given the YES price p and the YES probability open that floors it: the
// higher of the side's p and the side's open. Fills and mergeByMint floor at the
// block-open probability (blockOpenYesBps), so a window that lags a real move in
// an earlier block cannot make the vault sell below the pool's price at the
// start of the block. No caller can change that price within its transaction:
// one who pushes the spot back to p before a fill still pays it, and a depositor
// who raises the spot does not raise the price for the buyers after it in the
// block. A floor at the spot of the moment allowed both. The quote views floor
// at nextBlockOpenYesBps. The NO side's prices are 10000 minus the YES prices.
func salePrice(isYes bool, p, open int64) int64 {
	if !isYes {
		p, open = math.BPS-p, math.BPS-open
	}
	if open > p {
		return open
	}
	return p
}

// blockOpenYesBps returns the YES probability of a market's pool before the
// first update of the current block (amm.BlockOpenYesBps), the price at the end
// of the previous block.
func blockOpenYesBps(marketId string) int64 {
	poolId, _ := poolFor(marketId)
	return amm.BlockOpenYesBps(poolId)
}

// nextBlockOpenYesBps returns the YES probability that the next block opens at
// when no other trade lands before it: the pool's probability at its current
// reserves, which the pool records at the first update of the next block. A
// query runs at the height of the last committed block and the buy it describes
// runs in a later block, so the quote views floor the vault's price at it.
func nextBlockOpenYesBps(marketId string) int64 {
	poolId, yesIs0 := poolFor(marketId)
	return yesSpotPrice(poolId, yesIs0)
}

// TwapPriceBps returns the YES price p of a market in basis points, in
// [1, 9999], or 0 when no window qualifies. While the market trades the window
// ends at the block time. After the close it ends at the close, so this is the
// price that settlement uses; with 0 there, settlement skips its merge and
// splits the budget at 5000.
func TwapPriceBps(marketId string) int64 {
	requireBootstrapped(marketId)
	var p int64
	var ok bool
	if pamm.TradingOpen(marketId) {
		p, ok = openPrice(marketId)
	} else {
		p, ok = closePrice(marketId)
	}
	if !ok {
		return 0
	}
	return p
}

// UpdateTwap records a checkpoint of the market's pool accumulator, as every
// router call that acts on the market does, and returns TwapPriceBps. Anyone
// may call it. A market that gets a checkpoint at least every MinTwapInterval
// seconds always has a price; after a longer gap it has one again
// MinTwapInterval seconds after the next checkpoint.
func UpdateTwap(cur realm, marketId string) int64 {
	requireBootstrapped(marketId)
	recordCheckpoint(marketId)
	return TwapPriceBps(marketId)
}
