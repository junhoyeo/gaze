package stateoracle

import (
	"strings"
	"testing"

	"gno.land/p/nt/testutils/v0"
)

// TestQuorumCountsDistinctKeys covers one key that the owner registered under
// two addresses, once in another spelling. The key attests once, so its
// signature listed under both addresses cannot meet a quorum of two. Before the
// change the quorum counted addresses, and that bundle recorded the header with
// two signers.
func TestQuorumCountsDistinctKeys(cur realm, t *testing.T) {
	registeredOracle(cur)
	dave := testutils.TestAddress("dave")
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), dave, "0x"+strings.ToUpper(relayerPubKey))
	RegisterRelayer(cross(cur), carol(), secondPubKey)
	SetThreshold(cross(cur), 2)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "one key under two addresses", func() {
		SubmitHeaderBundle(cross(cur), 137, 98829171, 1796949265, bundleRoot,
			bob().String()+":"+bundleSignatureA+","+dave.String()+":"+bundleSignatureA)
	})
	if HasHeader(137, 98829171) {
		t.Fatal("one key met a quorum of two")
	}
	SubmitHeaderBundle(cross(cur), 137, 98829171, 1796949265, bundleRoot,
		dave.String()+":"+bundleSignatureA+","+carol().String()+":"+bundleSignatureB)
	header, ok := HeaderOf(137, 98829171)
	if !ok || header.Signers != 2 {
		t.Fatalf("two keys: recorded=%v signers=%d", ok, header.Signers)
	}
}

// zeroKey is an ed25519 public key whose hex starts with a zero digit, and
// zeroKeySignature is its signature over the payload of the bundle tests:
// HeaderPayload(137, 98829171, 1796949265, bundleRoot).
const (
	zeroKey          = "0deaee39816bf1b2666252ea7854442282106393130ff3dc5b2df181baf91a67"
	zeroKeySignature = "f79c41c2603cd3d377e916c5974f3dcf204fe4a916d87de75d874388ddadf056a9ef4e8da39dd5bf130e540e7246cbe0459971538675b1b8a3ee6768f4fdaf0d"
)

// TestQuorumCountsAKeyInAnySpelling covers one key registered as 64 digits
// under one address and as 63 under another. mpt.HexToBytes pads an odd number
// of digits with a leading zero, so both spellings are the same 32 bytes: the
// registry stores them as the same 64 digits, the key does not make a
// threshold of two possible, and its signature listed under both addresses
// does not meet a quorum of two. Before the change the registry stored the
// spellings as given and compared them as strings, so a threshold of two was
// accepted and the bundle recorded the header with two signers.
func TestQuorumCountsAKeyInAnySpelling(cur realm, t *testing.T) {
	resetRealm()
	dave := testutils.TestAddress("dave")
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), bob(), zeroKey)
	RegisterRelayer(cross(cur), dave, zeroKey[1:])
	if stored := relayers.Get(dave.String()); stored != zeroKey {
		t.Fatalf("stored key %v", stored)
	}
	mustAbort(t, "a threshold of two with one key", func() {
		SetThreshold(cross(cur), 2)
	})
	RegisterRelayer(cross(cur), carol(), secondPubKey)
	SetThreshold(cross(cur), 2)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "one key in two spellings", func() {
		SubmitHeaderBundle(cross(cur), 137, 98829171, 1796949265, bundleRoot,
			bob().String()+":"+zeroKeySignature+","+dave.String()+":"+zeroKeySignature)
	})
	if HasHeader(137, 98829171) {
		t.Fatal("one key met a quorum of two")
	}
	SubmitHeaderBundle(cross(cur), 137, 98829171, 1796949265, bundleRoot,
		dave.String()+":"+zeroKeySignature+","+carol().String()+":"+bundleSignatureB)
	header, ok := HeaderOf(137, 98829171)
	if !ok || header.Signers != 2 {
		t.Fatalf("two keys: recorded=%v signers=%d", ok, header.Signers)
	}
}
