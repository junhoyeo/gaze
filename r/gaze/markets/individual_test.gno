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

func TestIndividualOrderLifecycle(cur realm, t *testing.T) {
	maker := testutils.TestAddress("individual maker")
	taker := testutils.TestAddress("individual taker")
	testing.SetRealm(testing.NewUserRealm(maker))
	close := time.Now().Unix() + 3600
	id, _ := router.BootstrapMarket(cross(cur), "Individual order fixture", maker, close, true, "30", 0, maker)
	setFixtureSend("pamm", 10000)
	pamm.Split(cross(cur), id, 10000, maker)
	testing.SetOriginSend(chain.NewCoins())
	base := "individual/" + maker.String()
	book := "fifo/" + id
	requireText(t, Render(""), marketsPath("individual"))
	requireText(t, Render("portfolio/"+maker.String()), marketsPath(base))
	requireText(t, Render(base), "No individual orders")
	requireText(t, Render("individual/invalid"), "Invalid public address")
	place := Render(book)
	requireText(t, place, "pmrouter$help&func=MakeOrder&marketId="+id+"&isYes=true&isBuy=false)", "MakeOrder&marketId="+id+"&isYes=false&isBuy=true)", "-send <collateralIn>ugnot")
	rejectText(t, place, "&to=", "&partialFill=", "&deadline=", "&sharesIn=", "&collateralIn=")
	hash := pmrouter.MakeOrder(cross(cur), id, true, false, 1000, 400, close, true, maker)
	requireText(t, Render(book), hash, "400 ugnot / 1000 raw shares", "Escrow: 1000 raw shares")
	testing.SetRealm(testing.NewUserRealm(taker))
	setFixtureSend("pmrouter", 200)
	pmrouter.FillOrder(cross(cur), hash, 500, taker)
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(maker))
	partial := Render(base)
	requireText(t, partial, "Escrow: 500 raw shares", "Unclaimed: 0 raw shares and 200 ugnot", "ReplaceOrder&orderHash="+hash+"&expectedEscrow=500)", "CancelOrder&orderHash="+hash+")", "pmrouter$help&func=ClaimProceeds&orderHash="+hash+")")
	rejectText(t, partial, "&to=", "&sharesIn=", "&deadline=")
	fresh := pmrouter.ReplaceOrder(cross(cur), hash, 500, 240, time.Now().Unix()+5, false, 500)
	replaced := Render(base)
	requireText(t, replaced, "ReplaceOrder&orderHash="+fresh+"&expectedEscrow=500)", "ClaimProceeds&orderHash="+hash+")")
	rejectText(t, replaced, "ReplaceOrder&orderHash="+hash, "CancelOrder&orderHash="+hash)
	testing.SkipHeights(2)
	expired := Render(base)
	requireText(t, expired, "Expired", "CancelOrder&orderHash="+fresh+")")
	rejectText(t, expired, "ReplaceOrder")
	pmrouter.ClaimProceeds(cross(cur), hash, maker)
	pmrouter.CancelOrder(cross(cur), fresh, maker)
	rejectText(t, Render(base), "$help")
	for i := 0; i < pageSize; i++ {
		pmrouter.MakeOrder(cross(cur), id, false, false, 100, 50, close, true, maker)
	}
	first := Render(base)
	requireText(t, first, marketsPath(base+"/10"))
	rejectText(t, first, hash)
	requireText(t, Render(base+"/10"), hash, fresh, "First orders page")
	for _, bad := range []string{"", "0", "010", "20", "10/other"} {
		requireText(t, Render(base+"/"+bad), "Invalid orders page")
	}
	pamm.CloseMarket(cross(cur), id)
	rejectText(t, Render(book), "$help")
	requireText(t, Render(base), "Market closed", "CancelOrder")
	rejectText(t, Render(base), "ReplaceOrder")
}

func TestAdenaOrderFunding(cur realm, t *testing.T) {
	maker := testutils.TestAddress("wallet maker")
	testing.SetRealm(testing.NewUserRealm(maker))
	close := time.Now().Unix() + 3600
	id, _ := router.BootstrapMarket(cross(cur), "Order funding", maker, close, true, "30", 0, maker)
	terms := "?storage=10000&sharesIn=100&collateralIn=60&partialFill=true&deadline=" + decimal(close)
	makePath := "wallet/pmrouter/MakeOrder/" + id + "/true/"
	bid := Render(makePath + "true" + terms)
	requireText(t, bid, "&isYes=true&isBuy=true", "&to=&", "&.send=60ugnot&.max_deposit=10000ugnot", "Send: **60 ugnot** (0.000060 GNOT)")
	ask := Render(makePath + "false" + terms)
	requireText(t, ask, "&isYes=true&isBuy=false", "&to=&", "&.max_deposit=10000ugnot")
	rejectText(t, ask, "&.send=")
	rejectText(t, Render(makePath+"true"+terms+"&to="+maker.String()), "$help")
	setFixtureSend("pmrouter", 40)
	hash := pmrouter.MakeOrder(cross(cur), id, true, true, 100, 40, close, true, maker)
	testing.SetOriginSend(chain.NewCoins())
	path := "wallet/pmrouter/ReplaceOrder/" + id + "/0/" + hash + "/"
	requireText(t, Render("individual/"+maker.String()), marketsPath(path+"40"))
	requireText(t, Render(path+"40"+terms), "&expectedEscrow=40&.send=20ugnot&.max_deposit=10000ugnot")
	refund := Render(path + "40" + strings.Replace(terms, "collateralIn=60", "collateralIn=30", 1))
	requireText(t, refund, "Escrow refund: 10 ugnot (0.000010 GNOT)", "&expectedEscrow=40&.max_deposit=10000ugnot")
	rejectText(t, refund, "&.send=")
	rejectText(t, Render(path+"32"+terms), "$help")
	rejectText(t, Render(strings.Replace(path, hash, strings.Repeat("b", 64), 1)+"40"+terms), "$help")
}

func TestUnifiedQuotes(cur realm, t *testing.T) {
	maker := testutils.TestAddress("quote maker")
	testing.SetRealm(testing.NewUserRealm(maker))
	close := time.Now().Unix() + 3600
	unregistered, _ := pamm.CreateMarket(cross(cur), "Not registered for orders", maker, "ugnot", close, true)
	rejectText(t, Render("fifo/"+unregistered), "$help")
	requireText(t, Render("quote/"+unregistered), "require an open router market")
	id, _ := router.BootstrapMarket(cross(cur), "Quote fixture", maker, close, true, "30", 0, maker)
	setFixtureSend("pamm", 10000)
	pamm.Split(cross(cur), id, 10000, maker)
	testing.SetOriginSend(chain.NewCoins())
	orderbook.DepositShares(cross(cur), id, true, 1000, 5000, maker)
	ask := pmrouter.MakeOrder(cross(cur), id, true, false, 1000, 400, close, true, maker)
	setFixtureSend("pmrouter", 600)
	bid := pmrouter.MakeOrder(cross(cur), id, false, true, 1000, 600, close, false, maker)
	testing.SetOriginSend(chain.NewCoins())
	requireText(t, Render("individual/"+maker.String()), "Escrow: 600 ugnot", "positive increase", "all or none")
	base := "quote/" + id
	account := testutils.TestAddress("quote taker").String()
	requireText(t, Render(base), "<buy|sell>", "<refund|mint>")
	buy := Render(base + "/buy/yes/900/5000/refund/" + account)
	requireText(t, buy, `"desiredSharesRaw":"2000"`, `"bookFills":[{"venue":"orders","orderHash":"`+ask, `"venue":"book","orderHash":""`, `"allowVaultMint":false`)
	requireText(t, Render(base+"/buy/no/1000/0/mint/"+account), `"allowVaultMint":true`)
	requireText(t, Render(base+"/sell/no/1000/6000/refund/"+account), `"collateralOutRaw":"600"`, bid)
	requireText(t, Render(base+"/sell/yes/1000/0/refund/"+account), "Quote unavailable")
	for _, bad := range []string{"buy", "sell/no/100/100/mint/" + account, "buy/no/0/1/refund/" + account, "buy/no/1/10000/refund/" + account, "buy/yes/1/100/refund/" + strings.Repeat("!", 40)} {
		requireText(t, Render(base+"/"+bad), "Invalid quote parameters")
	}
	pamm.CloseMarket(cross(cur), id)
	requireText(t, Render(base), "require an open router market")
}
