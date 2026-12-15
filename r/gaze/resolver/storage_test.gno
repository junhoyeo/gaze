package resolver

import (
	"strconv"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
	"gno.land/p/nt/avl/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
)

// The markets below settle from proofs that were captured from live chains with
// tools/fetch_eth_proof.py. Every byte reaches the resolver through
// r/gaze/stateoracle, so the settlement path here is the trustless one.

// descriptionSeq keeps the market descriptions of this file unique, because the
// market realm derives a market id from the description and keeps its state across
// the tests of one package run.
var descriptionSeq int

func uniqueLabel(base string) string {
	descriptionSeq++
	return base + " #" + strconv.Itoa(descriptionSeq)
}

func resetStorage() {
	storageConditions = avl.NewTree()
	twapConditions = avl.NewTree()
	storageIndex = make([]string, 0, 16)
	twapIndex = make([]string, 0, 16)
	payoutConditions = avl.NewTree()
	payoutIndex = make([]string, 0, 16)
}

// resetBoth clears the report side and the proof side of the realm.
func resetBoth() {
	resetRealm()
	resetStorage()
}

// bootstrapOracle lifts the attestation requirement of the state oracle as its
// owner. gno test loads the imported registry without a signer, so the registry
// belongs to its own address.
func bootstrapOracle(cur realm) {
	testing.SetRealm(testing.NewUserRealm(stateoracle.Owner()))
	stateoracle.SetRequireSignature(cross(cur), false)
}

func submitPolygonHeader(cur realm) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	stateoracle.SubmitHeader(cross(cur), 137, proofsPolygon().BlockNumber, proofsPolygon().Timestamp,
		proofsPolygon().StateRoot, "")
}

func submitPairHeaders(cur realm) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	stateoracle.SubmitHeader(cross(cur), 1, proofs.EthereumPairA.BlockNumber,
		proofs.EthereumPairA.Timestamp, proofs.EthereumPairA.StateRoot, "")
	stateoracle.SubmitHeader(cross(cur), 1, proofs.EthereumPairB.BlockNumber,
		proofs.EthereumPairB.Timestamp, proofs.EthereumPairB.StateRoot, "")
}

func proofsPolygon() proofs.Snapshot {
	return proofs.PolygonPool
}

// proofString joins proof nodes into the one string that a proof entry point
// takes.
func proofString(nodes []string) string {
	return strings.Join(nodes, ",")
}

func TestStorageMarketResolvesFromLiveProof(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	snapshot := proofsPolygon()
	slot := snapshot.SlotKeys[0]
	marketId, _ := CreateStorageMarket(cross(cur), uniqueLabel("Polygon pool liquidity above one"), 137,
		snapshot.Account, slot, snapshot.BlockNumber, GTE, "1", "0",
		nowUnix()+7200, 0, true)
	if StorageMarketCount() != 1 {
		t.Fatal("the storage market was not registered")
	}
	seedPool(cross(cur), marketId, math.I64(10_000), "30")
	buySide(cross(cur), marketId, true, math.I64(1_000), "30")

	outcome := ResolveFromStateOracle(cross(cur), marketId,
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	if !outcome {
		t.Fatal("the market should resolve to YES")
	}
	condition, ok := StorageConditionOf(marketId)
	if !ok || !condition.Settled || condition.Value.String() != "7411034958572527" ||
		condition.BlockNumber != snapshot.BlockNumber {
		t.Fatalf("the condition was not settled with the verified value at its block: %v", ok)
	}
	resolved, yes := pamm.ResolvedOf(marketId)
	if !resolved || !yes {
		t.Fatal("the collateral market did not resolve to YES")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, payout := pamm.Claim(cross(cur), marketId, alice())
	if payout.IsZero() {
		t.Fatal("the winning side paid nothing")
	}
}

func TestStorageMarketResolvesFalse(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	snapshot := proofsPolygon()
	slot := snapshot.SlotKeys[0]
	// The pool holds about 7.4e15 units of liquidity, so a threshold of 1e17 is
	// above it and the condition is false.
	marketId, _ := CreateStorageMarket(cross(cur), uniqueLabel("Polygon pool liquidity above 1e17"), 137,
		snapshot.Account, slot, snapshot.BlockNumber, GTE, "100000000000000000", "0",
		nowUnix()+7200, 0, true)
	seedPool(cross(cur), marketId, math.I64(10_000), "30")
	buySide(cross(cur), marketId, true, math.I64(1_000), "30")

	if ResolveFromStateOracle(cross(cur), marketId, proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot))) {
		t.Fatal("the market should resolve to NO")
	}
	if resolved, yes := pamm.ResolvedOf(marketId); !resolved || yes {
		t.Fatal("the collateral market did not resolve to NO")
	}
}

func TestStorageMarketRejectsTamperedProof(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	snapshot := proofsPolygon()
	slot := snapshot.SlotKeys[0]
	marketId, _ := CreateStorageMarket(cross(cur), uniqueLabel("Polygon pool liquidity above one"), 137,
		snapshot.Account, slot, snapshot.BlockNumber, GTE, "1", "0",
		nowUnix()+7200, 0, true)
	proof := snapshot.SlotProof(slot)
	tampered := make([]string, 0, len(proof))
	for i := 0; i < len(proof); i++ {
		tampered = append(tampered, proof[i])
	}
	leaf := tampered[len(tampered)-1]
	tampered[len(tampered)-1] = leaf[:len(leaf)-1] + "0"

	mustAbortWith(t, "tampered proof", "PROOF", func() {
		ResolveFromStateOracle(cross(cur), marketId, proofString(snapshot.AccountProof), proofString(tampered))
	})
	if resolved, _ := pamm.ResolvedOf(marketId); resolved {
		t.Fatal("a tampered proof settled the market")
	}
}

func TestStorageMarketFromVerifiedSlot(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	snapshot := proofsPolygon()
	slot := snapshot.SlotKeys[0]
	marketId, _ := CreateStorageMarket(cross(cur), uniqueLabel("Polygon pool liquidity above one"), 137,
		snapshot.Account, slot, snapshot.BlockNumber, GTE, "1", "0",
		nowUnix()+7200, 0, true)
	seedPool(cross(cur), marketId, math.I64(10_000), "30")
	// A reader verifies the slot once.
	stateoracle.VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot,
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	if !ResolveFromVerifiedSlot(cross(cur), marketId) {
		t.Fatal("the market did not resolve from the verified slot")
	}
	// A second settlement is refused, from the cache and from a proof.
	mustAbortWith(t, "second settlement", "already settled", func() {
		ResolveFromVerifiedSlot(cross(cur), marketId)
	})
	mustAbortWith(t, "second settlement from a proof", "already settled", func() {
		ResolveFromStateOracle(cross(cur), marketId, proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	})
}

func TestTwapMarketResolvesFromLiveProof(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPairHeaders(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	cumulativeSlot := a.SlotKeys[2]
	timestampSlot := a.SlotKeys[0]
	// The average price of WETH in USDC over the window is 1449.2, so a threshold
	// of 1400 resolves YES and the upper bound of 1500 keeps it inside a range.
	marketId, _ := CreateTwapMarket(cross(cur), uniqueLabel("USDC/WETH average above 1400 USDC"), 1, a.Account,
		cumulativeSlot, timestampSlot, a.BlockNumber, b.BlockNumber, 12, GTE,
		"1400000000000000000000", "0", nowUnix()+7200, 0, true)
	if TwapMarketCount() != 1 {
		t.Fatal("the average market was not registered")
	}
	seedPool(cross(cur), marketId, math.I64(10_000), "30")
	buySide(cross(cur), marketId, true, math.I64(1_000), "30")

	outcome := ResolveTwapFromStateOracle(cross(cur), marketId,
		proofString(a.AccountProof), proofString(a.SlotProof(cumulativeSlot)), proofString(a.SlotProof(timestampSlot)),
		proofString(b.AccountProof), proofString(b.SlotProof(cumulativeSlot)), proofString(b.SlotProof(timestampSlot)))
	if !outcome {
		t.Fatal("the average is above the threshold, the market should resolve to YES")
	}
	condition, ok := TwapConditionOf(marketId)
	if !ok || !condition.Settled {
		t.Fatal("the average condition was not settled")
	}
	if condition.Price.String() != "1449200760480787426257" {
		t.Fatalf("the settled price is %s", condition.Price.String())
	}
	if condition.Seconds != 180 {
		t.Fatalf("the settled window is %d seconds", condition.Seconds)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	if _, payout := pamm.Claim(cross(cur), marketId, alice()); payout.IsZero() {
		t.Fatal("the winning side paid nothing")
	}
}

func TestTwapMarketResolvesFalse(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPairHeaders(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	cumulativeSlot := a.SlotKeys[2]
	timestampSlot := a.SlotKeys[0]
	marketId, _ := CreateTwapMarket(cross(cur), uniqueLabel("USDC/WETH average above 1500 USDC"), 1, a.Account,
		cumulativeSlot, timestampSlot, a.BlockNumber, b.BlockNumber, 12, GTE,
		"1500000000000000000000", "0", nowUnix()+7200, 0, true)
	seedPool(cross(cur), marketId, math.I64(10_000), "30")
	buySide(cross(cur), marketId, true, math.I64(1_000), "30")

	if ResolveTwapFromStateOracle(cross(cur), marketId,
		proofString(a.AccountProof), proofString(a.SlotProof(cumulativeSlot)), proofString(a.SlotProof(timestampSlot)),
		proofString(b.AccountProof), proofString(b.SlotProof(cumulativeSlot)), proofString(b.SlotProof(timestampSlot))) {
		t.Fatal("the average is below the threshold, the market should resolve to NO")
	}
}

// One average market on a range pays for the six proofs. Every other market on the
// same range settles from the recorded average without reading a proof.
func TestTwapMarketSettlesFromRecordedAverage(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPairHeaders(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)

	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	cumulativeSlot := a.SlotKeys[2]
	timestampSlot := a.SlotKeys[0]
	open := func(label, threshold string) string {
		id, _ := CreateTwapMarket(cross(cur), uniqueLabel(label), 1, a.Account,
			cumulativeSlot, timestampSlot, a.BlockNumber, b.BlockNumber, 12, GTE,
			threshold, "0", nowUnix()+7200, 0, true)
		return id
	}
	above1400 := open("USDC/WETH average above 1400 USDC", "1400000000000000000000")
	above1500 := open("USDC/WETH average above 1500 USDC", "1500000000000000000000")

	// A range that no caller has proven is refused by the proof free entry. The
	// record is keyed by the timestamp slot too, so the same blocks with another
	// timestamp slot are such a range.
	unproven, _ := CreateTwapMarket(cross(cur), uniqueLabel("USDC/WETH average, other timestamp slot"), 1,
		a.Account, cumulativeSlot, a.SlotKeys[1], a.BlockNumber, b.BlockNumber, 12, GTE,
		"1400000000000000000000", "0", nowUnix()+7200, 0, true)
	mustAbort(t, "average not recorded", func() {
		ResolveTwapFromVerifiedAverage(cross(cur), unproven)
	})
	if !ResolveTwapFromStateOracle(cross(cur), above1400,
		proofString(a.AccountProof), proofString(a.SlotProof(cumulativeSlot)), proofString(a.SlotProof(timestampSlot)),
		proofString(b.AccountProof), proofString(b.SlotProof(cumulativeSlot)), proofString(b.SlotProof(timestampSlot))) {
		t.Fatal("the first market should resolve to YES")
	}
	if ResolveTwapFromVerifiedAverage(cross(cur), above1500) {
		t.Fatal("the second market should resolve to NO")
	}
	condition, _ := TwapConditionOf(above1500)
	if !condition.Settled || condition.Price.String() != "1449200760480787426257" || condition.Seconds != 180 {
		t.Fatalf("the second market settled on price %s over %d seconds", condition.Price.String(), condition.Seconds)
	}
	// tools/demo_check_node.py decodes the price from the rendered average and decimals.
	if !strings.Contains(Render(""), "- decimals: 12\n- threshold: 1500000000000000000000\n") {
		t.Fatal("the average market view does not show its decimals")
	}
	if resolved, yes := pamm.ResolvedOf(above1500); !resolved || yes {
		t.Fatal("the collateral market did not resolve to NO")
	}
	mustAbort(t, "second settlement", func() {
		ResolveTwapFromVerifiedAverage(cross(cur), above1500)
	})
}

func TestStorageMarketGuards(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)
	snapshot := proofsPolygon()
	// A market without a binding cannot resolve from the oracle.
	marketId, _ := CreateNumericMarket(cross(cur), uniqueLabel("unbound"), GTE, "1", nowUnix()+7200, 0, true)
	mustAbortWith(t, "unbound market", "NOT_FOUND", func() {
		ResolveFromStateOracle(cross(cur), marketId,
			proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(snapshot.SlotKeys[0])))
	})
	mustAbortWith(t, "unbound market from the cache", "NOT_FOUND", func() {
		ResolveFromVerifiedSlot(cross(cur), marketId)
	})
	// A zero block is not a binding: the header registry refuses block zero.
	opened := MarketCount()
	mustAbortWith(t, "zero block", "block number is zero", func() {
		CreateStorageMarket(cross(cur), uniqueLabel("zero block"), 137, snapshot.Account, snapshot.SlotKeys[0], 0,
			GTE, "1", "0", nowUnix()+7200, 0, true)
	})
	if MarketCount() != opened || StorageMarketCount() != 0 {
		t.Fatal("a refused binding opened a market")
	}
	// A proof bound market takes no relayer report, so a registered relayer cannot
	// settle it against the proof.
	bound, _ := CreateStorageMarket(cross(cur), uniqueLabel("bound"), 137, snapshot.Account, snapshot.SlotKeys[0],
		snapshot.BlockNumber, GTE, "1", "0", nowUnix()+7200, 0, true)
	RegisterRelayer(cross(cur), bob(), "0000000000000000000000000000000000000000000000000000000000000000")
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "report on a proof bound market", func() {
		SubmitReport(cross(cur), bound, "0", "0", "")
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	// A reversed average window is refused.
	mustAbort(t, "reversed window", func() {
		CreateTwapMarket(cross(cur), uniqueLabel("reversed"), 1, proofs.EthereumPairA.Account,
			proofs.EthereumPairA.SlotKeys[2], proofs.EthereumPairA.SlotKeys[0],
			proofs.EthereumPairB.BlockNumber, proofs.EthereumPairA.BlockNumber, 12, GTE,
			"1", "0", nowUnix()+7200, 0, true)
	})
	// A binding that settlement would refuse is refused when the market opens,
	// because a proof market otherwise stays pending for good.
	pair := proofs.EthereumPairA
	twap := func(label string, chainId uint64, contract, cumulative, timestamp string, decimals int64) {
		CreateTwapMarket(cross(cur), uniqueLabel(label), chainId, contract, cumulative, timestamp,
			pair.BlockNumber, pair.BlockNumber+10, decimals, GTE, "1", "0", nowUnix()+7200, 0, true)
	}
	// The header registry refuses block zero, so an average that starts there could never settle.
	mustAbortWith(t, "zero block A", "block A is zero", func() {
		CreateTwapMarket(cross(cur), uniqueLabel("zero block A"), 1, pair.Account, pair.SlotKeys[2], pair.SlotKeys[0],
			0, pair.BlockNumber, 12, GTE, "1", "0", nowUnix()+7200, 0, true)
	})
	mustAbort(t, "same slot in two spellings", func() { twap("same slot", 1, pair.Account, "0xa", pair.SlotKeys[2], 12) })
	mustAbort(t, "decimals below zero", func() { twap("negative decimals", 1, pair.Account, "0xa", "0x8", -1) })
	mustAbort(t, "decimals above 36", func() { twap("large decimals", 1, pair.Account, "0xa", "0x8", 37) })
	mustAbort(t, "zero chain", func() { twap("zero chain", 0, pair.Account, "0xa", "0x8", 12) })
	mustAbort(t, "short contract", func() { twap("short contract", 1, "0x1234", "0xa", "0x8", 12) })
	mustAbort(t, "non hex contract", func() { twap("non hex contract", 1, "0x"+strings.Repeat("z", 40), "0xa", "0x8", 12) })
	mustAbort(t, "non hex slot", func() { twap("non hex slot", 1, pair.Account, "0xzz", "0x8", 12) })
	mustAbort(t, "slot above 32 bytes", func() { twap("long slot", 1, pair.Account, "0x"+strings.Repeat("11", 33), "0x8", 12) })
	mustAbort(t, "storage market on a non hex slot", func() {
		CreateStorageMarket(cross(cur), uniqueLabel("storage non hex slot"), 137, snapshot.Account, "0xzz",
			snapshot.BlockNumber, GTE, "1", "0", nowUnix()+7200, 0, true)
	})
	mustAbort(t, "storage market on a non hex contract", func() {
		CreateStorageMarket(cross(cur), uniqueLabel("storage non hex contract"), 137, "0x"+strings.Repeat("z", 40),
			snapshot.SlotKeys[0], snapshot.BlockNumber, GTE, "1", "0", nowUnix()+7200, 0, true)
	})
	// A slot without a hex digit names no slot, although it pads to the zero word.
	storage := func(label, slot string) {
		CreateStorageMarket(cross(cur), uniqueLabel(label), 137, snapshot.Account, slot,
			snapshot.BlockNumber, GTE, "1", "0", nowUnix()+7200, 0, true)
	}
	mustAbort(t, "empty slot", func() { twap("empty slot", 1, pair.Account, "", "0x8", 12) })
	mustAbort(t, "bare prefix slot", func() { twap("bare prefix slot", 1, pair.Account, "0x", "0x8", 12) })
	mustAbort(t, "storage market on an empty slot", func() { storage("storage empty slot", "") })
	mustAbort(t, "storage market on a bare prefix slot", func() { storage("storage bare prefix slot", "0x") })
	// Slot zero is accepted with one digit or with whole bytes.
	twap("slot 0x0", 1, pair.Account, "0x0", "0x8", 12)
	twap("slot 0x00", 1, pair.Account, "0x00", "0x8", 12)
	storage("storage slot 0x0", "0x0")
	storage("storage slot 0x00", "0x00")
	// The edges of the decimal range are accepted.
	twap("zero decimals", 1, pair.Account, "0xa", "0x8", 0)
	twap("36 decimals", 1, pair.Account, "0xa", "0x8", 36)
}

func TestRenderShowsStorageMarkets(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(100_000)
	snapshot := proofsPolygon()
	CreateStorageMarket(cross(cur), uniqueLabel("Polygon pool liquidity above one"), 137, snapshot.Account,
		snapshot.SlotKeys[0], snapshot.BlockNumber, GTE, "1", "0", nowUnix()+7200, 0, true)
	out := Render("")
	if !strings.Contains(out, "## Storage markets") {
		t.Fatalf("the render has no storage section: %s", out)
	}
	if !strings.Contains(out, snapshot.Account) {
		t.Fatal("the render does not name the contract")
	}
	// The view names the one block of the market.
	block := "- block: " + strconv.FormatUint(snapshot.BlockNumber, 10) + "\n"
	if !strings.Contains(out, block) || strings.Contains(out, "block at least") {
		t.Fatalf("the render does not show the block of the market: %s", out)
	}
}

// A storage market settles on the value of its slot at its own block, from a
// proof or from the cache, and never at another height. The pair's cumulative
// price of token0 (slot 9) grows from block A to block B, so a market that asks
// for at least the value at B is NO at A and YES at B. Under a minimum block, the
// market bound to A would have settled YES from block B.
func TestStorageMarketSettlesOnlyAtItsBlock(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPairHeaders(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))

	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	slot := a.SlotKeys[1]
	const valueA = "774168411270518163307919531754413518112652274629228"
	const valueB = "774169056186985241479507557821145631980925484986488"
	// The slot cache of the state oracle outlives the tests of this package, and
	// no other test verifies this slot.
	if _, found := stateoracle.ReadSlot(1, a.BlockNumber, a.Account, slot); found {
		t.Fatal("another test verified slot 9 at block A, so the cache check below proves nothing")
	}
	open := func(label string, block uint64) string {
		id, _ := CreateStorageMarket(cross(cur), uniqueLabel(label), 1, a.Account, slot, block, GTE,
			valueB, "0", nowUnix()+7200, 0, true)
		return id
	}
	atA := open("cumulative price at block A", a.BlockNumber)
	atB := open("cumulative price at block B", b.BlockNumber)
	// No header is registered for the block after B.
	afterB := open("cumulative price after block B", b.BlockNumber+1)

	// Only the value at block B is in the slot cache.
	stateoracle.VerifyAndStoreSlot(cross(cur), 1, b.BlockNumber, b.Account, slot,
		proofString(b.AccountProof), proofString(b.SlotProof(slot)))
	for _, id := range []string{atA, afterB} {
		mustAbortWith(t, "cached value of another block", "not verified at the block of the market", func() {
			ResolveFromVerifiedSlot(cross(cur), id)
		})
	}
	// A proof of block B does not verify against the header of block A, and the
	// block after B has no header to verify against.
	mustAbortWith(t, "proof of another block", "PROOF", func() {
		ResolveFromStateOracle(cross(cur), atA, proofString(b.AccountProof), proofString(b.SlotProof(slot)))
	})
	mustAbortWith(t, "block without a header", "header is not registered", func() {
		ResolveFromStateOracle(cross(cur), afterB, proofString(b.AccountProof), proofString(b.SlotProof(slot)))
	})
	for _, id := range []string{atA, afterB} {
		if resolved, _ := pamm.ResolvedOf(id); resolved {
			t.Fatal("a market settled on the value of another block")
		}
	}

	if !ResolveFromVerifiedSlot(cross(cur), atB) {
		t.Fatal("the value at block B meets the threshold")
	}
	if ResolveFromStateOracle(cross(cur), atA, proofString(a.AccountProof), proofString(a.SlotProof(slot))) {
		t.Fatal("the value at block A is below the threshold")
	}
	for _, c := range []struct {
		id    string
		block uint64
		value string
		yes   bool
	}{{atA, a.BlockNumber, valueA, false}, {atB, b.BlockNumber, valueB, true}} {
		condition, _ := StorageConditionOf(c.id)
		if !condition.Settled || condition.BlockNumber != c.block || condition.Value.String() != c.value {
			t.Fatalf("the market of block %d settled at block %d on %s, want %s", c.block,
				condition.BlockNumber, condition.Value.String(), c.value)
		}
		if resolved, yes := pamm.ResolvedOf(c.id); !resolved || yes != c.yes {
			t.Fatalf("the collateral market of block %d resolved %v with YES %v", c.block, resolved, yes)
		}
	}
	// The proof entry caches the value it verified at the block of the market.
	if value, found := stateoracle.ReadSlot(1, a.BlockNumber, a.Account, slot); !found || value.String() != valueA {
		t.Fatal("the proof did not cache the value at the block of the market")
	}
}

// A fixed term storage market settles from its close on, through either entry,
// and not one second before.
func TestStorageMarketSettlesAtItsClose(cur realm, t *testing.T) {
	resetBoth()
	bootstrapOracle(cur)
	submitPolygonHeader(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))

	snapshot := proofsPolygon()
	slot := snapshot.SlotKeys[0]
	closeAt := nowUnix() + 600
	open := func(label string) string {
		id, _ := CreateStorageMarket(cross(cur), uniqueLabel(label), 137, snapshot.Account, slot,
			snapshot.BlockNumber, GTE, "1", "0", closeAt, 0, false)
		return id
	}
	fromProof := open("fixed term liquidity, from a proof")
	fromCache := open("fixed term liquidity, from the cache")
	stateoracle.VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot,
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))

	setTime(closeAt - 1)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "proof before the close", "TIMING market is not closed yet", func() {
		ResolveFromStateOracle(cross(cur), fromProof, proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	})
	mustAbortWith(t, "cache before the close", "TIMING market is not closed yet", func() {
		ResolveFromVerifiedSlot(cross(cur), fromCache)
	})

	setTime(closeAt)
	testing.SetRealm(testing.NewUserRealm(bob()))
	if !ResolveFromStateOracle(cross(cur), fromProof,
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot))) {
		t.Fatal("the market should resolve YES from a proof at its close")
	}
	if !ResolveFromVerifiedSlot(cross(cur), fromCache) {
		t.Fatal("the market should resolve YES from the cache at its close")
	}
	for _, id := range []string{fromProof, fromCache} {
		if resolved, yes := pamm.ResolvedOf(id); !resolved || !yes || pamm.CloseOf(id) != closeAt {
			t.Fatal("a market did not resolve YES at its scheduled close")
		}
	}
}
