package shares

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
)

func alice() address {
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
}

func mintAsPamm(cur realm, to address, id string, amount int64) {
	// The test package is the ledger realm, so the realm path check can only be
	// satisfied by impersonating a minter realm.
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), to, id, math.I64(amount))
}

func TestMintRequiresMinterRealm(cur realm, t *testing.T) {
	id := "mint-guard"
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginCaller(alice())
	if exc := revive(func() { Mint(cross(cur), alice(), id, math.I64(1)) }); exc == nil {
		t.Fatal("a user realm must not mint")
	}
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), alice(), id, math.I64(10))
	if BalanceOf(alice(), id).String() != "10" {
		t.Fatalf("balance: %s", BalanceOf(alice(), id).String())
	}
	if TotalSupply(id).String() != "10" {
		t.Fatalf("supply: %s", TotalSupply(id).String())
	}
}

func TestBurnRequiresMinterRealm(cur realm, t *testing.T) {
	id := "burn-guard"
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), alice(), id, math.I64(10))
	testing.SetRealm(testing.NewUserRealm(alice()))
	if exc := revive(func() { Burn(cross(cur), alice(), id, math.I64(10)) }); exc == nil {
		t.Fatal("a user realm must not burn")
	}
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Burn(cross(cur), alice(), id, math.I64(4))
	if BalanceOf(alice(), id).String() != "6" {
		t.Fatalf("balance after burn: %s", BalanceOf(alice(), id).String())
	}
}

func TestUserTransfersOwnShares(cur realm, t *testing.T) {
	id := "user-transfer"
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), alice(), id, math.I64(100))

	testing.SetRealm(testing.NewUserRealm(alice()))
	Transfer(cross(cur), bob(), id, 40)
	if BalanceOf(bob(), id).String() != "40" {
		t.Fatalf("bob: %s", BalanceOf(bob(), id).String())
	}
	if BalanceOf(alice(), id).String() != "60" {
		t.Fatalf("alice: %s", BalanceOf(alice(), id).String())
	}
}

func TestOperatorAndAllowance(cur realm, t *testing.T) {
	id := "operator"
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), alice(), id, math.I64(100))

	testing.SetRealm(testing.NewUserRealm(alice()))
	SetOperator(cross(cur), bob(), true)
	if !IsOperator(alice(), bob()) {
		t.Fatal("operator not recorded")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	TransferFrom(cross(cur), alice(), bob(), id, 25)
	if BalanceOf(bob(), id).String() != "25" {
		t.Fatalf("bob: %s", BalanceOf(bob(), id).String())
	}

	// An allowance without an operator must be spent down.
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetOperator(cross(cur), bob(), false)
	Approve(cross(cur), bob(), id, "10")
	testing.SetRealm(testing.NewUserRealm(bob()))
	TransferFrom(cross(cur), alice(), bob(), id, 10)
	if Allowance(alice(), bob(), id).String() != "0" {
		t.Fatalf("allowance: %s", Allowance(alice(), bob(), id).String())
	}
	if exc := revive(func() {
		TransferFrom(cross(cur), alice(), bob(), id, 1)
	}); exc == nil {
		t.Fatal("spending beyond allowance must abort")
	}
}

func TestWalletAllowanceRangeAndRevocation(cur realm, t *testing.T) {
	id := "wallet-allowance"
	mintAsPamm(cur, alice(), id, 10)
	maximum := new(uint256.Uint).SetAllOne()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Approve(cross(cur), bob(), id, maximum.String())
	testing.SetRealm(testing.NewUserRealm(bob()))
	TransferFrom(cross(cur), alice(), bob(), id, 3)
	if !Allowance(alice(), bob(), id).Eq(maximum) || BalanceOf(bob(), id).String() != "3" {
		t.Fatal("unlimited allowance was not preserved across the transfer")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	Approve(cross(cur), bob(), id, "0")
	if !Allowance(alice(), bob(), id).IsZero() {
		t.Fatal("revocation left a positive allowance")
	}
}

func TestWalletRejectsInvalidShareArguments(cur realm, t *testing.T) {
	id := "wallet-inputs"
	mintAsPamm(cur, alice(), id, 5)
	for i, call := range []func(){
		func() { Transfer(cross(cur), alice(), id, -1) },
		func() { Transfer(cross(cur), address(""), id, 2) },
		func() { TransferFrom(cross(cur), alice(), bob(), id, -1) },
		func() { Approve(cross(cur), bob(), id, "-5") },
		func() { Approve(cross(cur), address("invalid"), id, "1") },
		func() { SetOperator(cross(cur), address(""), true) },
	} {
		testing.SetRealm(testing.NewUserRealm(alice()))
		if exc := revive(call); exc == nil {
			t.Fatalf("invalid share call %d succeeded", i)
		}
	}
	if BalanceOf(alice(), id).String() != "5" || !Allowance(alice(), bob(), id).IsZero() {
		t.Fatal("invalid arguments changed the balance or allowance")
	}
}

func TestMoveRequiresMinter(cur realm, t *testing.T) {
	id := "move-guard"
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), alice(), id, math.I64(10))
	testing.SetRealm(testing.NewUserRealm(alice()))
	if exc := revive(func() { Move(cross(cur), alice(), bob(), id, math.I64(10)) }); exc == nil {
		t.Fatal("a user realm must not move custody")
	}
	testing.SetRealm(testing.NewCodeRealm(RouterPath))
	Move(cross(cur), alice(), bob(), id, math.I64(10))
	if BalanceOf(bob(), id).String() != "10" {
		t.Fatalf("bob: %s", BalanceOf(bob(), id).String())
	}
}

// The first realm that mints an id is its issuer. pm once derived the ids of a
// pamm market and sold those shares at par from its own pot while pamm paid
// winnings for them, so no other minter realm may mint or burn an id, and only
// a custodian may move it.
func TestOnlyTheIssuerMintsOrBurnsAnId(cur realm, t *testing.T) {
	id := "issuer-guard"
	mintAsPamm(cur, alice(), id, 10)
	testing.SetRealm(testing.NewCodeRealm(PmPath))
	if exc := revive(func() { Mint(cross(cur), bob(), id, math.I64(5)) }); exc == nil {
		t.Fatal("pm minted an id that pamm issued")
	}
	if exc := revive(func() { Burn(cross(cur), alice(), id, math.I64(5)) }); exc == nil {
		t.Fatal("pm burned an id that pamm issued")
	}
	if exc := revive(func() { Move(cross(cur), alice(), bob(), id, math.I64(5)) }); exc == nil {
		t.Fatal("pm moved an id that pamm issued")
	}

	// A custodian moves the id but cannot mint it, and pamm still mints and burns it.
	testing.SetRealm(testing.NewCodeRealm(AmmPath))
	Move(cross(cur), alice(), bob(), id, math.I64(4))
	if exc := revive(func() { Mint(cross(cur), bob(), id, math.I64(1)) }); exc == nil {
		t.Fatal("the AMM minted an id that pamm issued")
	}
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Burn(cross(cur), bob(), id, math.I64(4))
	Mint(cross(cur), bob(), id, math.I64(1))
	if TotalSupply(id).String() != "7" || BalanceOf(alice(), id).String() != "6" ||
		BalanceOf(bob(), id).String() != "1" {
		t.Fatalf("supply %s, alice %s, bob %s", TotalSupply(id).String(),
			BalanceOf(alice(), id).String(), BalanceOf(bob(), id).String())
	}
	if IssuerOf(id) != PammPath || IssuerOf("never-minted") != "" {
		t.Fatalf("issuer: %q", IssuerOf(id))
	}
}

func TestRenderShowsSupply(cur realm, t *testing.T) {
	id := "render-id"
	testing.SetRealm(testing.NewCodeRealm(PammPath))
	Mint(cross(cur), alice(), id, math.I64(7))
	out := Render("")
	if out == "" {
		t.Fatal("empty render")
	}
	if Render("total/"+id) != "7\n" {
		t.Fatalf("total render: %s", Render("total/"+id))
	}
	if !uint256.Zero().IsZero() {
		t.Fatal("unreachable")
	}
}
