package pmrouter

import (
	"testing"

	"gno.land/r/gauge/pamm"
)

// gno test runs the init of a package without a signer, so unsafe.OriginCaller()
// is empty there. gno runs init functions in file name order, so this one runs
// before the init of pmrouter.gno, and alice becomes the account that deployed
// the realm.
func init() {
	testing.SetOriginCaller(alice())
}

// TestDeployerRegistersMarkets covers the fee tier registry: the deploying
// account administers it without any further call, a stranger can neither take
// the role nor move a market to another fee tier, and a handover moves the role
// to the new administrator.
func TestDeployerRegistersMarkets(cur realm, t *testing.T) {
	resetRealm()
	if Admin() != alice() {
		t.Fatalf("admin after deployment: %s", Admin().String())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := pamm.CreateMarket(cross(cur), "Fee tier registry market", alice(), Denom,
		nowUnix()+86400, false)
	Register(cross(cur), marketId, "30")

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "a stranger moves a market to another fee tier", func() {
		Register(cross(cur), marketId, "100")
	})
	mustAbort(t, "a stranger takes the role", func() {
		SetAdmin(cross(cur), bob())
	})
	if Admin() != alice() || FeeIdOf(marketId) != "30" {
		t.Fatal("a refused call changed the registry")
	}

	// The administrator hands the role over, and the former one loses it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetAdmin(cross(cur), bob())
	mustAbort(t, "the former administrator registers a market", func() {
		Register(cross(cur), marketId, "100")
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	Register(cross(cur), marketId, "100")
	if FeeIdOf(marketId) != "100" {
		t.Fatal("the new administrator could not register the market")
	}
	SetAdmin(cross(cur), alice())
}
