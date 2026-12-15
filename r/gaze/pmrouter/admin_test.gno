package pmrouter

import (
	"strings"
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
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

// TestSetAdminRefusesInvalidAddress covers the handover of the role: a MsgCall
// passes an address argument as a string that nothing checks, and a role handed
// to a string that is not a canonical address could never be used or handed
// back. That includes the upper case spelling of the administrator's own
// address, which passes address.IsValid.
func TestSetAdminRefusesInvalidAddress(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, next := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustAbort(t, "hand the role to "+next.String(), func() {
			SetAdmin(cross(cur), next)
		})
	}
	if Admin() != alice() {
		t.Fatalf("admin: %s", Admin().String())
	}
}
