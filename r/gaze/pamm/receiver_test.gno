package pamm

import (
	"crypto/bech32"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// invalidReceivers returns an empty destination, a typo, and the upper case and
// bech32m spellings of a canonical address, which address.IsValid accepts.
func invalidReceivers(t *testing.T, of address) []address {
	t.Helper()
	_, data, err := bech32.Decode(of.String())
	if err != nil {
		t.Fatalf("decode %s: %v", of.String(), err)
	}
	bech32m, _ := bech32.EncodeM("g", data)
	return []address{"", "g1typo", address(strings.ToUpper(of.String())), address(bech32m)}
}

// resolvedFor opens a closable market of Alice, has Bob split 100,000 in it,
// and resolves it YES, so Bob holds 100,000 winning shares.
var resolvedFor = func(cur realm, t *testing.T, desc string) string {
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), desc, alice(), CollateralUgnot, nowUnix()+3600, true)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, 100_000, bob())
	noFunds()
	testing.SetRealm(testing.NewUserRealm(alice()))
	CloseMarket(cross(cur), marketId)
	Resolve(cross(cur), marketId, true)
	return marketId
}

// TestEntriesRefuseAnInvalidReceiver covers the destination of every entry
// point that mints, pays, or returns shares or collateral to it. A MsgCall
// passes it as a string that nothing checks, and the share ledger and the bank
// keep a balance under any string, so what an entry point sent to a destination
// that no account acts from could never move again. Each entry point aborts
// for an empty destination, a typo, and the upper case and bech32m spellings of
// Carol's address before the payment, a share, or the collateral moves, and
// records no position. A deployment realm may not pass an empty destination
// either. Each entry point then pays Carol's canonical address.
func TestEntriesRefuseAnInvalidReceiver(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	open, openNo := CreateMarket(cross(cur), "Receiver checks", alice(), CollateralUgnot, nowUnix()+7200, false)
	seedLiquidity(cur, t, open, 1_000_000, "30")
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	Split(cross(cur), open, 100_000, bob())
	fund(cur, t, 100_000)
	SplitAndAddLiquidity(cross(cur), open, 100_000, "30", 0, 0, 0, bob(), 0)
	noFunds()
	claimAll := resolvedFor(cur, t, "Receiver checks of a claim")
	claimPart := resolvedFor(cur, t, "Receiver checks of partial claims")
	_, _, _, poolId := PoolKey(open, "30")
	seeded := GetMarketId(bob(), "Receiver checks of a seed", bob(), CollateralUgnot)
	_, _, _, seededPool := amm.PoolKey(seeded, GetNoId(seeded), "30")

	entries := []struct {
		name string
		paid bool
		call func(to address)
	}{
		{"Split", true, func(to address) { Split(cross(cur), open, 10_000, to) }},
		{"BuyYes", true, func(to address) { BuyYes(cross(cur), open, 10_000, 0, 0, "30", to, 0) }},
		{"BuyNo", true, func(to address) { BuyNo(cross(cur), open, 10_000, 0, 0, "30", to, 0) }},
		{"SplitAndAddLiquidity", true, func(to address) {
			SplitAndAddLiquidity(cross(cur), open, 10_000, "30", 0, 0, 0, to, 0)
		}},
		{"CreateMarketAndSeed", true, func(to address) {
			CreateMarketAndSeed(cross(cur), "Receiver checks of a seed", bob(), CollateralUgnot, nowUnix()+3600,
				false, 10_000, "30", 0, to, 0)
		}},
		{"Merge", false, func(to address) { Merge(cross(cur), open, 1_000, to) }},
		{"SellYes", false, func(to address) { SellYes(cross(cur), open, 2_000, 0, 0, 0, "30", to, 0) }},
		{"SellNo", false, func(to address) { SellNo(cross(cur), open, 2_000, 0, 0, 0, "30", to, 0) }},
		{"SellYesForExactCollateral", false, func(to address) {
			SellYesForExactCollateral(cross(cur), open, 1_000, 10_000, 0, "30", to, 0)
		}},
		{"SellNoForExactCollateral", false, func(to address) {
			SellNoForExactCollateral(cross(cur), open, 1_000, 10_000, 0, "30", to, 0)
		}},
		{"RemoveLiquidityToCollateral", false, func(to address) {
			RemoveLiquidityToCollateral(cross(cur), open, "30", 1_000, 0, 0, 0, to, 0)
		}},
		{"Claim", false, func(to address) { Claim(cross(cur), claimAll, to) }},
		{"ClaimAmount", false, func(to address) { ClaimAmount(cross(cur), claimPart, 1_000, to) }},
		{"ClaimMany", false, func(to address) { ClaimMany(cross(cur), []string{claimPart}, to) }},
	}

	state := func() string {
		r0, r1 := amm.Reserves(poolId)
		out := math.FormatI64(ReserveOf(CollateralUgnot)) + " " + math.FormatI64(int64(MarketCount())) + " " +
			r0.String() + " " + r1.String()
		for _, id := range []string{open, claimAll, claimPart} {
			out += " " + GetMarket(id).CollateralLocked.String()
		}
		for _, id := range []string{open, openNo, amm.LpId(poolId), claimAll, claimPart} {
			out += " " + shares.BalanceOf(bob(), id).String()
		}
		return out
	}
	before := state()
	fund(cur, t, 10_000)
	for _, bad := range invalidReceivers(t, carol()) {
		for _, e := range entries {
			testing.SetRealm(testing.NewUserRealm(bob()))
			mustAbortWith(t, e.name+" to "+bad.String(), "VALIDATION invalid receiver address", func() {
				e.call(bad)
			})
		}
		if len(UserMarkets(bad, 10)) != 0 {
			t.Fatalf("a position was recorded for %s", bad.String())
		}
	}
	noFunds()
	for _, e := range entries {
		testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
		mustAbortWith(t, e.name+" by the router to an empty address", "VALIDATION invalid receiver address", func() {
			e.call("")
		})
	}
	if after := state(); after != before {
		t.Fatalf("refused destinations changed the state from %s to %s", before, after)
	}

	holdings := func() string {
		out := math.FormatI64(coinOf(carol()))
		for _, id := range []string{open, openNo, amm.LpId(poolId), amm.LpId(seededPool)} {
			out += " " + shares.BalanceOf(carol(), id).String()
		}
		return out
	}
	for _, e := range entries {
		testing.SetRealm(testing.NewUserRealm(bob()))
		if e.paid {
			fund(cur, t, 10_000)
		}
		held := holdings()
		e.call(carol())
		if holdings() == held {
			t.Fatalf("%s paid carol nothing", e.name)
		}
	}
	noFunds()
	if got := UserMarkets(carol(), 10); len(got) != 1 || got[0] != open {
		t.Fatalf("positions recorded for carol: %v", got)
	}
}
