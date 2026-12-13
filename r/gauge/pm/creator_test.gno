package pm

import (
	"testing"
)

// Two creators open markets with the same description and resolver and get two
// markets, whose ids GetMarketId and GetNoId derive from the creator, and the
// views report each creator. A creator that opens the same market again aborts.
// A realm that calls is a creator of its own.
func TestCreatorsOpenEquivalentMarkets(cur realm, t *testing.T) {
	resetRealm()
	desc := "Equivalent parimutuel market"
	closeAt := nowUnix() + 3600
	testing.SetRealm(testing.NewUserRealm(alice()))
	aliceYes, aliceNo := CreateMarket(cross(cur), desc, alice(), closeAt, true)
	testing.SetRealm(testing.NewUserRealm(bob()))
	bobYes, bobNo := CreateMarket(cross(cur), desc, alice(), closeAt, true)
	if aliceYes == bobYes || aliceYes != GetMarketId(alice(), desc, alice()) ||
		bobYes != GetMarketId(bob(), desc, alice()) || aliceNo != GetNoId(aliceYes) || bobNo != GetNoId(bobYes) {
		t.Fatalf("the markets of alice and bob have the ids %s and %s", aliceYes, bobYes)
	}
	views := GetMarkets(0, 10)
	if len(views) != 2 || views[0].Creator != alice() || views[1].Creator != bob() ||
		GetMarket(bobYes).Creator != bob() || Info(aliceYes).Creator != alice() {
		t.Fatal("the views do not report the creator of each market")
	}
	mustAbortWith(t, "bob opens his market again", "market exists", func() {
		CreateMarket(cross(cur), desc, alice(), closeAt+60, false)
	})
	// A realm that calls is the creator, not the user who signed.
	other := testing.NewCodeRealm("gno.land/r/demo/other")
	testing.SetRealm(other)
	byRealm, _ := CreateMarket(cross(cur), desc, alice(), closeAt, true)
	if byRealm != GetMarketId(other.Address(), desc, alice()) || GetMarket(byRealm).Creator != other.Address() {
		t.Fatalf("the market of a realm names %s as its creator", GetMarket(byRealm).Creator)
	}
	// The creator is a field of its own: moving its boundary with the
	// description gives another id.
	if GetMarketId(address(bob().String()+desc[:1]), desc[1:], alice()) == bobYes {
		t.Fatal("the creator and the description share a field")
	}
}

// The creator of a market has no right over it: only the resolver closes and
// resolves it.
func TestCreatorCannotCloseOrResolve(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(bob()))
	marketId, _ := CreateMarket(cross(cur), "Creator without rights", alice(), nowUnix()+3600, true)
	mustAbortWith(t, "the creator closes", "only the resolver may close", func() {
		CloseMarket(cross(cur), marketId)
	})
	mustAbortWith(t, "the creator resolves", "only the resolver may resolve", func() {
		Resolve(cross(cur), marketId, true)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	CloseMarket(cross(cur), marketId)
	Resolve(cross(cur), marketId, true)
	if !GetMarket(marketId).Resolved {
		t.Fatal("the resolver did not resolve the market")
	}
}
