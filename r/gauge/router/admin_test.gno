package router

import (
	"strings"
	"testing"
)

// gno test runs the init of a package without a signer, so unsafe.OriginCaller()
// is empty there. gno runs init functions in file name order, so this one runs
// before the init of settlement.gno, and alice becomes the account that deployed
// the realm.
func init() {
	testing.SetOriginCaller(alice())
}

// TestDeployerIsTheTreasury covers the treasury role: the deploying account is
// the treasury without any further call, a stranger cannot name another
// treasury, and the treasury hands the role over and then loses it.
func TestDeployerIsTheTreasury(cur realm, t *testing.T) {
	if Treasury() != alice() {
		t.Fatalf("treasury after deployment: %s", Treasury().String())
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "a stranger names itself the treasury", func() {
		SetTreasury(cross(cur), bob())
	})
	if Treasury() != alice() {
		t.Fatal("a refused call changed the treasury")
	}

	// The treasury hands the role over, and the former treasury loses it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetTreasury(cross(cur), bob())
	mustAbort(t, "the former treasury names another account", func() {
		SetTreasury(cross(cur), alice())
	})
	if Treasury() != bob() {
		t.Fatalf("treasury after the handover: %s", Treasury().String())
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	SetTreasury(cross(cur), alice())
}

// TestSetTreasuryRefusesInvalidAddress covers the handover of the role: a
// MsgCall passes an address argument as a string that nothing checks, and a
// treasury that is not a canonical address could never name another account.
// That includes the upper case spelling of the treasury's own address, which
// passes address.IsValid. SetTreasury used to refuse only the empty address.
func TestSetTreasuryRefusesInvalidAddress(cur realm, t *testing.T) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, next := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustAbort(t, "hand the role to "+next.String(), func() {
			SetTreasury(cross(cur), next)
		})
	}
	if Treasury() != alice() {
		t.Fatalf("treasury: %s", Treasury().String())
	}
}
