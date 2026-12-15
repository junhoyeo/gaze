package resolver

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

// opened is a market that a constructor opened.
type opened struct {
	constructor string
	marketId    string
}

// Every constructor opens its market for its immediate caller, which the market
// realm records as the creator. Each constructor calls createMarket in its
// own frame, so its caller is the creator rather than this realm.
func TestConstructorsOpenMarketsForTheCaller(cur realm, t *testing.T) {
	resetBoth()
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	closeAt := nowUnix() + 7200
	snapshot := proofsPolygon()
	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	ctf := proofs.PolygonCTF
	created := []opened{}
	id, _ := CreateMarket(cross(cur), uniqueLabel("Creator of a market"), Scalar, GTE, "1",
		"0", closeAt, 0, true)
	created = append(created, opened{"CreateMarket", id})
	id, _ = CreateNumericMarket(cross(cur), uniqueLabel("Creator of a numeric market"), GTE, "1",
		closeAt, 0, true)
	created = append(created, opened{"CreateNumericMarket", id})
	id, _ = CreateRatioMarket(cross(cur), uniqueLabel("Creator of a ratio market"), GT, "2",
		closeAt, 0, true)
	created = append(created, opened{"CreateRatioMarket", id})
	id, _ = CreateStorageMarket(cross(cur), uniqueLabel("Creator of a storage market"), 137,
		snapshot.Account, snapshot.SlotKeys[0], snapshot.BlockNumber, GTE, "1", "2",
		closeAt, 0, true)
	created = append(created, opened{"CreateStorageMarket", id})
	id, _ = CreateTwapMarket(cross(cur), uniqueLabel("Creator of an average market"), 1, a.Account,
		a.SlotKeys[2], a.SlotKeys[0], a.BlockNumber, b.BlockNumber, 12, GTE, "3", "4",
		closeAt, 0, true)
	created = append(created, opened{"CreateTwapMarket", id})
	id, _ = CreatePayoutMarket(cross(cur), uniqueLabel("Creator of a payout market"), ctf.ChainId,
		ctf.Account, openCondition, ctf.BlockNumber, math.Q().String(), closeAt, 0, true)
	created = append(created, opened{"CreatePayoutMarket", id})
	fundResolver(10_000)
	id, _ = CreateRatioMarketAndSeed(cross(cur), uniqueLabel("Creator of a seeded market"), GT, "2",
		closeAt, 0, true, 10_000, "30")
	created = append(created, opened{"CreateRatioMarketAndSeed", id})
	fundResolver(10_500)
	id, _ = CreateNumericMarketSeedAndBuy(cross(cur), uniqueLabel("Creator of a bought market"), GTE, "1",
		closeAt, 0, true, 10_000, true, 500, "30")
	created = append(created, opened{"CreateNumericMarketSeedAndBuy", id})

	for _, m := range created {
		if pamm.CreatorOf(m.marketId) != bob() || pamm.ResolverOf(m.marketId) != resolverAddr() {
			t.Fatalf("%s: creator %s, resolver %s", m.constructor, pamm.CreatorOf(m.marketId),
				pamm.ResolverOf(m.marketId))
		}
	}
	checkFreeReserve(t, "constructors")
}

// Two creators open oracle markets with the same description and condition and
// get two markets, each with its own condition record and the ids that
// pamm.GetMarketId derives for its creator with this realm as the resolver. A
// creator that opens the same description again aborts, through any
// constructor.
func TestCreatorsOpenEquivalentOracleMarkets(cur realm, t *testing.T) {
	resetBoth()
	desc := uniqueLabel("Equivalent oracle market")
	closeAt := nowUnix() + 7200
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	first, _ := CreateNumericMarket(cross(cur), desc, GTE, "1", closeAt, 0, true)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundResolver(10_000)
	second, _ := CreateNumericMarketAndSeed(cross(cur), desc, GTE, "1", closeAt, 0, true, 10_000, "30")
	if first == second || first != pamm.GetMarketId(alice(), desc, resolverAddr(), Denom) ||
		second != pamm.GetMarketId(bob(), desc, resolverAddr(), Denom) {
		t.Fatalf("the markets of alice and bob have the ids %s and %s", first, second)
	}
	if GetMarket(first).MarketId != first || GetMarket(second).MarketId != second || MarketCount() != 2 {
		t.Fatal("the two markets do not have condition records of their own")
	}

	testing.SetOriginSend(chain.NewCoins())
	mustAbortWith(t, "bob opens his description again", "market exists", func() {
		CreateMarket(cross(cur), desc, Scalar, LT, "5", "0", closeAt, 0, false)
	})
	snapshot := proofsPolygon()
	mustAbortWith(t, "bob binds his description to a slot", "market exists", func() {
		CreateStorageMarket(cross(cur), desc, 137, snapshot.Account, snapshot.SlotKeys[0],
			snapshot.BlockNumber, GTE, "1", "2", closeAt, 0, true)
	})
	if MarketCount() != 2 || StorageMarketCount() != 0 {
		t.Fatalf("refused markets were recorded: %d markets, %d storage bindings", MarketCount(),
			StorageMarketCount())
	}
}
