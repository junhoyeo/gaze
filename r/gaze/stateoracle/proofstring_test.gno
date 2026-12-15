package stateoracle

import (
	"fmt"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
)

// A MsgCall cannot pass a list, so the crossing entry points take each proof as
// one string: the hex nodes joined by commas, and the empty string for a proof
// with no nodes. These tests cover that form with the recorded public proofs.

func mustAbortWith(t *testing.T, label, want string, fn func()) {
	t.Helper()
	exc := revive(fn)
	if exc == nil {
		t.Fatalf("%s: expected an abort", label)
	}
	if msg := fmt.Sprintf("%v", exc); !strings.Contains(msg, want) {
		t.Fatalf("%s: aborted with %q, want %q", label, msg, want)
	}
}

func requireNodes(t *testing.T, proof string, want []string) {
	t.Helper()
	got := proofNodes(proof)
	if len(got) != len(want) {
		t.Fatalf("%q splits into %d nodes, want %d", proof, len(got), len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("%q: node %d is %q, want %q", proof, i, got[i], want[i])
		}
	}
}

// Every recorded proof splits back into its nodes in their order. The slot proof
// of EthereumAbsent has no nodes and travels as the empty string.
func TestProofNodesKeepsEveryRecordedProof(t *testing.T) {
	snapshots := []proofs.Snapshot{proofs.EthereumPairA, proofs.EthereumPairB, proofs.EthereumWETH,
		proofs.PolygonPool, proofs.EthereumAbsent, proofs.PolygonCTF}
	for _, s := range snapshots {
		for _, nodes := range append([][]string{s.AccountProof}, s.SlotProofs...) {
			requireNodes(t, proofString(nodes), nodes)
		}
	}
}

// The split cuts at every comma and changes nothing else, so an empty or a padded
// node reaches the verifier as it is.
func TestProofNodesSplitsAtEveryComma(t *testing.T) {
	requireNodes(t, "", nil)
	requireNodes(t, "0x80", []string{"0x80"})
	requireNodes(t, "0x01,0x02", []string{"0x01", "0x02"})
	requireNodes(t, "0x01,,0x02", []string{"0x01", "", "0x02"})
	requireNodes(t, ",0x01,", []string{"", "0x01", ""})
	requireNodes(t, "0x01, 0x02", []string{"0x01", " 0x02"})
	// A comma is one byte that no UTF-8 sequence contains, so the range loop
	// finds it next to a byte that is not valid UTF-8 too.
	requireNodes(t, "\xff,0x01", []string{"\xff", "0x01"})
}

// The recorded Polygon proof verifies as two strings. A string that is not the
// nodes joined by commas fails the proof, as a malformed list did, and caches
// nothing.
func TestVerifyAndStoreSlotTakesProofStrings(cur realm, t *testing.T) {
	registeredOracle(cur)
	polygonHeader(cur)
	snapshot := proofs.PolygonPool
	slot := snapshot.SlotKeys[0]
	accountNodes := snapshot.AccountProof
	storageNodes := snapshot.SlotProof(slot)
	account := proofString(accountNodes)
	storage := proofString(storageNodes)
	refused := []struct {
		label, account, storage string
	}{
		{"empty account proof", "", storage},
		{"empty storage proof", account, ""},
		{"first account node only", accountNodes[0], storage},
		{"first storage node only", account, storageNodes[0]},
		{"leading comma", "," + account, storage},
		{"empty node inside", account, storageNodes[0] + ",," + proofString(storageNodes[1:])},
		{"space after each comma", strings.Join(accountNodes, ", "), storage},
		{"semicolons", account, strings.Join(storageNodes, ";")},
		{"JSON list", account, `["` + strings.Join(storageNodes, `","`) + `"]`},
		{"non hex digit", account, storage[:len(storage)-1] + "g"},
	}
	for _, c := range refused {
		mustAbortWith(t, c.label, "PROOF", func() {
			VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot, c.account, c.storage)
		})
	}
	if SlotCount() != 0 {
		t.Fatal("a refused proof string cached a slot")
	}
	value := VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot, account, storage)
	if value.String() != "7411034958572527" || SlotCount() != 1 {
		t.Fatalf("the proof strings verified %s and cached %d slots", value.String(), SlotCount())
	}
}

// A state trie that holds one account is a single leaf, so the account proof is
// one node and its string has no comma. The account has no storage, so its
// storage root is the empty root and the proof of any slot is the empty string.
func TestSingleNodeAndEmptyProofStrings(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetRequireSignature(cross(cur), false)

	contract := "0x00000000000000000000000000000000000000aa"
	addr, _ := mpt.AddressBytes(contract)
	account := mpt.Encode(mpt.ListItem(
		mpt.StrItem([]byte{1}),
		mpt.StrItem(nil),
		mpt.StrItem(mpt.EmptyRoot()),
		mpt.StrItem(mpt.Keccak(nil)),
	))
	leaf := mpt.Encode(mpt.ListItem(
		mpt.StrItem(mpt.EncodePath(mpt.ToNibbles(mpt.Keccak(addr)), true)),
		mpt.StrItem(account),
	))
	SubmitHeader(cross(cur), 5, 1, 1700000000, mpt.BytesToHex(mpt.Keccak(leaf)), "")

	value := VerifyAndStoreSlot(cross(cur), 5, 1, contract, "0x0", mpt.BytesToHex(leaf), "")
	if !value.IsZero() || SlotCount() != 1 {
		t.Fatalf("the single node proof verified %s and cached %d slots", value.String(), SlotCount())
	}
	// The empty string proves nothing about a trie that holds an account.
	mustAbortWith(t, "empty account proof", "PROOF", func() {
		VerifyAndStoreSlot(cross(cur), 5, 1, contract, "0x1", "", "")
	})
}
