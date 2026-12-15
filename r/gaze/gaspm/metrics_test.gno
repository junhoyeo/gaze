package gaspm

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

func factoryAddr() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/gaspm")
}

func fundFactory(amount int64) {
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(factoryAddr(), coins)
	testing.SetOriginSend(coins)
}

// prepare has alice, who deployed the factory, add herself as a reporter, and
// records one observed series.
func prepare(cur realm, t *testing.T, values []int64) {
	t.Helper()
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddReporter(cross(cur), alice())
	feed(cur, t, values)
}

func TestMetricConditionBeforeCreation(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})
	before := MarketCount()
	close := nowUnix() + 3600
	for _, kind := range []Kind{-1, AverageMarket + 1, Peak - 1, ComparisonMarket + 1} {
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "unknown metric", "VALIDATION invalid metric kind", func() {
			CreateMarket(cross(cur), "Unknown kind", kind, "10", "20", 2, close)
		})
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "inverted interval", "VALIDATION invalid range", func() {
		CreateWindowRangeMarket(cross(cur), "Inverted", "100", "99", 2, close)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundFactory(51_000)
	mustAbortWith(t, "paid inverted interval", "VALIDATION invalid range", func() {
		CreateMarketAndBuy(cross(cur), "Inverted paid", RangeMarket, "100", "99", 2,
			close, 50_000, true, 1_000, "30")
	})
	if got := MarketCount(); got != before {
		t.Fatalf("refused calls opened %d markets", got-before)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	CreateMarket(cross(cur), "Inclusive point", RangeMarket, "100", "100", 2, close)
	if MarketCount() != before+1 {
		t.Fatal("equal endpoints must form a valid range")
	}
}

// TestPeakAndTrough cover the extreme value conditions.
func TestPeakAndTrough(cur realm, t *testing.T) {
	prepare(cur, t, []int64{10, 50, 20})

	testing.SetRealm(testing.NewUserRealm(alice()))
	peakId, _ := CreatePeakMarket(cross(cur), "Peak market", "40", 3, nowUnix()+3600)
	if !Resolve(cross(cur), peakId) {
		t.Fatal("the peak should reach the threshold")
	}
	troughId, _ := CreateTroughMarket(cross(cur), "Trough market", "5", 3, nowUnix()+3600)
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), troughId) })
	testing.SkipHeights(1201)
	if Resolve(cross(cur), troughId) {
		t.Fatal("the trough should not reach the threshold")
	}
	if KindName(Peak) != "peak" || KindName(Trough) != "trough" {
		t.Fatal("kind names are wrong")
	}
}

// TestVolatilityAndStability cover the spread conditions.
func TestVolatilityAndStability(cur realm, t *testing.T) {
	prepare(cur, t, []int64{10, 30})

	testing.SetRealm(testing.NewUserRealm(alice()))
	volId, _ := CreateVolatilityMarket(cross(cur), "Vol market", "15", 2, nowUnix()+3600)
	if !Resolve(cross(cur), volId) {
		t.Fatal("a spread of twenty should pass a threshold of fifteen")
	}
	stableId, _ := CreateStabilityMarket(cross(cur), "Stable market", "15", 2,
		nowUnix()+3600)
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), stableId) })
	testing.SkipHeights(1201)
	if Resolve(cross(cur), stableId) {
		t.Fatal("a spread of twenty should break a band of fifteen")
	}
	stableId2, _ := CreateStabilityMarket(cross(cur), "Stable market wide", "25", 2,
		nowUnix()+3600)
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), stableId2) })
	testing.SkipHeights(1201)
	if !Resolve(cross(cur), stableId2) {
		t.Fatal("a spread of twenty should stay inside a band of twenty five")
	}
}

// TestSpotAndBreakout cover the latest value conditions.
func TestSpotAndBreakout(cur realm, t *testing.T) {
	prepare(cur, t, []int64{10, 90})

	testing.SetRealm(testing.NewUserRealm(alice()))
	spotId, _ := CreateSpotMarket(cross(cur), "Spot market", "80", nowUnix()+3600)
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), spotId) })
	testing.SkipHeights(1201)
	if !Resolve(cross(cur), spotId) {
		t.Fatal("the latest value should pass the spot threshold")
	}
	breakId, _ := CreateBreakoutMarket(cross(cur), "Breakout market", "50", 2,
		nowUnix()+3600)
	if !Resolve(cross(cur), breakId) {
		t.Fatal("the latest value should break the upper band")
	}
	breakId2, _ := CreateBreakoutMarket(cross(cur), "Breakout market high", "150", 2,
		nowUnix()+3600)
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), breakId2) })
	testing.SkipHeights(1201)
	if Resolve(cross(cur), breakId2) {
		t.Fatal("the latest value should not break a far band")
	}
}

// TestComparisonMarket covers the move since the market opened.
func TestComparisonMarket(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})

	testing.SetRealm(testing.NewUserRealm(alice()))
	// The market opens at one hundred, then the metric rises.
	id, _ := CreateComparisonMarket(cross(cur), "Comparison market", "20", 2,
		nowUnix()+3600)
	if HigherThanStart(id) {
		t.Fatal("a fresh market is above its own start value")
	}
	feed(cur, t, []int64{130})
	if !HigherThanStart(id) {
		t.Fatal("the metric did not rise above the start value")
	}
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), id) })
	testing.SkipHeights(1201)
	if !Resolve(cross(cur), id) {
		t.Fatal("a rise of thirty should pass a threshold of twenty")
	}
}

// TestWindowMarketOnlySeesSamplesAfterCreation covers the window variants: a
// market created after a large swing must not count that swing.
func TestWindowMarketOnlySeesSamplesAfterCreation(cur realm, t *testing.T) {
	prepare(cur, t, []int64{10, 200})

	testing.SetRealm(testing.NewUserRealm(alice()))
	// A plain market sees the swing that came before it, and a window market
	// created at the same moment sees nothing yet.
	plainId, _ := CreatePeakMarket(cross(cur), "Plain peak", "150", 2, nowUnix()+3600)
	windowId, _ := CreateWindowPeakMarket(cross(cur), "Window peak", "150", 2,
		nowUnix()+3600)

	if !Resolve(cross(cur), plainId) {
		t.Fatal("the plain market should see the earlier peak")
	}
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), windowId) })
	testing.SkipHeights(1201)
	if Resolve(cross(cur), windowId) {
		t.Fatal("the window market counted a sample from before it opened")
	}

	// A window market does win once its own samples reach the threshold.
	windowId2, _ := CreateWindowPeakMarket(cross(cur), "Window peak two", "35", 2,
		nowUnix()+3600)
	feed(cur, t, []int64{40})
	if !Resolve(cross(cur), windowId2) {
		t.Fatal("the window market ignored its own samples")
	}
}

// TestWindowRangeAndBreakout cover the remaining window constructors.
func TestWindowRangeAndBreakout(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100, 120})

	testing.SetRealm(testing.NewUserRealm(alice()))
	rangeId, _ := CreateWindowRangeMarket(cross(cur), "Window range", "110",
		"130", 4, nowUnix()+3600)
	feed(cur, t, []int64{115, 125})
	mustAbort(t, "before deadline", func() { Resolve(cross(cur), rangeId) })
	testing.SkipHeights(1201)
	if !Resolve(cross(cur), rangeId) {
		t.Fatal("the window range should hold")
	}

	breakId, _ := CreateWindowBreakoutMarket(cross(cur), "Window breakout", "150", 2,
		nowUnix()+3600)
	feed(cur, t, []int64{160})
	if !Resolve(cross(cur), breakId) {
		t.Fatal("the window breakout should fire")
	}
}

// TestSinceViews cover the queries that the source factory exposes for the
// samples of a market.
func TestSinceViews(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})

	testing.SetRealm(testing.NewUserRealm(alice()))
	rangeId, _ := CreateWindowRangeMarket(cross(cur), "Since range", "110",
		"130", 4, nowUnix()+3600)
	feed(cur, t, []int64{115, 125, 140})

	if AverageSince(rangeId).String() != "126" {
		t.Fatalf("average since: %s", AverageSince(rangeId).String())
	}
	if MaxSince(rangeId).String() != "140" {
		t.Fatalf("max since: %s", MaxSince(rangeId).String())
	}
	if MinSince(rangeId).String() != "115" {
		t.Fatalf("min since: %s", MinSince(rangeId).String())
	}
	if SpreadSince(rangeId).String() != "25" {
		t.Fatalf("spread since: %s", SpreadSince(rangeId).String())
	}
	if InRangeSince(rangeId) {
		t.Fatal("a sample left the band")
	}
	if !OutOfRangeSince(rangeId) {
		t.Fatal("the out of range query disagrees")
	}
	if !HigherThanStart(rangeId) {
		t.Fatal("the metric is above the value at creation")
	}
	// The height query counts every sample, so it includes the one that was
	// recorded before the market opened.
	if !AverageSinceHeight(0).Eq(math.I64(120)) {
		t.Fatalf("average over every sample: %s", AverageSinceHeight(0).String())
	}

	// A market that stays inside its band reports so.
	calmId, _ := CreateWindowRangeMarket(cross(cur), "Since calm", "100",
		"200", 4, nowUnix()+3600)
	feed(cur, t, []int64{150, 160})
	if !InRangeSince(calmId) {
		t.Fatal("the calm market left its band")
	}
	if OutOfRangeSince(calmId) {
		t.Fatal("the calm market reports out of range")
	}
	if !InRange(calmId) || OutOfRange(calmId) {
		t.Fatal("the window range queries disagree")
	}
}

// TestBatchMarketViews cover the paged market queries.
func TestBatchMarketViews(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})

	testing.SetRealm(testing.NewUserRealm(alice()))
	first, _ := CreatePeakMarket(cross(cur), "Paged one", "1", 1, nowUnix()+3600)
	second, _ := CreateTroughMarket(cross(cur), "Paged two", "1", 1, nowUnix()+3600)

	ids := GetMarkets(0, 10)
	if len(ids) != 2 || ids[0] != first || ids[1] != second {
		t.Fatalf("market page: %d", len(ids))
	}
	if page := GetMarkets(1, 1); len(page) != 1 || page[0] != second {
		t.Fatal("market page offset is wrong")
	}
	infos := GetMarketInfos(0, 10)
	if len(infos) != 2 {
		t.Fatalf("market infos: %d", len(infos))
	}
	if infos[0].Description != "Paged one" || infos[0].Close <= nowUnix() {
		t.Fatalf("first info: %s", infos[0].Description)
	}
	if infos[0].Kind != Peak || infos[1].Kind != Trough {
		t.Fatal("kind of an info is wrong")
	}
	if len(GetAllMarketInfos()) != 2 {
		t.Fatal("all market infos is wrong")
	}
}

// TestCreateMarketAndBuy covers the combined create and buy helper.
func TestCreateMarketAndBuy(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundFactory(51_000)

	marketId, bought := CreateMarketAndBuy(cross(cur), "Create and buy", GTE, "10",
		"0", 2, nowUnix()+3600, 50_000, true, 1_000, "30")
	if bought.IsZero() {
		t.Fatal("no shares were bought")
	}
	// The factory credits the market realm for the seed and the buy and spends
	// both credits in the same call.
	if free := pamm.FreeReserve(Denom); free != 0 {
		t.Fatalf("the market realm holds %d of free reserve", free)
	}
	info := pamm.MarketInfo(marketId)
	if info.Description != "Create and buy" {
		t.Fatalf("description: %s", info.Description)
	}
	if MarketCount() != 1 {
		t.Fatalf("market count: %d", MarketCount())
	}
}

// TestObservationReward covers the reward that the source factory pays for a
// recorded observation.
func TestObservationReward(cur realm, t *testing.T) {
	prepare(cur, t, []int64{10})
	testing.SetRealm(testing.NewUserRealm(alice()))

	// Fund the factory, then pay a reward per observation.
	coins := chain.NewCoins(chain.NewCoin(Denom, 10_000))
	testing.IssueCoins(factoryAddr(), coins)
	SetObservationReward(cross(cur), 500)
	before := banker.NewReadonlyBanker().GetCoin(alice(), Denom)
	testing.SkipHeights(1)
	Update(cross(cur), "20")
	if after := banker.NewReadonlyBanker().GetCoin(alice(), Denom); after-before != 500 {
		t.Fatalf("reporter received %d", after-before)
	}
	if ObservationReward().String() != "500" {
		t.Fatalf("reward: %s", ObservationReward().String())
	}
	// A zero amount disables it.
	SetObservationReward(cross(cur), 0)
	before = banker.NewReadonlyBanker().GetCoin(alice(), Denom)
	testing.SkipHeights(1)
	Update(cross(cur), "30")
	if after := banker.NewReadonlyBanker().GetCoin(alice(), Denom); after != before {
		t.Fatal("a disabled reward was paid")
	}
}


func TestSinceHistorySurvivesRollingWindowAndFreezesAtClose(cur realm, t *testing.T) {
	prepare(cur, t, []int64{800})
	testing.SetRealm(testing.NewUserRealm(alice()))
	checkpoint := Observations(1)[0].Height
	close := nowUnix() + 3600
	peak, _ := CreateWindowPeakMarket(cross(cur), "First peak", "300", 4, close)
	band, _ := CreateWindowRangeMarket(cross(cur), "Whole interval", "5", "15", 4, close)
	feed(cur, t, []int64{350, 0})
	later, _ := CreateWindowRangeMarket(cross(cur), "Later interval", "5", "15", 4, close)
	spot, _ := CreateSpotMarket(cross(cur), "Close spot", "20", close)
	for i := 0; i < WindowSize; i++ {
		feed(cur, t, []int64{10})
	}
	if ObservationCount() != WindowSize || !Max(WindowSize).Eq(math.I64(10)) {
		t.Fatal("rolling views must still cap the sample count")
	}
	if !MaxSince(peak).Eq(math.I64(350)) || !MinSince(peak).IsZero() ||
		!AverageSince(peak).Eq(math.I64(19)) || !AverageSinceHeight(checkpoint).Eq(math.I64(19)) {
		t.Fatal("an early observation fell out of the since-open statistics")
	}
	if !Resolve(cross(cur), peak) || InRangeSince(band) || !InRangeSince(later) {
		t.Fatal("markets must honor their own opening observation")
	}
	testing.SkipHeights(1201)
	feed(cur, t, []int64{999})
	if Resolve(cross(cur), spot) || Resolve(cross(cur), band) || !Resolve(cross(cur), later) {
		t.Fatal("a late report changed an expired interval")
	}
	if !MaxSince(peak).Eq(math.I64(350)) || !WindowAverage(later).Eq(math.I64(10)) {
		t.Fatal("resolved statistics must be stable")
	}
}

func TestAveragesUseFullWidthSamples(cur realm, t *testing.T) {
	prepare(cur, t, []int64{})
	testing.SetRealm(testing.NewUserRealm(alice()))
	max := new(uint256.Uint).Not(uint256.Zero())
	Update(cross(cur), max.String())
	testing.SkipHeights(1)
	Update(cross(cur), max.String())
	if !Average(2).Eq(max) {
		t.Fatal("averaging two full-width values must not overflow")
	}
	testing.SkipHeights(1)
	Update(cross(cur), "0")
	if !Average(2).Eq(new(uint256.Uint).Rsh(max, 1)) {
		t.Fatal("average lost the remainder of the high half")
	}
}

func TestMarketCountsObservationsByTransactionOrder(cur realm, t *testing.T) {
	prepare(cur, t, []int64{})
	testing.SetRealm(testing.NewUserRealm(alice()))
	id, _ := CreateWindowPeakMarket(cross(cur), "This block", "10", 2, nowUnix()+3600)
	mustAbort(t, "no evidence", func() { Resolve(cross(cur), id) })
	Update(cross(cur), "12")
	if !Resolve(cross(cur), id) {
		t.Fatal("a sample recorded after creation in the same block must count")
	}
}
