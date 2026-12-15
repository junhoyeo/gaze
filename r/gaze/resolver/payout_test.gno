package resolver

import (
	"strconv"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
)

// The conditions below are real Polymarket conditions on Polygon, and
// proofs.PolygonCTF holds their payout slots at one block.
const (
	// "Will Ethan Klein livestream again on YouTube in 2026?", resolved [1, 0].
	resolvedYesCondition = "0xe51e725d61e0c9975386b8c024c12274ebe2441f750e4ab9d754d8251db36e85"
	// A neg risk question on the next Claude Opus release date, resolved [0, 1].
	resolvedNoCondition = "0x3205d60e28b79e3b7194465c9357f4c164879d66ceccc735306efbf9097cf722"
	// "Will Bitcoin reach $250,000 by December 31, 2026?", open at the block.
	openCondition = "0x6fefc0438c7598b23531457c8c60541990d0786bd4bd9dfc3eabc8d95c291092"
)

func submitCTFHeader(cur realm) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	ctf := proofs.PolygonCTF
	stateoracle.SubmitHeader(cross(cur), ctf.ChainId, ctf.BlockNumber, ctf.Timestamp, ctf.StateRoot, "")
}

func openPayoutMarket(cur realm, label, conditionId string) string {
	ctf := proofs.PolygonCTF
	marketId, _ := CreatePayoutMarket(cross(cur), uniqueLabel(label), ctf.ChainId, ctf.Account, conditionId,
		ctf.BlockNumber, math.Q().String(), nowUnix()+7200, 0, true)
	return marketId
}

func resolvePayout(cur realm, marketId string) bool {
	condition, _ := PayoutConditionOf(marketId)
	ctf := proofs.PolygonCTF
	return ResolvePayoutFromStateOracle(cross(cur), marketId, ctf.BlockNumber, proofString(ctf.AccountProof),
		proofString(ctf.SlotProof(condition.NumeratorSlot)), proofString(ctf.SlotProof(condition.DenominatorSlot)))
}

func TestPayoutSlotsMatchTheCapture(cur realm, t *testing.T) {
	// The capture took its slots from keccak over the condition id, computed off
	// chain, and the realm must derive the same words.
	ctf := proofs.PolygonCTF
	conditions := []string{resolvedYesCondition, resolvedNoCondition, openCondition}
	for i, conditionId := range conditions {
		numerator, denominator := PayoutSlots(conditionId)
		if numerator != ctf.SlotKeys[2*i] || denominator != ctf.SlotKeys[2*i+1] {
			t.Fatalf("condition %d derived %s and %s", i, numerator, denominator)
		}
	}
}

// The live capture holds only [1, 0] and [0, 1] payouts, so the split boundaries
// are checked on the decision itself. The UMA adapter reports a 50-50 split as
// [1, 1], and an oracle may report any vector with the same ratio.
func TestPayoutOutcomeAtTheSplit(t *testing.T) {
	half := math.ParseDecimal("500000000000000000")
	justAboveHalf := math.Add(half, math.I64(1))
	cases := []struct {
		numerator, denominator int64
		threshold              *uint256.Uint
		yes                    bool
	}{
		{1, 2, half, true},
		{1, 2, justAboveHalf, false},
		{1, 2, math.Q(), false},
		{1_000_000, 2_000_000, half, true},
		{1, 1, math.Q(), true},
		{0, 1, math.I64(1), false},
	}
	for i, c := range cases {
		if got := payoutOutcome(math.I64(c.numerator), math.I64(c.denominator), c.threshold); got != c.yes {
			t.Fatalf("case %d: %d of %d at threshold %s resolved %v", i, c.numerator, c.denominator,
				c.threshold.String(), got)
		}
	}
}

func TestPayoutMarketResolvesYes(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitCTFHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	marketId := openPayoutMarket(cur, "Mirror: Ethan Klein livestreams again in 2026", resolvedYesCondition)
	seedPool(cross(cur), marketId, math.I64(10_000), "30")
	buySide(cross(cur), marketId, true, math.I64(1_000), "30")
	if !resolvePayout(cur, marketId) {
		t.Fatal("a [1, 0] payout should resolve the mirror to YES")
	}
	condition, _ := PayoutConditionOf(marketId)
	if condition.Numerator.String() != "1" || condition.Denominator.String() != "1" {
		t.Fatalf("the market settled on %s of %s", condition.Numerator.String(), condition.Denominator.String())
	}
	if resolved, yes := pamm.ResolvedOf(marketId); !resolved || !yes {
		t.Fatal("the collateral market did not resolve to YES")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	if _, payout := pamm.Claim(cross(cur), marketId, alice()); payout.IsZero() {
		t.Fatal("the winning side paid nothing")
	}
	mustAbort(t, "second settlement", func() {
		resolvePayout(cur, marketId)
	})
}

func TestPayoutMarketResolvesNo(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitCTFHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	marketId := openPayoutMarket(cur, "Mirror: Claude Opus release date question", resolvedNoCondition)
	if resolvePayout(cur, marketId) {
		t.Fatal("a [0, 1] payout should resolve the mirror to NO")
	}
	if resolved, yes := pamm.ResolvedOf(marketId); !resolved || yes {
		t.Fatal("the collateral market did not resolve to NO")
	}
}

// A payout market accepts any registered block at or above its minimum: the
// oracle reports at a block that nobody knows when the mirror opens, and the
// payout never changes once written. The capture lies above the minimum of this
// mirror, and the view keeps the minimum next to the block that settled it.
func TestPayoutMarketSettlesAtALaterBlock(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitCTFHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))

	ctf := proofs.PolygonCTF
	minimum := ctf.BlockNumber - 1000
	marketId, _ := CreatePayoutMarket(cross(cur), uniqueLabel("Mirror opened before the report"), ctf.ChainId,
		ctf.Account, resolvedYesCondition, minimum, math.Q().String(), nowUnix()+7200, 0, true)
	if !resolvePayout(cur, marketId) {
		t.Fatal("a [1, 0] payout at a later block should resolve the mirror to YES")
	}
	condition, _ := PayoutConditionOf(marketId)
	if !condition.Settled || condition.BlockNumberMin != minimum || condition.BlockNumber != ctf.BlockNumber {
		t.Fatalf("the mirror recorded the minimum %d and the block %d", condition.BlockNumberMin,
			condition.BlockNumber)
	}
	out := Render("")
	if !strings.Contains(out, "- block at least: "+strconv.FormatUint(minimum, 10)+"\n") ||
		!strings.Contains(out, "- settled at block: "+strconv.FormatUint(ctf.BlockNumber, 10)+"\n") {
		t.Fatalf("the payout view does not show the minimum and the settled block: %s", out)
	}
}

// An open condition proves a zero numerator, which a one slot market would read
// as NO. The payout market refuses it because the denominator is still zero.
func TestPayoutMarketRefusesAnOpenCondition(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitCTFHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	marketId := openPayoutMarket(cur, "Mirror: Bitcoin reaches 250k in 2026", openCondition)
	mustAbort(t, "open condition", func() {
		resolvePayout(cur, marketId)
	})
	if resolved, _ := pamm.ResolvedOf(marketId); resolved {
		t.Fatal("an open condition settled the mirror")
	}
	// The proof of the other condition's denominator does not stand in for this one.
	ctf := proofs.PolygonCTF
	condition, _ := PayoutConditionOf(marketId)
	mustAbort(t, "borrowed denominator proof", func() {
		ResolvePayoutFromStateOracle(cross(cur), marketId, ctf.BlockNumber, proofString(ctf.AccountProof),
			proofString(ctf.SlotProof(condition.NumeratorSlot)), proofString(ctf.SlotProof(ctf.SlotKeys[1])))
	})
	mustAbort(t, "block below the minimum", func() {
		ResolvePayoutFromStateOracle(cross(cur), marketId, ctf.BlockNumber-1, proofString(ctf.AccountProof),
			proofString(ctf.SlotProof(condition.NumeratorSlot)), proofString(ctf.SlotProof(condition.DenominatorSlot)))
	})
}

func TestPayoutMarketGuardsAndRender(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)
	ctf := proofs.PolygonCTF
	mustAbort(t, "zero threshold", func() {
		CreatePayoutMarket(cross(cur), uniqueLabel("zero threshold"), ctf.ChainId, ctf.Account, openCondition,
			ctf.BlockNumber, "0", nowUnix()+7200, 0, true)
	})
	mustAbort(t, "threshold above one", func() {
		CreatePayoutMarket(cross(cur), uniqueLabel("threshold above one"), ctf.ChainId, ctf.Account, openCondition,
			ctf.BlockNumber, math.Add(math.Q(), math.I64(1)).String(), nowUnix()+7200, 0, true)
	})
	mustAbort(t, "short condition id", func() {
		CreatePayoutMarket(cross(cur), uniqueLabel("short condition id"), ctf.ChainId, ctf.Account, "0x1234",
			ctf.BlockNumber, math.Q().String(), nowUnix()+7200, 0, true)
	})
	mustAbort(t, "bad contract", func() {
		CreatePayoutMarket(cross(cur), uniqueLabel("bad contract"), ctf.ChainId, "0x1234", openCondition,
			ctf.BlockNumber, math.Q().String(), nowUnix()+7200, 0, true)
	})
	openPayoutMarket(cur, "Mirror: rendered", openCondition)
	out := Render("")
	if !strings.Contains(out, "## Payout markets") || !strings.Contains(out, openCondition) {
		t.Fatalf("the render has no payout market: %s", out)
	}
}


// A proof bound market never takes a report, so the expiry path must not settle
// it NO at the close. Each kind stays pending past its close and then settles
// from a valid proof.
func TestProofMarketsSettleAfterTheClose(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	submitPairHeaders(cur)
	submitCTFHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	poly := proofsPolygon()
	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	ctf := proofs.PolygonCTF
	closeAt := nowUnix() + 60
	storageId, _ := CreateStorageMarket(cross(cur), uniqueLabel("fixed term liquidity"), 137, poly.Account,
		poly.SlotKeys[0], poly.BlockNumber, GTE, "1", "0", closeAt, 0, false)
	cachedId, _ := CreateStorageMarket(cross(cur), uniqueLabel("fixed term liquidity, cached"), 137, poly.Account,
		poly.SlotKeys[0], poly.BlockNumber, GTE, "1", "0", closeAt, 0, false)
	twapId, _ := CreateTwapMarket(cross(cur), uniqueLabel("fixed term average"), 1, a.Account,
		a.SlotKeys[2], a.SlotKeys[0], a.BlockNumber, b.BlockNumber, 12, GTE,
		"1400000000000000000000", "0", closeAt, 0, false)
	payoutId, _ := CreatePayoutMarket(cross(cur), uniqueLabel("fixed term mirror"), ctf.ChainId, ctf.Account,
		resolvedYesCondition, ctf.BlockNumber, math.Q().String(), closeAt, 0, false)
	ids := []string{storageId, cachedId, twapId, payoutId}

	// Before the close a fixed term market cannot settle, even from a valid proof.
	mustAbort(t, "proof before the close", func() {
		ResolveFromStateOracle(cross(cur), storageId,
			proofString(poly.AccountProof), proofString(poly.SlotProof(poly.SlotKeys[0])))
	})

	// Past the close by the expiry grace of a report market, the expiry path
	// still refuses every proof market.
	setTime(closeAt + MinExpiryGrace)
	testing.SetRealm(testing.NewUserRealm(bob()))
	for _, id := range ids {
		mustAbortWith(t, "expiry of a proof market", "settles from a state proof", func() {
			ResolveExpiredFalse(cross(cur), id)
		})
		if resolved, _ := pamm.ResolvedOf(id); resolved {
			t.Fatal("a proof market resolved at its close without a proof")
		}
	}

	if !ResolveFromStateOracle(cross(cur), storageId,
		proofString(poly.AccountProof), proofString(poly.SlotProof(poly.SlotKeys[0]))) {
		t.Fatal("the storage market should resolve YES after the close")
	}
	// The proof cached the slot at the block, so the second market on it settles
	// without a proof.
	if !ResolveFromVerifiedSlot(cross(cur), cachedId) {
		t.Fatal("the cached storage market should resolve YES after the close")
	}
	if !ResolveTwapFromStateOracle(cross(cur), twapId,
		proofString(a.AccountProof), proofString(a.SlotProof(a.SlotKeys[2])), proofString(a.SlotProof(a.SlotKeys[0])),
		proofString(b.AccountProof), proofString(b.SlotProof(a.SlotKeys[2])), proofString(b.SlotProof(a.SlotKeys[0]))) {
		t.Fatal("the average market should resolve YES after the close")
	}
	if !resolvePayout(cur, payoutId) {
		t.Fatal("the payout market should resolve YES after the close")
	}
	for _, id := range ids {
		if resolved, yes := pamm.ResolvedOf(id); !resolved || !yes {
			t.Fatal("a proof market did not resolve YES after the close")
		}
	}
}
