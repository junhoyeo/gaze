// Ported from the ERC6909 behavior of PAMM.sol and PM.sol.
package ledger

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

const id = "aa11"

func alice() address {
	return address("g1alice0000000000000000000000000000000000")
}

func bob() address {
	return address("g1bob000000000000000000000000000000000000")
}

func carol() address {
	return address("g1carol000000000000000000000000000000000000")
}

func TestMintBurnSupply(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(100))
	l.Mint(alice(), id, math.I64(50))
	if l.BalanceOf(alice(), id).String() != "150" {
		t.Fatalf("balance: %s", l.BalanceOf(alice(), id).String())
	}
	if l.TotalSupply(id).String() != "150" {
		t.Fatalf("supply: %s", l.TotalSupply(id).String())
	}
	l.Burn(alice(), id, math.I64(150))
	if !l.BalanceOf(alice(), id).IsZero() || !l.TotalSupply(id).IsZero() {
		t.Fatal("burn did not clear the ledger")
	}
	if l.SupplyCount() != 0 {
		t.Fatal("empty supply should be removed")
	}
}

func TestBurnAboveBalancePanics(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(10))
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected panic")
		}
	}()
	l.Burn(alice(), id, math.I64(11))
}

func TestTransfer(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(100))
	l.Transfer(alice(), bob(), id, math.I64(40))
	if l.BalanceOf(bob(), id).String() != "40" {
		t.Fatalf("bob: %s", l.BalanceOf(bob(), id).String())
	}
	if l.BalanceOf(alice(), id).String() != "60" {
		t.Fatalf("alice: %s", l.BalanceOf(alice(), id).String())
	}
	if l.TotalSupply(id).String() != "100" {
		t.Fatal("transfer changed the supply")
	}
}

func TestTransferAboveBalancePanics(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(10))
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected panic")
		}
	}()
	l.Transfer(alice(), bob(), id, math.I64(11))
}

func TestAllowanceSpendsDown(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(100))
	l.Approve(alice(), bob(), id, math.I64(30))
	l.TransferFrom(bob(), alice(), carol(), id, math.I64(20))
	if l.BalanceOf(carol(), id).String() != "20" {
		t.Fatalf("carol: %s", l.BalanceOf(carol(), id).String())
	}
	if l.Allowance(alice(), bob(), id).String() != "10" {
		t.Fatalf("allowance: %s", l.Allowance(alice(), bob(), id).String())
	}
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected panic on exhausted allowance")
		}
	}()
	l.TransferFrom(bob(), alice(), carol(), id, math.I64(11))
}

func TestInfiniteAllowanceNotDecremented(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(100))
	max := new(uint256.Uint).SetAllOne()
	l.Approve(alice(), bob(), id, max)
	l.TransferFrom(bob(), alice(), carol(), id, math.I64(50))
	if !l.Allowance(alice(), bob(), id).Eq(max) {
		t.Fatal("infinite allowance was decremented")
	}
}

func TestOperatorMovesAnyId(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), "aa11", math.I64(10))
	l.Mint(alice(), "bb22", math.I64(20))
	l.SetOperator(alice(), bob(), true)
	if !l.IsOperator(alice(), bob()) {
		t.Fatal("operator not set")
	}
	l.TransferFrom(bob(), alice(), carol(), "bb22", math.I64(20))
	if l.BalanceOf(carol(), "bb22").String() != "20" {
		t.Fatalf("carol: %s", l.BalanceOf(carol(), "bb22").String())
	}
	l.SetOperator(alice(), bob(), false)
	if l.IsOperator(alice(), bob()) {
		t.Fatal("operator not revoked")
	}
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected panic for revoked operator")
		}
	}()
	l.TransferFrom(bob(), alice(), carol(), "aa11", math.I64(1))
}

func TestUnauthorizedSpenderPanics(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(10))
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected panic")
		}
	}()
	l.TransferFrom(carol(), alice(), carol(), id, math.I64(1))
}

func TestSelfTransferIsNoop(t *testing.T) {
	l := NewLedger()
	l.Mint(alice(), id, math.I64(10))
	l.Transfer(alice(), alice(), id, math.I64(10))
	if l.BalanceOf(alice(), id).String() != "10" {
		t.Fatal("self transfer changed the balance")
	}
}

func TestIdsAreBounded(t *testing.T) {
	l := NewLedger()
	for i := 0; i < 5; i++ {
		l.Mint(alice(), KeyIndex(i), math.I64(1))
	}
	if len(l.Ids(3)) != 3 {
		t.Fatal("limit not respected")
	}
	if len(l.Ids(10)) != 5 {
		t.Fatal("wrong id count")
	}
	if l.BalanceCount() != 5 {
		t.Fatalf("balance count: %d", l.BalanceCount())
	}
}
