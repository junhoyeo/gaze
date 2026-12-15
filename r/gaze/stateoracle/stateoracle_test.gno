package stateoracle

import (
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
)

// The fixtures below replay bytes captured from live chains with
// tools/fetch_eth_proof.py. The signatures were produced with the ed25519 keys
// whose public halves are the constants in this block, over the exact payload that
// HeaderPayload returns.
const (
	relayerPubKey = "3e31f38d328004917c5a66cbd9331bd0bca112f0328add762bc8e5508a9fc580"
	secondPubKey  = "903f4a5ae85fa0c2ec94924d36edd37f6f30f370ff60bfaa6bd409a7c97a20ce"

	polygonSignature = "8799b1f0077731523ae4a1fb1dd7b2a4cd1cf859820f35c5d922b30791c00a0c24ec0a167af98288da1bd9b9b3e09090ad10397137fc45a6df8b2a8aec436005"
	blockASignature  = "c0b7de7389bf5fcb6fd595c27ded05b29b75aa178b49fdfd76d0904bda66bb4821dd651d0a2d21804fe35c4f647b1c7ec09f43a911b7e9615824fd16a125780b"
	blockBSignature  = "3ed0036ab852ff2ffb774326adac8db08fba7b9e10e150e82497b765db7bfb3fa1e82cfe1158ff3cd29bbcd8d702565300e5c09bc8364b5bd49ea678dc4ed50d"
	bundleSignatureA = "062dd2caa1c998dfb82fcfdee5f0297acb15177a768e5f11e16d8e06993c0b265e0ddd878c2f270f90866433f1e7a7b08229da09451459e22620b009a17f980d"
	bundleSignatureB = "028d6cf112c2679104166bf6a8677b66f153310829d0bf167107b28e07f6e09041710af38f6eda75906d50e8c58a347c5fc77e186425fbd21c8895b2d3a57a0b"
	bundleRoot       = "0x1111111111111111111111111111111111111111111111111111111111111111"
)

func alice() address {
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
}

func carol() address {
	return testutils.TestAddress("carol")
}

func resetRealm() {
	headers = avl.NewTree()
	latest = avl.NewTree()
	slots = avl.NewTree()
	twaps = avl.NewTree()
	relayers = avl.NewTree()
	slotIndex = make([]string, 0, 16)
	twapIndex = make([]string, 0, 16)
	chainIndex = make([]uint64, 0, 4)
	requireSig = true
	signatureQuorum = 1
	headerCount = 0
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected an abort", label)
	}
}

// proofString joins proof nodes into the one string that a crossing entry point
// takes.
func proofString(nodes []string) string {
	return strings.Join(nodes, ",")
}

// registeredOracle resets the realm and has alice, who deployed it, register bob
// as a relayer.
func registeredOracle(cur realm) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), bob(), relayerPubKey)
}

func polygonHeader(cur realm) {
	testing.SetRealm(testing.NewUserRealm(bob()))
	SubmitHeader(cross(cur), 137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp,
		proofs.PolygonPool.StateRoot, polygonSignature)
}

func TestOwnershipAndRelayers(cur realm, t *testing.T) {
	resetRealm()
	// Only the owner may register a relayer.
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "relayer registration by a stranger", func() {
		RegisterRelayer(cross(cur), bob(), relayerPubKey)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), bob(), relayerPubKey)
	if !IsRelayer(bob()) || RelayerCount() != 1 {
		t.Fatal("the relayer was not registered")
	}
	// A key of the wrong width is rejected.
	mustAbort(t, "short public key", func() {
		RegisterRelayer(cross(cur), carol(), "00ff")
	})
	RevokeRelayer(cross(cur), bob())
	if IsRelayer(bob()) {
		t.Fatal("the relayer was not revoked")
	}
}

func TestSubmitHeaderSignature(cur realm, t *testing.T) {
	registeredOracle(cur)
	polygonHeader(cur)
	header, ok := HeaderOf(137, proofs.PolygonPool.BlockNumber)
	if !ok {
		t.Fatal("the header was not recorded")
	}
	if header.StateRoot != proofs.PolygonPool.StateRoot {
		t.Fatalf("the stored root is %s", header.StateRoot)
	}
	if header.Signers != 1 || header.Submitter != bob() {
		t.Fatalf("attestation bookkeeping is wrong: %d %s", header.Signers, header.Submitter.String())
	}
	if LatestBlock(137) != proofs.PolygonPool.BlockNumber || HeaderCount() != 1 {
		t.Fatal("the header index is wrong")
	}
	if payload := HeaderPayload(137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp, proofs.PolygonPool.StateRoot); payload == "" {
		t.Fatal("the payload is empty")
	}
}

func TestSubmitHeaderRejections(cur realm, t *testing.T) {
	registeredOracle(cur)
	// A tampered signature is rejected.
	mustAbort(t, "tampered signature", func() {
		SubmitHeader(cross(cur), 137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp,
			proofs.PolygonPool.StateRoot, blockASignature)
	})
	// A stranger cannot submit at all.
	mustAbort(t, "unregistered submitter", func() {
		testing.SetRealm(testing.NewUserRealm(carol()))
		SubmitHeader(cross(cur), 137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp,
			proofs.PolygonPool.StateRoot, polygonSignature)
	})
	// A root of the wrong width is rejected.
	mustAbort(t, "short root", func() {
		testing.SetRealm(testing.NewUserRealm(bob()))
		SubmitHeader(cross(cur), 137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp, "0x11", polygonSignature)
	})
	// A block that is already recorded with a different root cannot be replaced.
	polygonHeader(cur)
	mustAbort(t, "conflicting root", func() {
		SubmitHeader(cross(cur), 137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp,
			bundleRoot, polygonSignature)
	})
	// The same header twice is a no op rather than a failure.
	polygonHeader(cur)
	if HeaderCount() != 1 {
		t.Fatal("a repeated header was counted twice")
	}
}

func TestVerifyAndStoreSlot(cur realm, t *testing.T) {
	registeredOracle(cur)
	polygonHeader(cur)
	snapshot := proofs.PolygonPool
	slot := snapshot.SlotKeys[0]
	value := VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot,
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	if value.String() != "7411034958572527" {
		t.Fatalf("the liquidity value is %s", value.String())
	}
	stored, ok := ReadSlot(137, snapshot.BlockNumber, snapshot.Account, slot)
	if !ok || !stored.Eq(value) {
		t.Fatal("the slot was not cached")
	}
	if SlotCount() != 1 {
		t.Fatalf("slot count is %d", SlotCount())
	}
	// The cached path does not need a proof any more.
	if again, ok := ReadSlot(137, snapshot.BlockNumber, snapshot.Account, slot); !ok || !again.Eq(value) {
		t.Fatal("the cached read failed")
	}
	record, ok := SlotAt(0)
	if !ok || record.Value != "7411034958572527" || record.ChainId != 137 {
		t.Fatal("the slot record is wrong")
	}
}

func TestVerifySlotRejectsTamperedProof(cur realm, t *testing.T) {
	registeredOracle(cur)
	polygonHeader(cur)
	snapshot := proofs.PolygonPool
	slot := snapshot.SlotKeys[0]
	proof := snapshot.SlotProof(slot)
	if len(proof) == 0 {
		t.Fatal("the fixture has no storage proof")
	}
	tampered := make([]string, 0, len(proof))
	for i := 0; i < len(proof); i++ {
		tampered = append(tampered, proof[i])
	}
	// Flip the last byte of the leaf so that the hash no longer reaches the root.
	leaf := tampered[len(tampered)-1]
	last := leaf[len(leaf)-1]
	replacement := "0"
	if last != '0' {
		replacement = "0"
	} else {
		replacement = "1"
	}
	tampered[len(tampered)-1] = leaf[:len(leaf)-1] + replacement
	mustAbort(t, "tampered storage proof", func() {
		VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot,
			proofString(snapshot.AccountProof), proofString(tampered))
	})
	// A proof from another block does not verify against this header.
	mustAbort(t, "proof from another block", func() {
		VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot,
			proofString(snapshot.AccountProof), proofString(proofs.EthereumWETH.SlotProof(proofs.EthereumWETH.SlotKeys[0])))
	})
	// A block without a header cannot be read.
	mustAbort(t, "unknown header", func() {
		VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber+1000, snapshot.Account, slot,
			proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	})
	// The read only entry point reports the same failure without aborting.
	if _, ok := VerifySlot(137, snapshot.BlockNumber, snapshot.Account, slot, snapshot.AccountProof, tampered); ok {
		t.Fatal("VerifySlot accepted a tampered proof")
	}
	if _, ok := VerifySlot(137, snapshot.BlockNumber, snapshot.Account, slot, snapshot.AccountProof, snapshot.SlotProof(slot)); !ok {
		t.Fatal("VerifySlot rejected an honest proof")
	}
}

func TestExclusionProofStoresZero(cur realm, t *testing.T) {
	registeredOracle(cur)
	polygonHeader(cur)
	snapshot := proofs.PolygonPool
	slot := snapshot.SlotKeys[1]
	value := VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, slot,
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(slot)))
	if !value.IsZero() {
		t.Fatalf("an empty slot returned %s", value.String())
	}
}

func TestThresholdAndBundle(cur realm, t *testing.T) {
	registeredOracle(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), carol(), secondPubKey)
	SetThreshold(cross(cur), 2)
	if Threshold() != 2 {
		t.Fatal("the threshold was not set")
	}
	// One attestation is below the quorum.
	mustAbort(t, "below quorum", func() {
		testing.SetRealm(testing.NewUserRealm(bob()))
		SubmitHeader(cross(cur), 137, 98829171, 1796949265, bundleRoot, bundleSignatureA)
	})
	// The bundle entry point meets the quorum.
	testing.SetRealm(testing.NewUserRealm(carol()))
	bundle := bob().String() + ":" + bundleSignatureA + "," + carol().String() + ":" + bundleSignatureB
	SubmitHeaderBundle(cross(cur), 137, 98829171, 1796949265, bundleRoot, bundle)
	header, ok := HeaderOf(137, 98829171)
	if !ok || header.Signers != 2 {
		t.Fatalf("the bundle was not recorded: ok=%v signers=%d", ok, header.Signers)
	}
	// A duplicated attestation does not count twice.
	mustAbort(t, "duplicate attestation", func() {
		SubmitHeaderBundle(cross(cur), 137, 98829172, 1796949266, bundleRoot,
			bob().String()+":"+bundleSignatureA+","+bob().String()+":"+bundleSignatureA)
	})
	// An unregistered signer is refused.
	mustAbort(t, "unknown signer", func() {
		SubmitHeaderBundle(cross(cur), 137, 98829173, 1796949267, bundleRoot,
			address("g1nobody00000000000000000000000000000000").String()+":"+bundleSignatureA)
	})
}

func TestSignaturePolicyCanBeLifted(cur realm, t *testing.T) {
	registeredOracle(cur)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetRequireSignature(cross(cur), false)
	if RequireSignature() {
		t.Fatal("the policy was not lifted")
	}
	testing.SetRealm(testing.NewUserRealm(carol()))
	SubmitHeader(cross(cur), 137, proofs.PolygonPool.BlockNumber, proofs.PolygonPool.Timestamp,
		proofs.PolygonPool.StateRoot, "")
	header, ok := HeaderOf(137, proofs.PolygonPool.BlockNumber)
	if !ok || header.Signers != 0 {
		t.Fatal("an unattested header was not accepted")
	}
}

func TestTwapAcrossTwoBlocks(cur realm, t *testing.T) {
	registeredOracle(cur)
	// Both Ethereum pair headers come from the live capture.
	testing.SetRealm(testing.NewUserRealm(bob()))
	SubmitHeader(cross(cur), 1, proofs.EthereumPairA.BlockNumber, proofs.EthereumPairA.Timestamp,
		proofs.EthereumPairA.StateRoot, blockASignature)
	SubmitHeader(cross(cur), 1, proofs.EthereumPairB.BlockNumber, proofs.EthereumPairB.Timestamp,
		proofs.EthereumPairB.StateRoot, blockBSignature)

	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	cumulativeSlot := a.SlotKeys[2]
	timestampSlot := a.SlotKeys[0]

	average, seconds := VerifyAndComputeTwap(cross(cur), 1, a.BlockNumber, b.BlockNumber, a.Account,
		cumulativeSlot, timestampSlot,
		proofString(a.AccountProof), proofString(a.SlotProof(cumulativeSlot)), proofString(a.SlotProof(timestampSlot)),
		proofString(b.AccountProof), proofString(b.SlotProof(cumulativeSlot)), proofString(b.SlotProof(timestampSlot)))
	if seconds != 180 {
		t.Fatalf("the sample covers %d seconds", seconds)
	}
	if average.String() != "7524680556030675728716162" {
		t.Fatalf("the Q112 average is %s", average.String())
	}
	price := TwapPrice(average, 12)
	if price.String() != "1449200760480787426257" {
		t.Fatalf("the price is %s", price.String())
	}
	// The recorded average is readable without the proofs.
	recorded, recordedSeconds, ok := TwapOf(1, a.BlockNumber, b.BlockNumber, a.Account, cumulativeSlot, timestampSlot)
	if !ok || recordedSeconds != 180 || !recorded.Eq(average) {
		t.Fatalf("the record is wrong: ok=%v seconds=%d", ok, recordedSeconds)
	}
	if TwapCount() != 1 {
		t.Fatalf("average count is %d", TwapCount())
	}
	scaled, ok := TwapPriceOf(1, a.BlockNumber, b.BlockNumber, a.Account, cumulativeSlot, timestampSlot, 12)
	if !ok || !scaled.Eq(price) {
		t.Fatal("the price view disagrees with the computation")
	}
	// The same range computed twice returns the stored value, and the second call
	// still checks its proofs.
	again, againSeconds := VerifyAndComputeTwap(cross(cur), 1, a.BlockNumber, b.BlockNumber, a.Account,
		cumulativeSlot, timestampSlot,
		proofString(a.AccountProof), proofString(a.SlotProof(cumulativeSlot)), proofString(a.SlotProof(timestampSlot)),
		proofString(b.AccountProof), proofString(b.SlotProof(cumulativeSlot)), proofString(b.SlotProof(timestampSlot)))
	if againSeconds != 180 || !again.Eq(average) || TwapCount() != 1 {
		t.Fatal("a repeated computation changed the record")
	}
	mustAbort(t, "recorded range without proofs", func() {
		VerifyAndComputeTwap(cross(cur), 1, a.BlockNumber, b.BlockNumber, a.Account,
			cumulativeSlot, timestampSlot, "", "", "", "", "", "")
	})
	// A slot reads the same in any spelling of its word, as the proof walk does.
	if short, seconds, ok := TwapOf(1, a.BlockNumber, b.BlockNumber, a.Account, "0xa", "0x08"); !ok || seconds != 180 || !short.Eq(average) {
		t.Fatal("the record was not found under the short form of the slots")
	}
	if _, ok := ReadSlot(1, a.BlockNumber, a.Account, "0xA"); !ok {
		t.Fatal("the slot was not found under the short form of its word")
	}
	if !sameSlot("0xa", cumulativeSlot) {
		t.Fatal("the short and the padded form of one slot compare as different")
	}
	// The record belongs to its timestamp slot, so the same cumulative slot with
	// another timestamp slot finds nothing.
	if _, _, ok := TwapOf(1, a.BlockNumber, b.BlockNumber, a.Account, cumulativeSlot, a.SlotKeys[1]); ok {
		t.Fatal("an average was found under a timestamp slot that was never proven")
	}
}

func TestTwapRejectsReversedBlocks(cur realm, t *testing.T) {
	registeredOracle(cur)
	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	mustAbort(t, "reversed blocks", func() {
		VerifyAndComputeTwap(cross(cur), 1, b.BlockNumber, a.BlockNumber, a.Account,
			a.SlotKeys[2], a.SlotKeys[0],
			proofString(a.AccountProof), proofString(a.SlotProof(a.SlotKeys[2])), proofString(a.SlotProof(a.SlotKeys[0])),
			proofString(b.AccountProof), proofString(b.SlotProof(a.SlotKeys[2])), proofString(b.SlotProof(a.SlotKeys[0])))
	})
	mustAbort(t, "same slot", func() {
		VerifyAndComputeTwap(cross(cur), 1, a.BlockNumber, b.BlockNumber, a.Account,
			a.SlotKeys[2], a.SlotKeys[2],
			proofString(a.AccountProof), proofString(a.SlotProof(a.SlotKeys[2])), proofString(a.SlotProof(a.SlotKeys[2])),
			proofString(b.AccountProof), proofString(b.SlotProof(a.SlotKeys[2])), proofString(b.SlotProof(a.SlotKeys[2])))
	})
}

func TestCumulativeDeltaHandlesWrapAround(cur realm, t *testing.T) {
	max := new(uint256.Uint).SetAllOne()
	before := new(uint256.Uint).Sub(max, uint256.NewUint(9))
	after := uint256.NewUint(5)
	if delta := CumulativeDelta(before, after); delta.String() != "15" {
		t.Fatalf("the wrapped delta is %s", delta.String())
	}
	// A pair that did not wrap takes the plain difference.
	if delta := CumulativeDelta(uint256.NewUint(7), uint256.NewUint(19)); delta.String() != "12" {
		t.Fatalf("the plain delta is %s", delta.String())
	}
	if delta := CumulativeDelta(uint256.NewUint(19), uint256.NewUint(19)); !delta.IsZero() {
		t.Fatal("an unchanged counter should have a zero delta")
	}
}

func TestPackedTimestamp(cur realm, t *testing.T) {
	a := proofs.EthereumPairA
	root, ok := mpt.HexToBytes(a.StateRoot)
	if !ok {
		t.Fatal("the fixture root is not hex")
	}
	value, _, ok := mpt.VerifyStorageSlot(root, a.Account, a.SlotKeys[0], a.AccountProof, a.SlotProof(a.SlotKeys[0]))
	if !ok {
		t.Fatal("the reserves slot did not verify")
	}
	if packedTimestamp(value) != 1796949023 {
		t.Fatalf("the packed timestamp is %d", packedTimestamp(value))
	}
}

func TestTwapPriceRange(cur realm, t *testing.T) {
	mustAbort(t, "negative decimals", func() {
		probeTwapPrice(cross(cur), -1)
	})
	mustAbort(t, "excessive decimals", func() {
		probeTwapPrice(cross(cur), 40)
	})
	// The decoding of a Q112 average is exact at one price unit.
	one := new(uint256.Uint).Lsh(uint256.One(), 112)
	price := TwapPrice(one, 0)
	if price.String() != "1000000000000000000" {
		t.Fatalf("a Q112 average of one decodes to %s", price.String())
	}
}

// probeTwapPrice crosses the realm boundary so that a panic inside TwapPrice
// reaches revive in the test frame.
func probeTwapPrice(cur realm, decimals int64) {
	TwapPrice(uint256.One(), decimals)
}

func TestRenderShowsTheRegistry(cur realm, t *testing.T) {
	registeredOracle(cur)
	polygonHeader(cur)
	snapshot := proofs.PolygonPool
	VerifyAndStoreSlot(cross(cur), 137, snapshot.BlockNumber, snapshot.Account, snapshot.SlotKeys[0],
		proofString(snapshot.AccountProof), proofString(snapshot.SlotProof(snapshot.SlotKeys[0])))
	out := Render("")
	wants := []string{"# Gaze state oracle", "headers: 1", "verified slots: 1", "chain 137"}
	for i := 0; i < len(wants); i++ {
		if !strings.Contains(out, wants[i]) {
			t.Fatalf("the render is missing %q: %s", wants[i], out)
		}
	}
}
