package stateoracle

import (
	"strings"
	"testing"
)

// gno test runs the init of a package without a signer, so unsafe.OriginCaller()
// is empty there. gno runs init functions in file name order, so this one runs
// before the init of stateoracle.gno, and alice becomes the account that
// deployed the registry.
func init() {
	testing.SetOriginCaller(alice())
}

// TestDeployerOwnsTheRegistry covers the ownership of the registry: the
// deploying account owns it without any further call, a stranger can neither
// take it nor change the relayers or the attestation policy, and a transfer
// moves the role to the new owner.
func TestDeployerOwnsTheRegistry(cur realm, t *testing.T) {
	resetRealm()
	if Owner() != alice() {
		t.Fatalf("owner after deployment: %s", Owner().String())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), bob(), relayerPubKey)

	testing.SetRealm(testing.NewUserRealm(carol()))
	mustAbort(t, "a stranger registers a relayer", func() {
		RegisterRelayer(cross(cur), carol(), secondPubKey)
	})
	mustAbort(t, "a stranger revokes a relayer", func() {
		RevokeRelayer(cross(cur), bob())
	})
	mustAbort(t, "a stranger lifts the signature requirement", func() {
		SetRequireSignature(cross(cur), false)
	})
	mustAbort(t, "a stranger sets the threshold", func() {
		SetThreshold(cross(cur), 1)
	})
	mustAbort(t, "a stranger takes the registry", func() {
		TransferOwnership(cross(cur), carol())
	})
	if Owner() != alice() || IsRelayer(carol()) || !IsRelayer(bob()) || !RequireSignature() {
		t.Fatal("a refused call changed the registry")
	}

	// The owner hands the registry over, and the former owner loses it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	TransferOwnership(cross(cur), carol())
	mustAbort(t, "the former owner registers a relayer", func() {
		RegisterRelayer(cross(cur), alice(), secondPubKey)
	})
	testing.SetRealm(testing.NewUserRealm(carol()))
	RegisterRelayer(cross(cur), carol(), secondPubKey)
	RevokeRelayer(cross(cur), bob())
	if !IsRelayer(carol()) || IsRelayer(bob()) {
		t.Fatal("the new owner could not change the relayers")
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
			RegisterRelayer(cross(cur), next, relayerPubKey)
		})
		mustAbort(t, "hand the registry to "+next.String(), func() {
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
