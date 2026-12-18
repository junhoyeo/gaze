package payoutresolver

import (
	"chain"
	"fmt"
	"strings"
	"testing"
	"time"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
)

// proofs.PolygonCTF stores consecutive numerator/denominator pairs for these
// three conditions, in order: [1, 0], [0, 1], and not yet reported.
const (
	yesCondition  = "0xe51e725d61e0c9975386b8c024c12274ebe2441f750e4ab9d754d8251db36e85"
	noCondition   = "0x3205d60e28b79e3b7194465c9357f4c164879d66ceccc735306efbf9097cf722"
	openCondition = "0x6fefc0438c7598b23531457c8c60541990d0786bd4bd9dfc3eabc8d95c291092"
	fullPayout    = "1000000000000000000"
)

func realmAddress() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/payoutresolver")
}

// A disposable test relayer signed stateoracle.HeaderPayload for the captured
// header. Exercise the default attestation policy, even in the local test VM.
func submitHeader(cur realm) {
	const pubKey = "dd7fee7bab4c17dd6ec5f015784733e23d1fe9510672e5f50cdc44cf5dc6df3c"
	const signature = "1820f6ab3bf22407a498bafda925afdbb96b29cab9c2634c4d01cb79954bfd11ced1d9bd997f965b27491c0b2008f8cf9984c033d953a25b11aafa488a0c8805"
	ctf := proofs.PolygonCTF
	relayer := testutils.TestAddress("ctf-relayer")
	testing.SetRealm(testing.NewUserRealm(stateoracle.Owner()))
	stateoracle.RegisterRelayer(cross(cur), relayer, pubKey)
	testing.SetRealm(testing.NewUserRealm(relayer))
	stateoracle.SubmitHeader(cross(cur), ctf.ChainId, ctf.BlockNumber, ctf.Timestamp, ctf.StateRoot, signature)
}

func slotProof(i int) string {
	ctf := proofs.PolygonCTF
	return strings.Join(ctf.SlotProof(ctf.SlotKeys[i]), ",")
}

func settle(cur realm, id string, firstSlot int) bool {
	ctf := proofs.PolygonCTF
	return ResolvePayoutFromStateOracle(cross(cur), id, ctf.BlockNumber, strings.Join(ctf.AccountProof, ","),
		slotProof(firstSlot), slotProof(firstSlot+1))
}

func mustAbort(t *testing.T, want string, fn func()) {
	t.Helper()
	exc := revive(fn)
	if exc == nil || !strings.Contains(fmt.Sprintf("%v", exc), want) {
		t.Fatalf("expected abort containing %q, got %v", want, exc)
	}
}

func assertPending(t *testing.T, id string, closeAt int64) {
	t.Helper()
	c, ok := ConditionOf(id)
	m := pamm.MarketInfo(id)
	if !ok || c.Settled || c.Outcome || c.BlockNumber != 0 || c.Numerator != "" || c.Denominator != "" ||
		m.Resolved || m.Close != closeAt {
		t.Fatalf("market %s closed or recorded a payout without a valid report", id)
	}
}

func TestEmptyRoutedMarketAndIdentity(cur realm, t *testing.T) {
	alice := testutils.TestAddress("alice")
	bob := testutils.TestAddress("bob")
	testing.SetRealm(testing.NewUserRealm(alice))
	block := proofs.PolygonCTF.BlockNumber
	closeAt := time.Now().Unix() + 7200
	const question = "Mirror this condition?"
	id, noId := CreatePayoutMarket(cross(cur), question, yesCondition, block, fullPayout, closeAt, true)
	m := pamm.MarketInfo(id)
	if m.Id != id || m.NoId != noId || noId != pamm.GetNoId(id) || m.Creator != realmAddress() ||
		m.Resolver != realmAddress() || m.Collateral != "ugnot" || !m.CanClose ||
		!strings.HasPrefix(m.Description, question) || !strings.Contains(m.Description, yesCondition) ||
		!strings.Contains(m.Description, alice.String()) {
		t.Fatal("unexpected market identity or description")
	}
	if !router.IsBootstrapped(id) || !pmrouter.IsRegistered(id) || router.FeeIdOf(id) != "30" || pmrouter.FeeIdOf(id) != "30" {
		t.Fatal("creation did not register both routers at the fixed fee tier")
	}
	_, _, _, poolId := pamm.PoolKey(id, "30")
	r0, r1 := amm.Reserves(poolId)
	if amm.MarketIdOf(poolId) != id || !r0.IsZero() || !r1.IsZero() || !m.CollateralLocked.IsZero() ||
		!m.YesSupply.IsZero() || !m.NoSupply.IsZero() {
		t.Fatal("the bootstrap must create an empty pool without minting shares")
	}
	c, ok := ConditionOf(id)
	if !ok || c.MarketId != id || c.Requester != alice.String() || c.ConditionId != yesCondition ||
		c.BlockNumberMin != block || c.Threshold != fullPayout {
		t.Fatalf("wrong payout binding: %v", c)
	}
	assertPending(t, id, closeAt)

	// Changing settlement parameters cannot overwrite the same identity.
	mustAbort(t, "market exists", func() {
		CreatePayoutMarket(cross(cur), question, yesCondition, block+1, "1", closeAt+1, false)
	})
	other, _ := CreatePayoutMarket(cross(cur), question, noCondition, block, "1", closeAt, true)
	testing.SetRealm(testing.NewUserRealm(bob))
	another, _ := CreatePayoutMarket(cross(cur), question, yesCondition, block, "1", closeAt, true)
	original, _ := ConditionOf(id)
	second, _ := ConditionOf(other)
	third, _ := ConditionOf(another)
	if id == other || id == another || other == another || original != c || second.ConditionId != noCondition ||
		third.Requester != bob.String() {
		t.Fatal("different requesters and conditions must remain independent")
	}
}

func TestInvalidCreationLeavesNoMarket(cur realm, t *testing.T) {
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("alice")))
	block := proofs.PolygonCTF.BlockNumber
	now := time.Now().Unix()
	beforeMarkets, beforePools := pamm.MarketCount(), amm.PoolCount()
	invalid := func(label, condition string, minimum uint64, threshold string, closeAt int64) {
		mustAbort(t, "VALIDATION", func() {
			CreatePayoutMarket(cross(cur), label, condition, minimum, threshold, closeAt, true)
		})
	}
	for _, threshold := range []string{"", "0", "-1", "01", "0.5", "1000000000000000001"} {
		invalid("Invalid threshold", yesCondition, block, threshold, now+60)
	}
	for _, condition := range []string{yesCondition[2:], "0x1234", "0xE" + yesCondition[3:], "0xg" + yesCondition[3:]} {
		invalid("Invalid condition", condition, block, "1", now+60)
	}
	invalid("  ", yesCondition, block, "1", now+60)
	invalid("No minimum", yesCondition, 0, "1", now+60)
	invalid("Already closed", yesCondition, block, "1", now)
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin("ugnot", 1)))
	mustAbort(t, "TRANSFER", func() {
		CreatePayoutMarket(cross(cur), "Paid creation", yesCondition, block, "1", now+60, true)
	})
	testing.SetOriginSend(chain.NewCoins())
	if pamm.MarketCount() != beforeMarkets || amm.PoolCount() != beforePools {
		t.Fatal("failed creation left a market or pool behind")
	}
}

func TestProofSettlesEarlyAndOnlyOnce(cur realm, t *testing.T) {
	submitHeader(cur)
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("alice")))
	block := proofs.PolygonCTF.BlockNumber
	now := time.Now().Unix()
	id, _ := CreatePayoutMarket(cross(cur), "Full payout", yesCondition, block-1, fullPayout, now+60, true)
	// A caller other than the requester can submit the proof, not choose the outcome.
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("bob")))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin("ugnot", 1)))
	mustAbort(t, "TRANSFER", func() { settle(cur, id, 0) })
	testing.SetOriginSend(chain.NewCoins())
	assertPending(t, id, now+60)
	if pending := Render(id); !strings.Contains(pending, "Not settled") || !strings.Contains(pending, yesCondition) ||
		!strings.Contains(pending, proofs.PolygonCTF.Account) {
		t.Fatalf("missing pending rule: %s", pending)
	}
	if !settle(cur, id, 0) {
		t.Fatal("a full payout must meet the inclusive 1e18 threshold")
	}
	c, ok := ConditionOf(id)
	m := pamm.MarketInfo(id)
	if !ok || !c.Settled || !c.Outcome || c.Numerator != "1" || c.Denominator != "1" ||
		c.BlockNumberMin != block-1 || c.BlockNumber != block || !m.Resolved || !m.Outcome || m.Close != now {
		t.Fatalf("YES settlement did not propagate: %v", c)
	}
	if settled := Render(id); !strings.Contains(settled, "Settled **YES**") || !strings.Contains(settled, "1/1") ||
		strings.Contains(settled, "Not settled") {
		t.Fatalf("missing settlement: %s", settled)
	}
	mustAbort(t, "already settled", func() { settle(cur, id, 0) })
}

func TestSplitPayoutThreshold(t *testing.T) {
	one, two := math.I64(1), math.I64(2)
	const half = 500_000_000_000_000_000
	if !meetsThreshold(one, two, math.I64(half)) || meetsThreshold(one, two, math.I64(half+1)) ||
		meetsThreshold(one, two, math.Q()) {
		t.Fatal("split payouts must respect the inclusive threshold")
	}
}

func TestFixedCloseAndNoPayout(cur realm, t *testing.T) {
	submitHeader(cur)
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("alice")))
	block := proofs.PolygonCTF.BlockNumber
	closeAt := time.Now().Unix() + 60
	id, _ := CreatePayoutMarket(cross(cur), "Fixed close", noCondition, block, "1", closeAt, false)
	mustAbort(t, "TIMING", func() { settle(cur, id, 2) })
	assertPending(t, id, closeAt)
	ctx := testing.GetContext()
	testing.SetContext(testing.Context{Height: ctx.Height + 1, Time: time.Unix(closeAt, 0)})
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("bob")))
	if settle(cur, id, 2) {
		t.Fatal("a zero payout cannot reach even the lowest allowed threshold")
	}
	c, ok := ConditionOf(id)
	m := pamm.MarketInfo(id)
	if !ok || !c.Settled || c.Outcome || c.Numerator != "0" || c.Denominator != "1" ||
		c.BlockNumber != block || !m.Resolved || m.Outcome || m.Close != closeAt {
		t.Fatalf("NO settlement did not propagate: %v", c)
	}
	mustAbort(t, "already settled", func() { settle(cur, id, 2) })
}

func TestRejectUnreportedAndMismatchedProofs(cur realm, t *testing.T) {
	submitHeader(cur)
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("alice")))
	ctf := proofs.PolygonCTF
	account := strings.Join(ctf.AccountProof, ",")
	closeAt := time.Now().Unix() + 7200
	open, _ := CreatePayoutMarket(cross(cur), "Unreported", openCondition, ctf.BlockNumber, "1", closeAt, true)
	mustAbort(t, "no reported payout", func() { settle(cur, open, 4) })
	mustAbort(t, "PROOF", func() {
		// Borrow a nonzero denominator from the reported YES condition.
		ResolvePayoutFromStateOracle(cross(cur), open, ctf.BlockNumber, account, slotProof(4), slotProof(1))
	})
	assertPending(t, open, closeAt)

	id, _ := CreatePayoutMarket(cross(cur), "Mismatched", yesCondition, ctf.BlockNumber, "1", closeAt, true)
	mustAbort(t, "PROOF", func() {
		// The denominator really does belong to this condition, but the numerator does not.
		ResolvePayoutFromStateOracle(cross(cur), id, ctf.BlockNumber, account, slotProof(2), slotProof(1))
	})
	mustAbort(t, "PROOF", func() {
		wrongAccount := strings.Join(proofs.PolygonPool.AccountProof, ",")
		ResolvePayoutFromStateOracle(cross(cur), id, ctf.BlockNumber, wrongAccount, slotProof(0), slotProof(1))
	})
	mustAbort(t, "NOT_FOUND", func() {
		ResolvePayoutFromStateOracle(cross(cur), id, ctf.BlockNumber+1, account, slotProof(0), slotProof(1))
	})
	assertPending(t, id, closeAt)

	// The header is registered and the proofs are valid, but not for this minimum.
	later, _ := CreatePayoutMarket(cross(cur), "Later block", yesCondition, ctf.BlockNumber+1, "1", closeAt, true)
	mustAbort(t, "TIMING", func() { settle(cur, later, 0) })
	if !settle(cur, id, 0) {
		t.Fatal("bad proofs prevented a later valid proof")
	}
	assertPending(t, later, closeAt)
	assertPending(t, open, closeAt)
}

func TestUnboundRoutedMarketCannotSettle(cur realm, t *testing.T) {
	submitHeader(cur)
	testing.SetRealm(testing.NewUserRealm(testutils.TestAddress("alice")))
	closeAt := time.Now().Unix() + 7200
	id, _ := router.BootstrapMarket(cross(cur), "Unbound", realmAddress(), closeAt, true, "30", 0, address(""))
	if _, ok := ConditionOf(id); ok || !strings.Contains(Render(id), "No routed payout binding") {
		t.Fatal("naming the resolver must not create a binding")
	}
	mustAbort(t, "NOT_FOUND", func() { settle(cur, id, 0) })
	if m := pamm.MarketInfo(id); m.Resolved || m.Close != closeAt {
		t.Fatal("an unrelated routed market was closed or resolved")
	}
}
