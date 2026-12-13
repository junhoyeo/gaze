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
