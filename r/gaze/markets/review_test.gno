package markets

import (
	"chain"
	"strconv"
	"strings"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pmrouter"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
)

// reviewCase is one wallet review route. params lists the entry point's
// parameters after `cur`, in declaration order, and args the exact link
// arguments. tools/live-devnet/test_markets_abi.py checks every params value
// against the realm source, so a renamed or missing parameter fails there
// rather than in a signed transaction.
type reviewCase struct {
	route  string // after "wallet/", with {id} for the market
	query  string // user input, without storage
	params string
	args   string // exact link arguments after func=, with {id}
	send   string // exact ugnot attached, or "" for none
	payee  bool   // explicit recipient from the query (payout warning)
}

var reviewCases = []reviewCase{
	{"router/BuyUnified/{id}/true", "collateralIn=210000&minSharesOut=100&maxPriceBps=9900&deadline={deadline}",
		"marketId buyYes collateralIn minSharesOut maxPriceBps to allowVaultMint deadline",
		"marketId={id}&buyYes=true&collateralIn=210000&minSharesOut=100&maxPriceBps=9900&to=&allowVaultMint=false&deadline={deadline}", "210000", false},
	{"router/SellUnified/{id}", "sellYes=true&sharesIn=100&minOut=5&minPriceBps=99&deadline={deadline}",
		"marketId sellYes sharesIn minOut minPriceBps to deadline",
		"marketId={id}&sellYes=true&sharesIn=100&minOut=5&minPriceBps=99&to=&deadline={deadline}", "", false},
	{"router/MintAndVaultWithDeadline/{id}/false", "collateralIn=300000&deadline={deadline}",
		"marketId collateralIn keepYes to deadline",
		"marketId={id}&collateralIn=300000&keepYes=false&to=&deadline={deadline}", "300000", false},
	{"router/DepositToVaultWithDeadline/{id}/true", "shareAmount=5&deadline={deadline}",
		"marketId isYes shareAmount receiver deadline",
		"marketId={id}&isYes=true&shareAmount=5&receiver=&deadline={deadline}", "", false},
	{"router/WithdrawFromVaultWithDeadline/{id}/false", "vaultShares=7&deadline={far}",
		"marketId isYes vaultShares to deadline",
		"marketId={id}&isYes=false&vaultShares=7&to=&deadline={far}", "", false},
	{"router/ClaimProceeds/{id}", "",
		"marketId to",
		"marketId={id}&to=", "", false},
	{"orderbook/CreateBidPool/{id}/false", "priceBps=4250&collateralIn=140",
		"marketId collateralIn buyYes priceBps to",
		"marketId={id}&collateralIn=140&buyYes=false&priceBps=4250&to=", "140", false},
	{"orderbook/DepositShares/{id}/true", "priceBps=4250&sharesIn=140",
		"marketId isYes sharesIn priceBps to",
		"marketId={id}&isYes=true&sharesIn=140&priceBps=4250&to=", "", false},
	{"orderbook/WithdrawFromPool/{id}/true/4250", "sharesToWithdraw=0",
		"marketId isYes priceBps sharesToWithdraw to",
		"marketId={id}&isYes=true&priceBps=4250&sharesToWithdraw=0&to=", "", false},
	{"orderbook/WithdrawFromBidPool/{id}/false/4250", "collateralToWithdraw=9",
		"marketId isYes priceBps collateralToWithdraw to",
		"marketId={id}&isYes=false&priceBps=4250&collateralToWithdraw=9&to=", "", false},
	{"orderbook/MigrateAskPosition/{id}/true/4250", "newPriceBps=4300&sharesToMigrate=0",
		"marketId isYes oldPriceBps newPriceBps sharesToMigrate to",
		"marketId={id}&isYes=true&oldPriceBps=4250&newPriceBps=4300&sharesToMigrate=0&to=", "", false},
	{"orderbook/MigrateBidPosition/{id}/false/4250", "newPriceBps=4200&collateralToMigrate=0",
		"marketId isYes oldPriceBps newPriceBps collateralToMigrate to",
		"marketId={id}&isYes=false&oldPriceBps=4250&newPriceBps=4200&collateralToMigrate=0&to=", "", false},
	{"orderbook/ClaimProceeds/{id}/true/4250", "",
		"marketId isYes priceBps to",
		"marketId={id}&isYes=true&priceBps=4250&to=", "", false},
	{"orderbook/ClaimBidShares/{id}/false/4250", "",
		"marketId isYes priceBps to",
		"marketId={id}&isYes=false&priceBps=4250&to=", "", false},
	{"orderbook/ExitDepletedAskPool/{id}/true/4250", "",
		"marketId isYes priceBps to",
		"marketId={id}&isYes=true&priceBps=4250&to=", "", false},
	{"orderbook/ExitDepletedBidPool/{id}/false/4250", "",
		"marketId isYes priceBps to",
		"marketId={id}&isYes=false&priceBps=4250&to=", "", false},
}

// orderCases need the orders made by TestEveryWalletRouteBindsTheDocumentedEntryPoint:
// {bid} is a NO bid with 600 ugnot of escrow, {ask} a YES ask with 500 raw
// shares of escrow and 200 ugnot of unclaimed fills. Each is followed by its
// market index and hash and, for a replacement, its escrow.
var orderCases = []reviewCase{
	{"pmrouter/MakeOrder/{id}/false/true", "sharesIn=1000&collateralIn=600&deadline={deadline}&partialFill=true",
		"marketId isYes isBuy sharesIn collateralIn deadline partialFill to",
		"marketId={id}&isYes=false&isBuy=true&sharesIn=1000&collateralIn=600&deadline={deadline}&partialFill=true&to=", "600", false},
	{"pmrouter/MakeOrder/{id}/true/false", "sharesIn=1000&collateralIn=400&deadline={deadline}&partialFill=false",
		"marketId isYes isBuy sharesIn collateralIn deadline partialFill to",
		"marketId={id}&isYes=true&isBuy=false&sharesIn=1000&collateralIn=400&deadline={deadline}&partialFill=false&to=", "", false},
	// A bid replacement attaches only the positive increase over its escrow.
	{"pmrouter/ReplaceOrder/{id}/{bidIndex}/{bid}/600", "sharesIn=1000&collateralIn=700&deadline={deadline}&partialFill=true",
		"orderHash sharesIn collateralIn deadline partialFill expectedEscrow",
		"orderHash={bid}&sharesIn=1000&collateralIn=700&deadline={deadline}&partialFill=true&expectedEscrow=600", "100", false},
	{"pmrouter/ReplaceOrder/{id}/{bidIndex}/{bid}/600", "sharesIn=1000&collateralIn=500&deadline={deadline}&partialFill=true",
		"orderHash sharesIn collateralIn deadline partialFill expectedEscrow",
		"orderHash={bid}&sharesIn=1000&collateralIn=500&deadline={deadline}&partialFill=true&expectedEscrow=600", "", false},
	{"pmrouter/ReplaceOrder/{id}/{askIndex}/{ask}/500", "sharesIn=1000&collateralIn=400&deadline={deadline}&partialFill=true",
		"orderHash sharesIn collateralIn deadline partialFill expectedEscrow",
		"orderHash={ask}&sharesIn=1000&collateralIn=400&deadline={deadline}&partialFill=true&expectedEscrow=500", "", false},
	{"pmrouter/CancelOrder/{id}/{bidIndex}/{bid}", "",
		"orderHash to",
		"orderHash={bid}&to=", "", false},
	{"pmrouter/ClaimProceeds/{id}/{askIndex}/{ask}", "",
		"orderHash to",
		"orderHash={ask}&to=", "", false},
	{"pmrouter/PruneExpiredOrders/{id}/true/false", "limit=5",
		"marketId isYes isBuy cursor limit",
		"marketId={id}&isYes=true&isBuy=false&cursor=&limit=5", "", false},
}

// resolvedCases need a resolved market. pamm refuses an empty address
// (requireReceiver), so the recipient comes from the query.
var resolvedCases = []reviewCase{
	{"pamm/Claim/{id}", "to={account}",
		"marketId to",
		"marketId={id}&to={account}", "", true},
	{"pamm/ClaimAmount/{id}", "amount=12&to={account}",
		"marketId amount to",
		"marketId={id}&amount=12&to={account}", "", true},
}

func (c reviewCase) fill(pairs ...string) reviewCase {
	r := strings.NewReplacer(pairs...)
	c.route, c.query, c.args = r.Replace(c.route), r.Replace(c.query), r.Replace(c.args)
	return c
}

func argNames(args string) []string {
	var names []string
	for _, pair := range strings.Split(args, "&") {
		name, _, _ := strings.Cut(pair, "=")
		names = append(names, name)
	}
	return names
}

// reviewLink returns the Review in Adena href of a rendered page.
func reviewLink(t *testing.T, page string) string {
	t.Helper()
	const open = "[Review in Adena]("
	start := strings.Index(page, open)
	if start < 0 {
		t.Fatalf("no Review in Adena link in %s", page)
	}
	rest := page[start+len(open):]
	return rest[:strings.Index(rest, ")")]
}

func checkReview(t *testing.T, c reviewCase, account, attacker string) {
	t.Helper()
	// Adena maps link arguments to parameters by name, so only the set matters.
	got, want := argNames(c.args), strings.Fields(c.params)
	if len(got) != len(want) {
		t.Fatalf("%s: link arguments %v differ from the entry point parameters %v", c.route, got, want)
	}
	for _, name := range want {
		if !strings.Contains(" "+strings.Join(got, " ")+" ", " "+name+" ") {
			t.Fatalf("%s: link arguments %v lack parameter %s of %v", c.route, got, name, want)
		}
	}
	pkg, rest, _ := strings.Cut(c.route, "/")
	fn, _, _ := strings.Cut(rest, "/")
	query := "?storage=300000"
	if c.query != "" {
		query += "&" + c.query
	}
	page := Render("wallet/" + c.route + query)
	href := reviewLink(t, page)
	expected := webRoot + pkg + "$help&func=" + fn + "&" + c.args
	if c.send != "" {
		expected += "&.send=" + c.send + "ugnot"
	}
	expected += "&.max_deposit=300000ugnot"
	if href != expected {
		t.Fatalf("%s:\n got %s\nwant %s", c.route, href, expected)
	}
	if c.send == "" {
		rejectText(t, href, ".send")
		requireText(t, page, "Send: **0 ugnot** (0.000000 GNOT)", "omit `-send`")
	} else {
		sent, _ := strconv.ParseInt(c.send, 10, 64)
		requireText(t, page, "-send "+c.send+"ugnot", "Send: **"+c.send+" ugnot** ("+gnot(sent)+" GNOT)")
	}
	requireText(t, page, "Storage cap: **300000 ugnot** (0.300000 GNOT")
	if c.payee {
		requireText(t, page, "[!WARNING] Payout recipient", "The payout of this call goes to `"+account+"`")
		return
	}
	rejectText(t, page, "Payout recipient", attacker)
	hasRecipient := false
	for _, name := range strings.Fields(c.params) {
		if name == "to" || name == "receiver" {
			hasRecipient = true
			// The recipient is bound to empty: nothing in the query may set one.
			injected := Render("wallet/" + c.route + query + "&" + name + "=" + attacker)
			rejectText(t, injected, "$help", "Review in Adena", attacker)
		}
	}
	if hasRecipient {
		requireText(t, page, "empty, resolved to the signing account")
		rejectText(t, page, "&to="+account, "&receiver="+account)
	} else {
		rejectText(t, page, "resolved to the signing account")
	}
}

func TestEveryWalletRouteBindsTheDocumentedEntryPoint(cur realm, t *testing.T) {
	owner := testutils.TestAddress("review owner")
	taker := testutils.TestAddress("review taker")
	attacker := testutils.TestAddress("review attacker").String()
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 3600
	id, _ := router.BootstrapMarket(cross(cur), "Review table", owner, close, true, "30", 0, owner)
	setFixtureSend("pamm", 10000)
	pamm.Split(cross(cur), id, 10000, owner)
	testing.SetOriginSend(chain.NewCoins())
	// Order 0 is a NO bid, order 1 a YES ask that a taker fills by half.
	setFixtureSend("pmrouter", 600)
	bid := pmrouter.MakeOrder(cross(cur), id, false, true, 1000, 600, close, false, owner)
	testing.SetOriginSend(chain.NewCoins())
	ask := pmrouter.MakeOrder(cross(cur), id, true, false, 1000, 400, close, true, owner)
	testing.SetRealm(testing.NewUserRealm(taker))
	setFixtureSend("pmrouter", 200)
	pmrouter.FillOrder(cross(cur), ask, 500, taker)
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(owner))
	deadline, far := decimal(close-45), decimal(maxInput)
	pairs := []string{"{id}", id, "{account}", owner.String(), "{deadline}", deadline, "{far}", far,
		"{bid}", bid, "{bidIndex}", "0", "{ask}", ask, "{askIndex}", "1"}
	for _, c := range append(append([]reviewCase{}, reviewCases...), orderCases...) {
		checkReview(t, c.fill(pairs...), owner.String(), attacker)
	}
	resolved, _ := router.BootstrapMarket(cross(cur), "Review table resolved", owner, close, true, "30", 0, owner)
	pamm.CloseMarket(cross(cur), resolved)
	pamm.Resolve(cross(cur), resolved, true)
	pairs[1] = resolved
	for _, c := range resolvedCases {
		checkReview(t, c.fill(pairs...), owner.String(), attacker)
	}
	// A claim to anyone else is allowed (pamm requires an explicit address)
	// but never silent: the warning names that address.
	other := Render("wallet/pamm/Claim/" + resolved + "?storage=300000&to=" + attacker)
	requireText(t, other, "[!WARNING] Payout recipient", "goes to `"+attacker+"`", "to="+attacker)
	rejectText(t, Render("wallet/pamm/Claim/"+resolved+"?storage=300000&to="), "$help")
	// A stranger's cancel or claim link carries no address to redirect to: the
	// contract refuses anyone but the owner, and the page names the owner.
	testing.SetRealm(testing.NewUserRealm(taker))
	cancel := Render("wallet/pmrouter/CancelOrder/" + id + "/0/" + bid + "?storage=300000")
	requireText(t, cancel, "Owner: `"+owner.String()+"`", "&to=&")
	rejectText(t, cancel, taker.String())
}

// A crafted link must not turn into a one-click payment to someone else.
func TestCraftedRecipientCannotReachAnAdenaLink(cur realm, t *testing.T) {
	owner := testutils.TestAddress("crafted owner")
	attacker := testutils.TestAddress("crafted attacker").String()
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 3600
	id, _ := router.BootstrapMarket(cross(cur), "Crafted recipient", owner, close, true, "30", 0, owner)
	deadline := decimal(close - 45)
	crafted := "wallet/router/BuyUnified/" + id + "/true?storage=300000&collateralIn=900000000&minSharesOut=1&maxPriceBps=9999&to=" + attacker + "&deadline=" + deadline
	rejectText(t, Render(crafted), "$help", "Review in Adena", attacker)
	clean := Render(strings.Replace(crafted, "&to="+attacker, "", 1))
	href := reviewLink(t, clean)
	requireText(t, clean, "Send: **900000000 ugnot** (900.000000 GNOT)")
	rejectText(t, href, attacker)
	requireText(t, href, "&to=&allowVaultMint=false&", "&.send=900000000ugnot")
	// Every spelling of the recipient field is refused, not just a valid address.
	for _, bad := range []string{"&to=", "&to=g1typo", "&receiver=" + attacker, "&TO=" + attacker} {
		rejectText(t, Render(strings.Replace(crafted, "&to="+attacker, bad, 1)), "$help")
	}
}

func TestGnotFormatsUgnotWithSixDecimals(t *testing.T) {
	for in, want := range map[int64]string{
		0: "0.000000", 1: "0.000001", 999999: "0.999999", 1000000: "1.000000", 210000: "0.210000",
		1234567890: "1234.567890", 9223372036854775807: "9223372036854.775807",
	} {
		if got := gnot(in); got != want {
			t.Fatalf("gnot(%d) = %s, want %s", in, got, want)
		}
	}
}
