package resolver

import (
	"strings"
	"testing"
)

// gno test runs the init of a package without a signer, so unsafe.OriginCaller()
// is empty there. gno runs init functions in file name order, so this one runs
// before the init of resolver.gno, and alice becomes the account that deployed
// the realm.
func init() {
	testing.SetOriginCaller(alice())
}

// TestOwnerAdministersRelayers covers the administration of the report path:
// the deploying account owns it from the start, a stranger can neither take the
// role nor change a relayer or the signature requirement, and a transfer moves
// the role to the new owner.
func TestOwnerAdministersRelayers(cur realm, t *testing.T) {
	resetRealm()
	if Owner() != alice() {
		t.Fatalf("owner after deployment: %s", Owner().String())
	}
	aliceKey := pubKeyForTest()
	bobKey := "1111111111111111111111111111111111111111111111111111111111111111"
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), aliceKey)
	SetRequireSignature(cross(cur), true)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "a stranger registers its own key", func() {
		RegisterRelayer(cross(cur), bob(), bobKey)
	})
	mustAbort(t, "a stranger replaces the key of a relayer", func() {
		RegisterRelayer(cross(cur), alice(), bobKey)
	})
	mustAbort(t, "a stranger revokes a relayer", func() {
		RevokeRelayer(cross(cur), alice())
	})
	mustAbort(t, "a stranger lifts the signature requirement", func() {
		SetRequireSignature(cross(cur), false)
	})
	mustAbort(t, "a stranger takes the role", func() {
		TransferOwnership(cross(cur), bob())
	})
	if Owner() != alice() || IsRelayer(bob()) || relayers.Get(alice().String()) != aliceKey || !requireSig {
		t.Fatal("a refused call changed the report path")
	}

	// The owner hands the role over, and the former owner loses it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	TransferOwnership(cross(cur), bob())
	mustAbort(t, "the former owner registers a relayer", func() {
		RegisterRelayer(cross(cur), alice(), bobKey)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	RegisterRelayer(cross(cur), bob(), bobKey)
	RevokeRelayer(cross(cur), alice())
	SetRequireSignature(cross(cur), false)
	if !IsRelayer(bob()) || IsRelayer(alice()) || requireSig {
		t.Fatal("the new owner could not administer the report path")
	}
	TransferOwnership(cross(cur), alice())
}

// TestOwnerRefusesInvalidAddresses covers the addresses the owner stores: a
// MsgCall passes an address argument as a string that nothing checks, and an
// owner or a relayer that is not a canonical address could never act. That
// includes the upper case spelling of an address, which passes address.IsValid.
func TestOwnerRefusesInvalidAddresses(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, next := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustAbort(t, "register the relayer "+next.String(), func() {
			RegisterRelayer(cross(cur), next, pubKeyForTest())
		})
		mustAbort(t, "hand the role to "+next.String(), func() {
			TransferOwnership(cross(cur), next)
		})
		if IsRelayer(next) {
			t.Fatalf("relayer %q was registered", next.String())
		}
	}
	if Owner() != alice() {
		t.Fatalf("owner: %s", Owner().String())
	}
}
