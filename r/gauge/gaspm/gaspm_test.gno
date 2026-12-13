package gaspm

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
)

func resetRealm() {
	markets = avl.NewTree()
	marketIndex = avl.NewTree()
	marketCount = 0
	reporters = avl.NewTree()
	history = avl.NewTree()
	sampleCount = 0
	rewardAmount = uint256.Zero()
	rewardCooldown = 3600
	lastRewardAt = 0
	publicCreation = true
	owner = address("")
}

func alice() address {
	return address("g1alice0000000000000000000000000000000000")
}

func bob() address {
	return address("g1bob000000000000000000000000000000000000")
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

func feed(cur realm, t *testing.T, values []int64) {
	t.Helper()
	for _, v := range values {
		testing.SkipHeights(1)
		Update(cross(cur), math.I64(v))
	}
}

func TestSeriesStatistics(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{10, 20, 30, 40})

	if Current().String() != "40" {
		t.Fatalf("current: %s", Current().String())
	}
	if Average(4).String() != "25" {
		t.Fatalf("average: %s", Average(4).String())
	}
	if Max(4).String() != "40" || Min(4).String() != "10" {
		t.Fatalf("max/min: %s %s", Max(4).String(), Min(4).String())
	}
	if Spread(4).String() != "30" {
		t.Fatalf("spread: %s", Spread(4).String())
	}
	if ObservationCount() != 4 {
		t.Fatalf("count: %d", ObservationCount())
	}
}

func TestOnlyReporterMayUpdate(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "update by stranger", func() {
		Update(cross(cur), math.I64(1))
	})
}

func TestOneUpdatePerBlock(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	Update(cross(cur), math.I64(1))
	mustAbort(t, "second update in block", func() {
		Update(cross(cur), math.I64(2))
	})
	AddReporter(cross(cur), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "another reporter in the same block", func() {
		Update(cross(cur), math.I64(2))
	})
	testing.SkipHeights(1)
	Update(cross(cur), math.I64(3))
	if Current().String() != "3" {
		t.Fatalf("current: %s", Current().String())
	}
}

func TestGteMarketResolvesYes(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{5, 15, 25})
	marketId, _ := CreateMarket(cross(cur), "Gte metric market", GTE, math.I64(20), uint256.Zero(), 3, nowUnix()+3600)
	if !Resolve(cross(cur), marketId) {
		t.Fatal("expected YES when max is above the threshold")
	}
	if !Info(marketId).Resolved {
		t.Fatal("market not marked resolved")
	}
}

func TestLteMarketResolvesNo(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{50, 60})
	marketId, _ := CreateMarket(cross(cur), "Lte metric market", LTE, math.I64(10), uint256.Zero(), 2, nowUnix()+3600)
	mustAbort(t, "provisional result", func() { Resolve(cross(cur), marketId) })
	testing.SkipHeights(1201)
	if Resolve(cross(cur), marketId) {
		t.Fatal("expected NO when min is above the threshold")
	}
}

func TestSpreadMarket(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{10, 40, 15})
	marketId, _ := CreateMarket(cross(cur), "Spread metric market", SpreadMarket, math.I64(25), uint256.Zero(), 3, nowUnix()+3600)
	if !Resolve(cross(cur), marketId) {
		t.Fatal("spread of 30 should satisfy a 25 threshold")
	}
}

func TestRangeMarket(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{12, 14, 16})
	marketId, _ := CreateMarket(cross(cur), "Range metric market", RangeMarket, math.I64(10), math.I64(20), 3, nowUnix()+3600)
	mustAbort(t, "provisional result", func() { Resolve(cross(cur), marketId) })
	testing.SkipHeights(1201)
	if !Resolve(cross(cur), marketId) {
		t.Fatal("values inside the range should resolve YES")
	}
}

func TestAverageMarket(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{30, 20, 10})
	marketId, _ := CreateMarket(cross(cur), "Average metric market", AverageMarket, math.I64(25), uint256.Zero(), 3, nowUnix()+3600)
	mustAbort(t, "provisional result", func() { Resolve(cross(cur), marketId) })
	testing.SkipHeights(1201)
	if Resolve(cross(cur), marketId) {
		t.Fatal("average of 20 should fail a 25 threshold")
	}
}

func TestOwnershipGuards(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "reward by stranger", func() {
		SetReward(cross(cur), math.I64(100), 60)
	})
	mustAbort(t, "public creation by stranger", func() {
		SetPublicCreation(cross(cur), false)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetReward(cross(cur), math.I64(100), 60)
	SetPublicCreation(cross(cur), false)
	amount, cooldown := RewardConfig()
	if amount.String() != "100" || cooldown != 60 {
		t.Fatalf("reward config: %s %d", amount.String(), cooldown)
	}
	if PublicCreation() {
		t.Fatal("public creation should be off")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "create while restricted", func() {
		CreateMarket(cross(cur), "Restricted market", GTE, math.I64(1), uint256.Zero(), 2, nowUnix()+3600)
	})
}

func TestBatchCreate(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	ids := BatchCreate(cross(cur),
		[]Kind{GTE, LTE},
		[]string{"Batch one", "Batch two"},
		[]*uint256.Uint{math.I64(1), math.I64(2)},
		[]*uint256.Uint{uint256.Zero(), uint256.Zero()},
		[]int{2, 2},
		[]int64{nowUnix() + 3600, nowUnix() + 3600},
	)
	if len(ids) != 2 || MarketCount() != 2 {
		t.Fatalf("batch size: %d/%d", len(ids), MarketCount())
	}
	mustAbort(t, "batch length mismatch", func() {
		BatchCreate(cross(cur), []Kind{GTE}, []string{"Only one"}, []*uint256.Uint{math.I64(1)},
			[]*uint256.Uint{uint256.Zero()}, []int{2}, []int64{nowUnix() + 3600, nowUnix() + 3600})
	})
}

func TestAverageSince(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{10, 10})
	checkpoint := int64(0)
	if ObservationCount() > 0 {
		checkpoint = Observations(1)[0].Height
	}
	feed(cur, t, []int64{30, 30})
	if AverageSinceHeight(checkpoint).String() != "30" {
		t.Fatalf("average since: %s", AverageSinceHeight(checkpoint).String())
	}
}
