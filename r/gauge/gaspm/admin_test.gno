package gaspm

import (
	"strings"
	"testing"

	"gno.land/p/gauge/math"
)

// gno test runs the init of a package without a signer, so unsafe.OriginCaller()
// is empty there. gno runs init functions in file name order, so this one runs
// before the init of gaspm.gno, and alice becomes the account that deployed the
// factory.
func init() {
	testing.SetOriginCaller(alice())
}

// TestDeployerOwnsTheFactory covers the ownership of the factory: the deploying
// account owns it without any further call, a stranger can neither take it nor
// add a reporter or change a setting, and a transfer moves the role to the new
// owner.
func TestDeployerOwnsTheFactory(cur realm, t *testing.T) {
	resetRealm()
	if Owner() != alice() {
		t.Fatalf("owner after deployment: %s", Owner().String())
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "a stranger adds a reporter", func() {
		AddReporter(cross(cur), bob())
	})
	mustAbort(t, "a stranger sets the creation reward", func() {
		SetReward(cross(cur), math.I64(100), 60)
	})
	mustAbort(t, "a stranger restricts creation", func() {
		SetPublicCreation(cross(cur), false)
	})
	mustAbort(t, "a stranger sets the observation reward", func() {
		SetObservationReward(cross(cur), math.I64(1))
	})
	mustAbort(t, "a stranger withdraws", func() {
		Withdraw(cross(cur), bob(), math.I64(1))
	})
	mustAbort(t, "a stranger takes the factory", func() {
		TransferOwnership(cross(cur), bob())
	})
	if Owner() != alice() || IsReporter(bob()) || !PublicCreation() {
		t.Fatal("a refused call changed the factory")
	}

	// The owner hands the factory over, and the former owner loses it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	TransferOwnership(cross(cur), bob())
	mustAbort(t, "the former owner adds a reporter", func() {
		AddReporter(cross(cur), alice())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	AddReporter(cross(cur), bob())
	if !IsReporter(bob()) || IsReporter(alice()) {
		t.Fatal("the new owner could not add a reporter")
	}
	TransferOwnership(cross(cur), alice())
}

// TestOwnerRefusesInvalidAddresses covers the addresses the owner stores: a
// MsgCall passes an address argument as a string that nothing checks, and an
// owner or a reporter that is not a canonical address could never act. That
// includes the upper case spelling of an address, which passes address.IsValid.
func TestOwnerRefusesInvalidAddresses(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, next := range []address{"", "ugnot", "g1alice0000000000000000000000000000000000",
		address(strings.ToUpper(alice().String()))} {
		mustAbort(t, "add the reporter "+next.String(), func() {
			AddReporter(cross(cur), next)
		})
		mustAbort(t, "hand the factory to "+next.String(), func() {
			TransferOwnership(cross(cur), next)
		})
		if IsReporter(next) {
			t.Fatalf("reporter %q was added", next.String())
		}
	}
	if Owner() != alice() {
		t.Fatalf("owner: %s", Owner().String())
	}
}

// TestOwnerRemovesAReporter covers the reporter set: only the owner removes a
// reporter, and a removed reporter can no longer record an observation. Before
// RemoveReporter, a reporter could never be removed.
func TestOwnerRemovesAReporter(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddReporter(cross(cur), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	Update(cross(cur), math.I64(100))
	mustAbort(t, "a reporter removes a reporter", func() {
		RemoveReporter(cross(cur), bob())
	})

	testing.SetRealm(testing.NewUserRealm(alice()))
	RemoveReporter(cross(cur), bob())
	if IsReporter(bob()) {
		t.Fatal("the reporter was not removed")
	}
	mustAbort(t, "the owner removes an unknown reporter", func() {
		RemoveReporter(cross(cur), bob())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SkipHeights(1)
	mustAbort(t, "a removed reporter records an observation", func() {
		Update(cross(cur), math.I64(999_999))
	})
	if Current().String() != "100" {
		t.Fatalf("current value: %s", Current().String())
	}
}
