package markets

import (
	"chain"
	"strconv"
	"strings"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
)

func TestBrowsePagesAndUnknownPaths(cur realm, t *testing.T) {
	owner := testutils.TestAddress("directory owner")
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 3600
	var first, last string
	for i := 0; i <= pageSize; i++ {
		id, _ := pamm.CreateMarket(cross(cur), "Directory question "+strconv.Itoa(i), owner, "ugnot", close, false)
		if i == 0 {
			first = id
		}
		last = id
	}
	index := Render("")
	if !strings.Contains(index, ":"+last+")") || strings.Contains(index, ":"+first+")") || !strings.Contains(index, ":page/10)") {
		t.Fatal(index)
	}
	page := Render("page/10")
	if !strings.Contains(page, ":"+first+")") || strings.Contains(page, ":"+last+")") || !strings.Contains(page, "[Newer markets]") {
		t.Fatal(page)
	}
	for _, path := range []string{"garbage", strings.Repeat("a", 64), "page/-1", "page/0", "page/01", "page/1", "page/99999999999999999999999999", "page/99990"} {
		if got := Render(path); !strings.Contains(got, "not found") {
			t.Fatalf("Render(%q): %s", path, got)
		}
	}
}

func TestMarketLifecycleAndPrefills(cur realm, t *testing.T) {
	owner := testutils.TestAddress("render lifecycle")
	coins := chain.NewCoins(chain.NewCoin("ugnot", 10000000))
	testing.SetRealm(testing.NewUserRealm(owner))
	testing.IssueCoins(chain.PackageAddress(realmRoot+"router"), coins)
	testing.SetOriginSend(coins)
	close := time.Now().Unix() + 3600
	id, _ := router.BootstrapMarket(cross(cur), "Will this fixture close?", owner, close, true, "30", 10000000, owner)

	open := Render(id)
	for _, want := range []string{
		"Status: **Open**", closeTime(close), "YES 50.00% / NO 50.00%", "YES 10000000 / NO 10000000", "not an execution quote",
		webRoot + "router$help&func=BuyUnified&marketId=" + id + "&allowVaultMint=false&buyYes=true)",
		webRoot + "router$help&func=BuyUnified&marketId=" + id + "&allowVaultMint=false&buyYes=false)",
		webRoot + "router$help&func=SellUnified&marketId=" + id + ")",
		marketsPath("quote/"+id) + ")",
		marketsPath("fifo/"+id) + ")",
		webRoot + "router$help&func=MintAndVaultWithDeadline&marketId=" + id + "&keepYes=true)",
		webRoot + "router$help&func=MintAndVaultWithDeadline&marketId=" + id + "&keepYes=false)",
		marketsPath("vault/"+id) + ")",
		marketsPath("limit/"+id) + ")",
		"No machine-verifiable settlement rule",
	} {
		if !strings.Contains(open, want) {
			t.Fatalf("missing %q in %s", want, open)
		}
	}
	for _, forbidden := range []string{"&collateralIn=", "&sharesIn=", "&minSharesOut=", "&minOut=", "&minPriceBps=", "&maxPriceBps=", "&to=", "&deadline=", "&.send=", "pamm$help&func=Claim", appRoot + "market/?id="} {
		if strings.Contains(open, forbidden) {
			t.Fatalf("unexpected action or prefill: %s", forbidden)
		}
	}

	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), id)
	closed := Render(id)
	rejectText(t, closed, "MintAndVaultWithDeadline", "func=ClaimAmount")
	if !strings.Contains(closed, "Closed, awaiting settlement") || !strings.Contains(closed, "Manage vault deposits and proceeds") || strings.Contains(closed, "Buy YES") || strings.Contains(closed, "Sell shares") || strings.Contains(closed, "Claim winnings") || strings.Contains(closed, "AMM spot odds:") {
		t.Fatal(closed)
	}
	pamm.Resolve(cross(cur), id, false)
	resolved := Render(id)
	requireText(t, resolved, webRoot+"pamm$help&func=ClaimAmount&marketId="+id+")")
	rejectText(t, resolved, "MintAndVaultWithDeadline", "&amount=", "&to=", "&.send=")
	if !strings.Contains(resolved, "Resolved: NO") || !strings.Contains(resolved, webRoot+"pamm$help&func=Claim&marketId="+id+")") || !strings.Contains(resolved, "Manage vault deposits and proceeds") || strings.Contains(resolved, "Buy YES") || strings.Contains(resolved, "Sell shares") {
		t.Fatal(resolved)
	}
}

func TestNativeMarketAndUntrustedText(cur realm, t *testing.T) {
	owner := testutils.TestAddress("untrusted text")
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 3600
	question := "한국어 [trade](https://example.com)\n<gno-form exec=\"Buy\">"
	id, _ := pamm.CreateMarket(cross(cur), question, owner, "[denom](https://example.com)", close, true)
	for _, rendered := range []string{Render(""), Render(id)} {
		if !strings.Contains(rendered, "한국어 &#91;trade&#93;") || strings.Contains(rendered, "https://example.com") || strings.Contains(rendered, "<gno-form") {
			t.Fatal(rendered)
		}
	}
	if open := Render(id); !strings.Contains(open, "not registered with the Gaze router") || strings.Contains(open, "$help") || strings.Contains(open, "50.00%") {
		t.Fatal(open)
	}
	pamm.CloseMarket(cross(cur), id)
	pamm.Resolve(cross(cur), id, true)
	requireText(t, Render(id), "pamm$help&func=ClaimAmount&marketId="+id+")")
	if text := plainText("한국어 question", 3); text != "한…" {
		t.Fatal(text)
	}
}

func TestUnseededRouterMarketAndScheduledClose(cur realm, t *testing.T) {
	owner := testutils.TestAddress("empty market fixture")
	testing.SetRealm(testing.NewUserRealm(owner))
	id, _ := router.BootstrapMarket(cross(cur), "Unseeded router market", owner, time.Now().Unix()+5, false, "30", 0, owner)
	if open := Render(id); !strings.Contains(open, "unavailable without reserves") || strings.Contains(open, "50.00%") {
		t.Fatal(open)
	}
	testing.SkipHeights(1)
	if closed := Render(id); !strings.Contains(closed, "Closed, awaiting settlement") || strings.Contains(closed, "Buy YES") {
		t.Fatal(closed)
	}
}

func TestProofBindingsAreShownWithoutAssumingUnboundRules(cur realm, t *testing.T) {
	owner := testutils.TestAddress("oracle fixture")
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 3600
	contract := "0x" + strings.Repeat("a", 40)
	slot := "0x" + strings.Repeat("b", 64)
	otherSlot := "0x" + strings.Repeat("c", 64)
	storage, _ := resolver.CreateStorageMarket(cross(cur), "Storage binding example", 1, contract, slot,
		42, resolver.GTE, "2", "3", close, 0, false)
	twap, _ := resolver.CreateTwapMarket(cross(cur), "TWAP binding example", 1, contract, slot, otherSlot,
		42, 56, 0, resolver.LT, "9000000000000000000", "0", close, 0, false)
	payout, _ := resolver.CreatePayoutMarket(cross(cur), "Payout binding example", 137, contract, slot,
		100, "500000000000000000", close, 0, false)
	unbound, _ := pamm.CreateMarket(cross(cur), "Unbound oracle account", chain.PackageAddress(realmRoot+"resolver"), "ugnot", close, false)
	for _, c := range []struct{ id, want string }{
		{storage, "verified EVM storage value is at least 2 and is at most 3. Chain 1, block 42"},
		{twap, "verified time-weighted price (scaled by 10^18) is less than 9000000000000000000. EVM chain 1, blocks 42 and 56, contract `" + contract + "`, cumulative slot `" + slot + "`, timestamp slot `" + otherSlot + "`, decimal adjustment 0."},
		{payout, "verified YES payout fraction (scaled by 10^18) is at least 500000000000000000. EVM chain 137, block 100 or later"},
		{unbound, "No machine-verifiable settlement rule"},
	} {
		if page := Render(c.id); !strings.Contains(page, c.want) {
			t.Fatalf("expected %q: %s", c.want, page)
		}
	}
}
