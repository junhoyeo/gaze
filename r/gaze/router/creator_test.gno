package router

import (
	"chain"
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

// BootstrapMarket opens the market for its immediate caller, which the market
// realm records as the creator: a user with or without a seed, or a realm whose
// call the user started.
func TestBootstrapNamesTheCallerAsCreator(cur realm, t *testing.T) {
	resetRealm()
	seeded := bootstrap(cur, t, "Creator of a seeded bootstrap", 100_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	empty, _ := BootstrapMarket(cross(cur), "Creator of an empty bootstrap", alice(), nowUnix()+86400,
		false, "30", 0, bob())
	other := testing.NewCodeRealm("gno.land/r/demo/other")
	testing.SetRealm(other)
	byRealm, _ := BootstrapMarket(cross(cur), "Creator of a bootstrap by a realm", alice(), nowUnix()+86400,
		false, "30", 0, bob())
	if pamm.CreatorOf(seeded) != alice() || pamm.CreatorOf(empty) != bob() ||
		pamm.CreatorOf(byRealm) != other.Address() {
		t.Fatalf("creators: seeded %s, empty %s, by a realm %s", pamm.CreatorOf(seeded),
			pamm.CreatorOf(empty), pamm.CreatorOf(byRealm))
	}
}

// Two creators bootstrap markets with the same fields and get two markets, each
// with its own pool and vault and the ids that pamm.GetMarketId derives for its
// creator. A creator that bootstraps the same market again aborts.
func TestCreatorsBootstrapEquivalentMarkets(cur realm, t *testing.T) {
	resetRealm()
	desc := "Equivalent bootstrap"
	first := bootstrap(cur, t, desc, 100_000)
	pay(cur, bob(), 100_000)
	second, _ := BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, false, "30", 100_000, alice())
	if first == second || first != pamm.GetMarketId(alice(), desc, alice(), Denom) ||
		second != pamm.GetMarketId(bob(), desc, alice(), Denom) {
		t.Fatalf("the markets of alice and bob have the ids %s and %s", first, second)
	}
	if !IsBootstrapped(second) || poolOf(first) == poolOf(second) {
		t.Fatal("the second market has no pool and vault of its own")
	}
	checkFreeReserve(t, "two bootstraps")

	testing.SetOriginSend(chain.NewCoins())
	mustAbortWith(t, "bob bootstraps his market again", "market exists", func() {
		BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, false, "30", 0, bob())
	})
}
