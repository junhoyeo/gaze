package pamm

import (
	"chain/runtime"
	"strings"
	"testing"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func carol() address {
	return testutils.TestAddress("carol")
}

// The caller of CreateMarket is the creator of the market, and so is the caller
// of CreateMarketAndSeed, which opens the market in the same frame. A realm
// that calls is the creator, not the user who signed. The creator need not be
// the resolver, and the views report it.
func TestCreatorIsTheCaller(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	direct, _ := CreateMarket(cross(cur), "Creator of a direct market", bob(), CollateralUgnot,
		nowUnix()+3600, true)
	if GetMarket(direct).Creator != alice() || CreatorOf(direct) != alice() ||
		MarketInfo(direct).Creator != alice() {
		t.Fatal("the market does not name its caller as the creator")
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	seeded, _, _ := CreateMarketAndSeed(cross(cur), "Creator of a seeded market", alice(),
		CollateralUgnot, nowUnix()+3600, false, 100_000, "30", 0, bob(), 0)
	if CreatorOf(seeded) != bob() {
		t.Fatalf("the seeded market names %s as its creator", CreatorOf(seeded))
	}
	noFunds()

	other := testing.NewCodeRealm("gno.land/r/demo/other")
	testing.SetRealm(other)
	byRealm, _ := CreateMarket(cross(cur), "Creator of a market by a realm", bob(), CollateralUgnot,
		nowUnix()+3600, false)
	if CreatorOf(byRealm) != other.Address() {
		t.Fatalf("the market of a realm names %s as its creator", CreatorOf(byRealm))
	}
}

// The creator has no right over a market: only the resolver closes and
// resolves it.
func TestCreatorCannotCloseOrResolve(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Creator without rights", bob(), CollateralUgnot,
		nowUnix()+3600, true)
	mustAbortWith(t, "the creator closes", "only the resolver may close", func() {
		CloseMarket(cross(cur), marketId)
	})
	mustAbortWith(t, "the creator resolves", "only the resolver may resolve", func() {
		Resolve(cross(cur), marketId, true)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	CloseMarket(cross(cur), marketId)
	Resolve(cross(cur), marketId, true)
	if resolved, outcome := ResolvedOf(marketId); !resolved || !outcome {
		t.Fatal("the resolver did not resolve the market")
	}
}

// Only the router, gaspm and the resolver open a market for another creator,
// and the creator they pass must be a canonical address.
func TestOnlyFactoriesOpenMarketsForACreator(cur realm, t *testing.T) {
	resetRealm()
	closeAt := nowUnix() + 3600
	for _, caller := range []runtime.Realm{
		testing.NewUserRealm(alice()),
		runtime.NewRealm(alice(), "gno.land/e/"+alice().String()+"/run"),
		testing.NewCodeRealm(shares.PammPath),
		testing.NewCodeRealm(shares.OrderbookPath),
		testing.NewCodeRealm(shares.PmRouterPath),
		testing.NewCodeRealm("gno.land/r/demo/other"),
	} {
		testing.SetRealm(caller)
		mustAbortWith(t, "a market for alice from "+caller.Address().String(), "not a market factory", func() {
			CreateMarketFor(cross(cur), alice(), "Factory market", bob(), CollateralUgnot, closeAt, false)
		})
	}

	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	for _, creator := range []address{"", "ugnot", address(strings.ToUpper(alice().String()))} {
		mustAbortWith(t, "creator "+creator.String(), "invalid creator", func() {
			CreateMarketFor(cross(cur), creator, "Factory market", bob(), CollateralUgnot, closeAt, false)
		})
	}
	if MarketCount() != 0 {
		t.Fatalf("refused calls opened %d markets", MarketCount())
	}

	for i, factory := range []string{shares.RouterPath, shares.GaspPath, shares.ResolverPath} {
		testing.SetRealm(testing.NewCodeRealm(factory))
		description := "Factory market " + strings.Repeat("I", i+1)
		marketId, _ := CreateMarketFor(cross(cur), alice(), description, bob(), CollateralUgnot, closeAt, false)
		if CreatorOf(marketId) != alice() || ResolverOf(marketId) != bob() {
			t.Fatalf("%s opened a market for %s with resolver %s", factory, CreatorOf(marketId), ResolverOf(marketId))
		}
	}
}

// Three creators open markets with the same fields: one directly, one with the
// seeded constructor and one through a factory. Each gets its own market, whose
// ids GetMarketId and GetNoId derive from its creator. A creator that opens the
// same market again gets the same id, through any entry point, and aborts.
func TestCreatorsOpenEquivalentMarkets(cur realm, t *testing.T) {
	resetRealm()
	desc := "Equivalent market"
	closeAt := nowUnix() + 3600
	testing.SetRealm(testing.NewUserRealm(alice()))
	aliceYes, aliceNo := CreateMarket(cross(cur), desc, alice(), CollateralUgnot, closeAt, false)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	bobYes, bobNo, _ := CreateMarketAndSeed(cross(cur), desc, alice(), CollateralUgnot, closeAt, false,
		100_000, "30", 0, bob(), 0)
	noFunds()
	testing.SetRealm(testing.NewCodeRealm(shares.GaspPath))
	carolYes, carolNo := CreateMarketFor(cross(cur), carol(), desc, alice(), CollateralUgnot, closeAt, false)

	ids := map[string]bool{}
	for _, m := range []struct {
		creator address
		yes, no string
	}{{alice(), aliceYes, aliceNo}, {bob(), bobYes, bobNo}, {carol(), carolYes, carolNo}} {
		if m.yes != GetMarketId(m.creator, desc, alice(), CollateralUgnot) || m.no != GetNoId(m.yes) {
			t.Fatalf("the market of %s does not have the ids derived from its creator", m.creator)
		}
		if CreatorOf(m.yes) != m.creator {
			t.Fatalf("the market of %s names %s as its creator", m.creator, CreatorOf(m.yes))
		}
		ids[m.yes] = true
		ids[m.no] = true
	}
	if len(ids) != 6 || MarketCount() != 3 {
		t.Fatalf("%d distinct ids in %d markets", len(ids), MarketCount())
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "alice opens her market again", "market exists", func() {
		CreateMarket(cross(cur), desc, alice(), CollateralUgnot, closeAt+60, true)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "bob opens his seeded market directly", "market exists", func() {
		CreateMarket(cross(cur), desc, alice(), CollateralUgnot, closeAt, false)
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbortWith(t, "a factory opens the market of alice again", "market exists", func() {
		CreateMarketFor(cross(cur), alice(), desc, alice(), CollateralUgnot, closeAt, false)
	})

	// The creator is a field of its own: moving its boundary with the
	// description gives another id.
	if GetMarketId(address(alice().String()+desc[:1]), desc[1:], alice(), CollateralUgnot) == aliceYes {
		t.Fatal("the creator and the description share a field")
	}
}
