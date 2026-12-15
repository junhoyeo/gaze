package pamm

import (
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
)

// gno test runs the init of a package without a signer, so unsafe.OriginCaller()
// is empty there. gno runs init functions in file name order, so this one runs
// before the init of feeconfig.gno, and alice becomes the account that deployed
// the realm.
func init() {
	testing.SetOriginCaller(alice())
}

// TestDeployerAdministersFees covers the fee administrator role: the deploying
// account holds it without any further call, a stranger can neither take it nor
// change a fee policy, and a handover moves the role to the new administrator.
func TestDeployerAdministersFees(cur realm, t *testing.T) {
	resetRealm()
	if FeeAdmin() != alice() {
		t.Fatalf("fee admin after deployment: %s", FeeAdmin().String())
	}
	cfg := feehook.DefaultConfig()
	cfg.MaxFeeBps = 500
	cfg.FeeCapBps = 900

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustFatal(t, "a stranger sets the default policy", func() {
		SetDefaultFeeConfig(cross(cur), cfg)
	})
	mustFatal(t, "a stranger sets a market policy", func() {
		SetMarketFeeConfig(cross(cur), "any", cfg)
	})
	mustFatal(t, "a stranger clears a market policy", func() {
		ClearMarketFeeConfig(cross(cur), "any")
	})
	mustFatal(t, "a stranger moves a launch window", func() {
		AdjustBootstrapStart(cross(cur), "any", "30", 0)
	})
	mustFatal(t, "a stranger takes the role", func() {
		SetFeeAdmin(cross(cur), bob())
	})
	if FeeAdmin() != alice() || GetDefaultFeeConfig().MaxFeeBps != feehook.DefaultConfig().MaxFeeBps {
		t.Fatal("a refused call changed the fee policy")
	}

	// The administrator hands the role over, and the former one loses it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetFeeAdmin(cross(cur), bob())
	mustFatal(t, "the former administrator sets the default policy", func() {
		SetDefaultFeeConfig(cross(cur), cfg)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	SetDefaultFeeConfig(cross(cur), cfg)
	if GetDefaultFeeConfig().MaxFeeBps != 500 {
		t.Fatal("the new administrator could not set the policy")
	}
	SetFeeAdmin(cross(cur), alice())
}

// TestSetFeeAdminRefusesInvalidAddress covers the handover of the role: a MsgCall
// passes an address argument as a string that nothing checks, and a role handed
// to a string that is not a canonical address could never be used or handed
// back. That includes the upper case spelling of the administrator's own
// address, which passes address.IsValid.
func TestSetFeeAdminRefusesInvalidAddress(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, next := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustFatal(t, "hand the role to "+next.String(), func() {
			SetFeeAdmin(cross(cur), next)
		})
	}
	if FeeAdmin() != alice() {
		t.Fatalf("fee admin: %s", FeeAdmin().String())
	}
}
