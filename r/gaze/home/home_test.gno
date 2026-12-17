package home

import (
	"chain"
	"strings"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
)

func TestRender(cur realm, t *testing.T) {
	if !strings.Contains(Render(""), "No recent markets are open.") {
		t.Fatal("missing empty state")
	}
	user := testutils.TestAddress("alice")
	testing.SetRealm(testing.NewUserRealm(user))
	fund := func(amount int64) {
		coins := chain.NewCoins(chain.NewCoin("ugnot", amount))
		testing.IssueCoins(chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"), coins)
		testing.SetOriginSend(coins)
	}
	close := time.Now().Unix() + 86400
	router.BootstrapMarket(cross(cur), "Empty?", user, close, false, "30", 0, user)
	page := Render("")
	if !strings.Contains(page, "No pool liquidity.") || strings.Contains(page, "%") {
		t.Fatalf("unfunded market: %s", page)
	}
	fund(20_000_000)
	id, _ := router.BootstrapMarket(cross(cur), "Will it rain?", user, close, false, "30", 20_000_000, user)
	fund(2_000_000)
	router.Buy(cross(cur), id, true, 2_000_000, 0, user)
	page = Render("")
	if !strings.Contains(page, "[Will it rain?](https://gazeprotocol.org/app/live/market/?id="+id+")") ||
		!strings.Contains(page, "YES **54.73%** · NO **45.27%**") ||
		!strings.Contains(page, "18.194224 YES / 22 NO") {
		t.Fatalf("market after YES buy: %s", page)
	}
	testing.SkipHeights(86400 / 5)
	if strings.Contains(Render(""), id) {
		t.Fatal("closed market is still listed")
	}
}

func TestTitle(t *testing.T) {
	if got := title(" \n [x](evil)\r\n## **link** $10\u202e"); got != `\[x\]\(evil\) \#\# \*\*link\*\* \$10` {
		t.Fatalf("unexpected link label: %s", got)
	}
	if title("\t \n") != "Untitled market" || title(strings.Repeat("가", 80)) != strings.Repeat("가", 60)+"…" {
		t.Fatal("empty or long question")
	}
}

func TestUnits(t *testing.T) {
	if shares("1") != "0.000001" || shares("12345678901234567890123456") != "12345678901234567890.123456" ||
		percent(5000) != "50%" || percent(1) != "0.01%" {
		t.Fatal("wrong precision")
	}
}
