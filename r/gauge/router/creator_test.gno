package router

import (
	"chain"
	"testing"

	"gno.land/r/gauge/pamm"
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
