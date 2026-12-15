package pamm

import (
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm"
)

// The review's reproduction of a share id collision between the two market
// realms. pm hashed "PMARKET:YES" + description + resolver and pamm hashed
// "PMARKET:YES" + description + resolver + collateral into one share ledger, so
// the pm market with the description of a pamm market plus its resolver, and
// the resolver string "ugnot", had the YES and NO ids of that pamm market. Bob
// bought the winning side in pm after the outcome was known, claimed it in pamm,
// and sold his pamm NO shares back to pm at par, which left Alice's claim short.
// Each realm now hashes its own package path and length prefixed fields, and pm
// refuses a resolver that is not an address.
func TestPmMarketCannotTakePammShareIds(cur realm, t *testing.T) {
	resetRealm()
	desc := "Collision: will it rain"
	testing.SetRealm(testing.NewUserRealm(alice()))
	yesId, noId := CreateMarket(cross(cur), desc, alice(), CollateralUgnot, nowUnix()+5, false)
	fund(cur, t, 1_000_000)
	Split(cross(cur), yesId, 1_000_000, alice())
	noFunds()

	pmYes := pm.GetMarketId(bob(), desc+alice().String(), address(CollateralUgnot))
	pmNo := pm.GetNoId(pmYes)
	for _, id := range []string{pmYes, pmNo} {
		if id == yesId || id == noId {
			t.Fatalf("pm derives the pamm share id %s", id)
		}
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "the colliding pm market", "invalid resolver", func() {
		pm.CreateMarket(cross(cur), desc+alice().String(), address(CollateralUgnot), nowUnix()+1_000_000, false)
	})

	testing.SkipHeights(2)
	testing.SetRealm(testing.NewUserRealm(alice()))
	Resolve(cross(cur), yesId, true)
	claimed, payout := Claim(cross(cur), yesId, alice())
	if claimed.String() != "1000000" || payout.String() != "1000000" {
		t.Fatalf("alice claimed %s shares for %s", claimed.String(), payout.String())
	}
}

// Packed back to back, the description, resolver and collateral of a market
// whose description ends with an address read the same as those of a market
// that moves that address into the resolver and its own resolver into the
// collateral. Both markets had one id, so whoever created one first kept the
// other from opening.
func TestMarketsWithTheSamePackedFieldsGetDifferentIds(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	desc := "Loan repaid by "
	first, firstNo := CreateMarket(cross(cur), desc, alice(), bob().String()+CollateralUgnot, closeAt, false)
	second, secondNo := CreateMarket(cross(cur), desc+alice().String(), bob(), CollateralUgnot, closeAt, false)
	if first == second || first == secondNo || firstNo == second || firstNo == secondNo {
		t.Fatal("two markets share a share id")
	}
	if MarketCount() != 2 {
		t.Fatalf("market count: %d", MarketCount())
	}
}
