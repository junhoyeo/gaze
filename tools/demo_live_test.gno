// Live demonstration of the cross chain state oracle.
//
// tools/demo_state_oracle.sh copies this file into the generated live package
// next to fixtures_test.gno, which holds the proofs that the script just fetched
// from a public node. The test drives the whole path that a market takes:
//
//   1. a relayer attests three headers with the key that signed the captures
//   2. a storage slot of a Polygon contract is verified against the Polygon header
//   3. a cumulative price average of an Ethereum pair is verified across two headers
//   4. a Gaze market settles from the verified value, and the market realm reports
//      the outcome
//
// Run it with `gno test ./live -v` from the repository root.
package live

import (
	"strings"
	"testing"
	"time"

	"chain"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
)

func demoCaller() address {
	return testutils.TestAddress("democaller")
}

func resolverAddress() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver")
}

func nowPlus(seconds int64) int64 {
	return time.Now().Unix() + seconds
}

// proofString joins the nodes of one captured proof into the single string that
// the realm entry points take.
func proofString(nodes []string) string {
	return strings.Join(nodes, ",")
}

func TestLiveStateOracle(cur realm, t *testing.T) {
	testing.SetRealm(testing.NewUserRealm(demoCaller()))

	poly := livePolygonPool
	pairA := liveEthereumPairA
	pairB := liveEthereumPairB

	// 1. The owner of the registry registers the relayer that signed the captured
	// headers, and the headers enter it with their signatures. gno test loads the
	// registry without a signer, so it belongs to its own address.
	testing.SetRealm(testing.NewUserRealm(stateoracle.Owner()))
	stateoracle.RegisterRelayer(cross(cur), demoCaller(), poly.RelayerPubKey)
	testing.SetRealm(testing.NewUserRealm(demoCaller()))
	stateoracle.SubmitHeader(cross(cur), poly.ChainId, poly.BlockNumber, poly.Timestamp, poly.StateRoot, poly.HeaderSignature)
	stateoracle.SubmitHeader(cross(cur), pairA.ChainId, pairA.BlockNumber, pairA.Timestamp, pairA.StateRoot, pairA.HeaderSignature)
	stateoracle.SubmitHeader(cross(cur), pairB.ChainId, pairB.BlockNumber, pairB.Timestamp, pairB.StateRoot, pairB.HeaderSignature)
	t.Logf("headers: chain %d block %d root %s", poly.ChainId, poly.BlockNumber, poly.StateRoot)
	t.Logf("headers: chain %d blocks %d to %d", pairA.ChainId, pairA.BlockNumber, pairB.BlockNumber)

	// 2. One storage slot of a live Polygon contract, and one empty slot that
	// proves its own absence. Each proof enters the realms as one string, the form
	// that a MsgCall carries.
	liquiditySlot := poly.SlotKeys[0]
	polyAccount := proofString(poly.AccountProof)
	liquidityProof := proofString(poly.SlotProof(liquiditySlot))
	liquidity := stateoracle.VerifyAndStoreSlot(cross(cur), poly.ChainId, poly.BlockNumber,
		poly.Account, liquiditySlot, polyAccount, liquidityProof)
	t.Logf("slot %s of %s at Polygon block %d = %s", liquiditySlot, poly.Account, poly.BlockNumber, liquidity.String())
	emptySlot := poly.SlotKeys[1]
	empty := stateoracle.VerifyAndStoreSlot(cross(cur), poly.ChainId, poly.BlockNumber,
		poly.Account, emptySlot, polyAccount, proofString(poly.SlotProof(emptySlot)))
	t.Logf("slot %s of %s is empty, verified value %s", emptySlot, poly.Account, empty.String())

	// 3. The cumulative price average of the Ethereum pair over the two blocks.
	cumulativeSlot := pairA.SlotKeys[2]
	timestampSlot := pairA.SlotKeys[0]
	accountA, accountB := proofString(pairA.AccountProof), proofString(pairB.AccountProof)
	cumulativeA, cumulativeB := proofString(pairA.SlotProof(cumulativeSlot)), proofString(pairB.SlotProof(cumulativeSlot))
	timestampA, timestampB := proofString(pairA.SlotProof(timestampSlot)), proofString(pairB.SlotProof(timestampSlot))
	average, seconds := stateoracle.VerifyAndComputeTwap(cross(cur), pairA.ChainId,
		pairA.BlockNumber, pairB.BlockNumber, pairA.Account, cumulativeSlot, timestampSlot,
		accountA, cumulativeA, timestampA, accountB, cumulativeB, timestampB)
	price := stateoracle.TwapPrice(average, 12)
	t.Logf("TWAP of %s slot %s over %d seconds: Q112 %s", pairA.Account, cumulativeSlot, seconds, average.String())
	t.Logf("TWAP price: %s (scaled by 1e18)", price.String())

	// 4. A market settles from the verified slot.
	testing.IssueCoins(resolverAddress(), chain.NewCoins(chain.NewCoin("ugnot", 100_000)))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin("ugnot", 100_000)))
	marketId, _ := resolver.CreateStorageMarket(cross(cur),
		"Live demo: Polygon pool liquidity above one", poly.ChainId, poly.Account, liquiditySlot,
		poly.BlockNumber, resolver.GTE, "1", "0", nowPlus(7200), 0, true)
	outcome := resolver.ResolveFromStateOracle(cross(cur), marketId, polyAccount, liquidityProof)
	resolved, yes := pamm.ResolvedOf(marketId)
	t.Logf("storage market %s resolved=%v outcome=%v", marketId, resolved, yes)
	if !resolved || outcome != liquidity.Gte(math.I64(1)) || yes != outcome {
		t.Fatal("the storage market did not settle on the verified liquidity")
	}

	// 5. A market settles from the verified average. The price moves between runs,
	// so the test derives the expected answer from the verified price and checks
	// that the market agrees, whichever side that is.
	threshold := math.ParseDecimal("1400000000000000000000")
	twapMarketId, _ := resolver.CreateTwapMarket(cross(cur),
		"Live demo: USDC/WETH average above 1400 USDC", pairA.ChainId, pairA.Account,
		cumulativeSlot, timestampSlot, pairA.BlockNumber, pairB.BlockNumber, 12, resolver.GTE,
		threshold.String(), "0", nowPlus(7200), 0, true)
	twapOutcome := resolver.ResolveTwapFromStateOracle(cross(cur), twapMarketId,
		accountA, cumulativeA, timestampA, accountB, cumulativeB, timestampB)
	resolvedTwap, yesTwap := pamm.ResolvedOf(twapMarketId)
	t.Logf("average market %s resolved=%v outcome=%v", twapMarketId, resolvedTwap, yesTwap)
	if !resolvedTwap || twapOutcome != price.Gte(threshold) || yesTwap != twapOutcome {
		t.Fatal("the average market did not settle on the verified price")
	}

	// 6. The realm views that a client reads.
	t.Logf("state oracle view:\n%s", stateoracle.Render(""))
}
