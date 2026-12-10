// Quotes and portfolio views for the market making router.
//
// PMHookQuoter.sol is a read only contract that answers what a trade would do
// and what a position holds. This file provides the same answers from the
// router realm, which owns the vault state that the quotes depend on.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). See docs/PORTING.md for the adaptation.
package router

import (
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/orderbook"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// BuyQuote is the quote of a buy order.
type BuyQuote struct {
	Shares       *uint256.Uint // total shares the order would receive
	VaultShares  *uint256.Uint // shares that come from the vault
	VaultUsed    *uint256.Uint // collateral the vault would take
	AmmShares    *uint256.Uint // shares that come from the AMM
	MintShares   *uint256.Uint // shares the mint path would deliver
	UsesVault    bool
	UsesAmm      bool
	UsesMint     bool
	Remaining    *uint256.Uint // collateral that no venue can serve
	Source       string
}

// QuoteBootstrapBuy quotes a buy across the vault, the AMM, and the mint path,
// mirroring the order in which Buy executes them.
func QuoteBootstrapBuy(marketId string, buyYes bool, collateral *uint256.Uint) BuyQuote {
	requireBootstrapped(marketId)
	quote := BuyQuote{
		Shares:      zero(),
		VaultShares: zero(),
		VaultUsed:   zero(),
		AmmShares:   zero(),
		MintShares:  zero(),
		Remaining:   zero(),
		Source:      "",
	}

	// The vault quotes the bought side at the time weighted price plus spread.
	v := getVault(marketId)
	available := v.NoShares
	if buyYes {
		available = v.YesShares
	}
	remaining := collateral.Clone()
	if !available.IsZero() {
		priceBps := buyPrice(TwapPriceBps(marketId))
		if !buyYes {
			priceBps = math.BPS - priceBps
		}
		wanted := sharesForCollateral(collateral, priceBps)
		filled := math.Min(wanted, available)
		used := collateralForShares(filled, priceBps)
		if used.Gt(collateral) {
			used = collateral.Clone()
		}
		if !filled.IsZero() {
			quote.VaultShares = filled
			quote.VaultUsed = used
			quote.Shares = math.Add(quote.Shares, filled)
			quote.UsesVault = true
			remaining = math.Sub(collateral, used)
		}
	}

	// The AMM leg splits the remaining collateral and swaps the opposite side.
	if !remaining.IsZero() {
		poolId, yesIsId0 := poolFor(marketId)
		r0, r1 := amm.Reserves(poolId)
		if !r0.IsZero() && !r1.IsZero() {
			zeroForOne := yesIsId0
			if !buyYes {
				zeroForOne = !yesIsId0
			}
			limit := amm.MaxPriceImpactBps(poolId)
			impact := amm.PriceImpactOf(poolId, remaining, zeroForOne, nowUnix())
			if limit == 0 || impact <= limit {
				out := quoteAmmBuy(marketId, poolId, remaining, buyYes, zeroForOne)
				if !out.IsZero() {
					quote.AmmShares = out
					quote.Shares = math.Add(quote.Shares, out)
					quote.UsesAmm = true
					remaining = zero()
				}
			}
		}
	}

	// The mint path serves what is left when its gate is open.
	if !remaining.IsZero() {
		if shouldUseVaultMint(marketId, buyYes) {
			quote.MintShares = remaining.Clone()
			quote.Shares = math.Add(quote.Shares, remaining)
			quote.UsesMint = true
			remaining = zero()
		} else {
			quote.Remaining = remaining.Clone()
		}
	}

	switch {
	case quote.UsesVault && (quote.UsesAmm || quote.UsesMint):
		quote.Source = "mult"
	case quote.UsesVault:
		quote.Source = "otc"
	case quote.UsesAmm:
		quote.Source = "amm"
	case quote.UsesMint:
		quote.Source = "mint"
	default:
		quote.Source = "none"
	}
	return quote
}

// SellQuote is the quote of a sell order.
type SellQuote struct {
	Collateral     *uint256.Uint
	BookCollateral *uint256.Uint
	AmmCollateral  *uint256.Uint
	SharesSwapped  *uint256.Uint
	UsesBook       bool
	UsesAmm        bool
	Source         string
}

// QuoteSellWithBootstrap quotes a sell across the order book, the AMM, and the
// merge solver.
func QuoteSellWithBootstrap(marketId string, sellYes bool, sharesIn *uint256.Uint) SellQuote {
	requireBootstrapped(marketId)
	quote := SellQuote{
		Collateral:     zero(),
		BookCollateral: zero(),
		AmmCollateral:  zero(),
		SharesSwapped:  zero(),
		Source:         "none",
	}
	ammOut := QuoteSell(marketId, sellYes, sharesIn)
	quote.AmmCollateral = ammOut
	quote.Collateral = ammOut
	if !ammOut.IsZero() {
		quote.UsesAmm = true
		quote.Source = "amm"
	}
	return quote
}

// QuoteBuyWithSweep quotes a buy that walks the order book first.
func QuoteBuyWithSweep(marketId string, buyYes bool, collateral *uint256.Uint,
	maxPriceBps int64) (*uint256.Uint, *uint256.Uint) {
	book := orderbook.GetOrderbook(marketId, buyYes)
	remaining := collateral.Clone()
	sharesOut := zero()
	for _, level := range book.Asks {
		if remaining.IsZero() {
			break
		}
		if maxPriceBps > 0 && level.PriceBps > maxPriceBps {
			break
		}
		cost := math.MulDivUp(level.Depth, math.I64(level.PriceBps), math.I64(math.BPS))
		if remaining.Gte(cost) {
			sharesOut = math.Add(sharesOut, level.Depth)
			remaining = math.Sub(remaining, cost)
			continue
		}
		buy := math.MulDiv(remaining, math.I64(math.BPS), math.I64(level.PriceBps))
		if buy.IsZero() {
			break
		}
		sharesOut = math.Add(sharesOut, buy)
		remaining = zero()
	}
	return sharesOut, remaining
}

// QuoteSellWithSweep quotes a sell that walks the order book first.
func QuoteSellWithSweep(marketId string, sellYes bool, sharesIn *uint256.Uint,
	minPriceBps int64) (*uint256.Uint, *uint256.Uint) {
	book := orderbook.GetOrderbook(marketId, sellYes)
	remaining := sharesIn.Clone()
	collateralOut := zero()
	for _, level := range book.Bids {
		if remaining.IsZero() {
			break
		}
		if minPriceBps > 0 && level.PriceBps < minPriceBps {
			break
		}
		capacity := math.MulDiv(level.Depth, math.I64(math.BPS), math.I64(level.PriceBps))
		if remaining.Gte(capacity) {
			collateralOut = math.Add(collateralOut, level.Depth)
			remaining = math.Sub(remaining, capacity)
			continue
		}
		paid := math.MulDivUp(remaining, math.I64(level.PriceBps), math.I64(math.BPS))
		if paid.Gt(level.Depth) {
			paid = level.Depth.Clone()
		}
		collateralOut = math.Add(collateralOut, paid)
		remaining = zero()
	}
	return collateralOut, remaining
}

// MarketSummary is the state of a market across every venue.
type MarketSummary struct {
	MarketId      string
	Description   string
	ReserveYes    *uint256.Uint
	ReserveNo     *uint256.Uint
	PriceBps      int64
	FeeBps        int64
	TwapBps       int64
	VaultYes      *uint256.Uint
	VaultNo       *uint256.Uint
	Budget        *uint256.Uint
	TotalYesUnits *uint256.Uint
	TotalNoUnits  *uint256.Uint
	Close         int64
	Resolved      bool
	Open          bool
	InCloseWindow bool
	BestAskBps    int64
	BestBidBps    int64
	BootstrapOpen bool
}

// GetMarketSummary returns the state of one market in a single record.
func GetMarketSummary(marketId string) MarketSummary {
	requireBootstrapped(marketId)
	m := pamm.GetMarket(marketId)
	v := getVault(marketId)
	poolId, _ := poolFor(marketId)
	r0, r1 := amm.Reserves(poolId)
	yesReserve, noReserve := r1, r0
	if _, yesIsId0 := poolFor(marketId); yesIsId0 {
		yesReserve, noReserve = r0, r1
	}
	resolved, _ := pamm.ResolvedOf(marketId)
	fee := int64(0)
	if amm.HasHook(poolId) {
		fee = amm.CurrentFeeBps(poolId, nowUnix())
	}
	askBps, _ := orderbook.BestAsk(marketId, true)
	bidBps, _ := orderbook.BestBid(marketId, true)
	out := MarketSummary{
		MarketId:      marketId,
		Description:   m.Description,
		ReserveYes:    yesReserve.Clone(),
		ReserveNo:     noReserve.Clone(),
		PriceBps:      amm.SpotPriceBps(poolId),
		FeeBps:        fee,
		TwapBps:       TwapPriceBps(marketId),
		VaultYes:      v.YesShares.Clone(),
		VaultNo:       v.NoShares.Clone(),
		Budget:        v.Budget.Clone(),
		TotalYesUnits: treeVal(totalYes, marketId).Clone(),
		TotalNoUnits:  treeVal(totalNo, marketId).Clone(),
		Close:         m.Close,
		Resolved:      resolved,
		Open:          pamm.TradingOpen(marketId),
		InCloseWindow: m.Close-nowUnix() <= GetCloseWindowSeconds(marketId),
		BestAskBps:    askBps,
		BestBidBps:    bidBps,
		BootstrapOpen: m.Close >= nowUnix()+BootstrapWindow,
	}
	return out
}

// GetCloseWindowSeconds returns the close window of the market policy.
func GetCloseWindowSeconds(marketId string) int64 {
	return pamm.GetCloseWindow(marketId)
}

// LiquidityBreakdown shows where the depth of one side of a market sits: the
// vault, the AMM, and the leading order book levels.
type LiquidityBreakdown struct {
	MarketId    string
	BuyYes      bool
	VaultDepth  *uint256.Uint
	AmmDepth    *uint256.Uint
	BookAsk     []LevelView
	BookBid     []LevelView
	EffectiveBps int64
}

// LevelView is one price level of the book.
type LevelView struct {
	PriceBps int64
	Depth    *uint256.Uint
}

// GetLiquidityBreakdown returns the depth a buy of one side would meet.
func GetLiquidityBreakdown(marketId string, buyYes bool) LiquidityBreakdown {
	requireBootstrapped(marketId)
	v := getVault(marketId)
	depth := v.NoShares
	if buyYes {
		depth = v.YesShares
	}
	book := orderbook.GetOrderbook(marketId, buyYes)
	asks := []LevelView{}
	for i := 0; i < len(book.Asks) && i < 5; i++ {
		asks = append(asks, LevelView{PriceBps: book.Asks[i].PriceBps, Depth: book.Asks[i].Depth})
	}
	bids := []LevelView{}
	for i := 0; i < len(book.Bids) && i < 5; i++ {
		bids = append(bids, LevelView{PriceBps: book.Bids[i].PriceBps, Depth: book.Bids[i].Depth})
	}
	poolId, yesIsId0 := poolFor(marketId)
	r0, r1 := amm.Reserves(poolId)
	ammDepth := r1
	if (buyYes && yesIsId0) || (!buyYes && !yesIsId0) {
		ammDepth = r0
	}
	return LiquidityBreakdown{
		MarketId:     marketId,
		BuyYes:       buyYes,
		VaultDepth:   depth.Clone(),
		AmmDepth:     ammDepth.Clone(),
		BookAsk:      asks,
		BookBid:      bids,
		EffectiveBps: TwapPriceBps(marketId),
	}
}

// UserPositionView is the full position of a user in one market.
type UserPositionView struct {
	MarketId      string
	YesBalance    *uint256.Uint
	NoBalance     *uint256.Uint
	YesVaultUnits *uint256.Uint
	NoVaultUnits  *uint256.Uint
	PendingYes    *uint256.Uint
	PendingNo     *uint256.Uint
	Claimable     *uint256.Uint
}

// GetUserFullPosition returns the share balances, the vault units, and the
// pending rewards of a user in one market.
func GetUserFullPosition(marketId string, user address) UserPositionView {
	m := pamm.GetMarket(marketId)
	p := getPositionIfAny(marketId, user)
	out := UserPositionView{
		MarketId:      marketId,
		YesBalance:    shares.BalanceOf(user, m.Id),
		NoBalance:     shares.BalanceOf(user, m.NoId),
		YesVaultUnits: zero(),
		NoVaultUnits:  zero(),
		PendingYes:    zero(),
		PendingNo:     zero(),
		Claimable:     zero(),
	}
	if p != nil {
		out.YesVaultUnits = p.YesVaultShares.Clone()
		out.NoVaultUnits = p.NoVaultShares.Clone()
		out.PendingYes = math.Add(p.PendingYes, claimable(marketId, p, true))
		out.PendingNo = math.Add(p.PendingNo, claimable(marketId, p, false))
		out.Claimable = math.Add(out.PendingYes, out.PendingNo)
	}
	return out
}

// GetUserActivePositions returns the markets in which a user holds vault units,
// pending rewards, or a share balance, up to the supplied limit.
func GetUserActivePositions(user address, limit int) []string {
	out := []string{}
	suffix := "/" + user.String()
	positions.Iterate("", "", func(key string, value any) bool {
		p := value.(*Position)
		if len(key) <= len(suffix) || key[len(key)-len(suffix):] != suffix {
			return false
		}
		if p.YesVaultShares.IsZero() && p.NoVaultShares.IsZero() &&
			p.PendingYes.IsZero() && p.PendingNo.IsZero() {
			return false
		}
		out = append(out, key[:len(key)-len(suffix)])
		return len(out) >= limit
	})
	return out
}

// GetUserPositionsBatch returns the full position of a user in each market.
func GetUserPositionsBatch(marketIds []string, user address) []UserPositionView {
	out := []UserPositionView{}
	for _, marketId := range marketIds {
		if !markets.Has(marketId) {
			continue
		}
		out = append(out, GetUserFullPosition(marketId, user))
	}
	return out
}

// GetUserAllLimitOrders returns the order book positions of a user.
func GetUserAllLimitOrders(user address, limit int) []orderbook.UserAskView {
	return orderbook.PositionsOf(user, limit)
}

// GetCloseWindow returns the close window of a market in seconds.
func GetCloseWindow(marketId string) int64 {
	return pamm.GetCloseWindow(marketId)
}
