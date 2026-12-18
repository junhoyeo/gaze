package markets

import (
	"chain"
	"strings"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
)

func TestPlainTextDropsFormatCharacters(cur realm, t *testing.T) {
	for _, c := range []struct{ name, in, want string }{
		{"right-to-left override", "Will A beat B\u202e? yes", "Will A beat B&#63; yes"},
		{"zero width space", "Will 10\u200b00 pass", "Will 1000 pass"},
		{"zero width joiner and non-joiner", "a\u200cb\u200dc", "abc"},
		{"isolates and embeddings", "x\u2066y\u2067z\u2068w\u2069 \u202ahi\u202c", "xyzw hi"},
		{"byte order mark and soft hyphen", "\ufeffA\u00adB", "AB"},
		{"tag character", "A\U000e0041B", "AB"},
		{"control character", "A\x07B", "AB"},
		{"only invisible", "\u202e\u200b", "(not provided)"},
	} {
		if got := plainText(c.in, 160); got != c.want {
			t.Fatalf("%s: plainText(%q) = %q, want %q", c.name, c.in, got, c.want)
		}
	}
	hidden := []string{"\u202e", "\u200b", "\u2066", "\u2069", "\u200d"}
	owner := testutils.TestAddress("format owner")
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 3600
	question := "Will A\u202e beat\u200b B\u2066?\u2069\u200d"
	id, _ := router.BootstrapMarket(cross(cur), question, owner, close, true, "30", 0, owner)
	setFixtureSend("pamm", 100000)
	pamm.Split(cross(cur), id, 100000, owner)
	testing.SetOriginSend(chain.NewCoins())
	orderbook.DepositShares(cross(cur), id, true, 1000, 4000, owner)
	ask := pmrouter.MakeOrder(cross(cur), id, true, false, 1000, 400, close, true, owner)
	setFixtureSend("pmrouter", 600)
	bid := pmrouter.MakeOrder(cross(cur), id, false, true, 1000, 600, close, false, owner)
	testing.SetOriginSend(chain.NewCoins())
	account := owner.String()
	deadline := decimal(close - 45)
	pages := map[string]string{
		"directory":      Render(""),
		"detail":         Render(id),
		"limit":          Render("limit/" + id),
		"vault":          Render("vault/" + id + "/" + account),
		"orders":         Render("orders/" + account),
		"form":           Render("wallet/router/SellUnified/" + id),
		"review":         Render("wallet/router/SellUnified/" + id + "?storage=300000&sellYes=true&sharesIn=10&minOut=1&minPriceBps=0&deadline=" + deadline),
		"fifo":           Render("fifo/" + id),
		"individual":     Render("individual/" + account),
		"quote":          Render("quote/" + id + "/buy/yes/900/5000/refund/" + account),
		"sell quote":     Render("quote/" + id + "/sell/no/1000/0/refund/" + account),
		"order form":     Render("wallet/pmrouter/MakeOrder/" + id + "/true/false"),
		"order review":   Render("wallet/pmrouter/MakeOrder/" + id + "/true/false?storage=300000&sharesIn=1000&collateralIn=400&deadline=" + deadline + "&partialFill=true"),
		"replace review": Render("wallet/pmrouter/ReplaceOrder/" + id + "/0/" + ask + "/1000?storage=300000&sharesIn=1000&collateralIn=500&deadline=" + deadline + "&partialFill=true"),
		"cancel review":  Render("wallet/pmrouter/CancelOrder/" + id + "/1/" + bid + "?storage=300000"),
	}
	for name, page := range pages {
		for _, char := range hidden {
			if strings.Contains(page, char) {
				t.Fatalf("%s page keeps %q: %s", name, char, page)
			}
		}
		requireText(t, page, "Will A beat B")
	}
}
