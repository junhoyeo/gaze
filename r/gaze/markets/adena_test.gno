package markets

import (
	"strings"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
)

func TestAdenaResultLookup(t *testing.T) {
	hexHash := strings.Repeat("ab", 32)
	page := onyxLookup("hash=0x" + hexHash)
	requireText(t, page, "https://rpc.onyx.testnets.gno.land/tx?hash=0x"+hexHash+"&prove=false", "ResponseBase.Error")
	requireText(t, onyxLookup("hash=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA%3D"), "hash=0x"+strings.Repeat("00", 32))
	rejectText(t, onyxLookup("hash="+hexHash+"&hash="+hexHash), "https://")
	rejectText(t, onyxLookup("hash=xyz"), "https://")
}

func TestAdenaWalletReview(cur realm, t *testing.T) {
	owner := testutils.TestAddress("wallet owner")
	testing.SetRealm(testing.NewUserRealm(owner))
	close := time.Now().Unix() + 900
	id, _ := router.BootstrapMarket(cross(cur), "Wallet test", owner, close, true, "30", 0, owner)
	mint := "wallet/router/MintAndVaultWithDeadline/" + id + "/true"
	claim := "wallet/pamm/ClaimAmount/" + id
	account := owner.String()
	values := "?to=" + account + "&storage=300000"
	deadline := decimal(close - 45)
	pay := values + "&collateralIn=210000&deadline=" + deadline
	buy := "wallet/router/BuyWithPolicy/" + id + "/false"
	sale := "wallet/router/SellWithSweep/" + id
	requireText(t, Render(id), marketsPath(buy), marketsPath(sale))
	requireText(t, Render(buy+pay+"&minSharesOut=100&maxPriceBps=9900"), "&buyYes=false", "&allowVaultMint=false", "&.send=210000ugnot")
	sell := Render(sale + values + "&sellYes=false&sharesIn=100&minOut=5&minPriceBps=99&deadline=" + deadline)
	requireText(t, sell, "&sellYes=false&sharesIn=100&minOut=5&minPriceBps=99", "&.max_deposit=300000ugnot")
	rejectText(t, sell, "&.send=")
	requireText(t, Render(id), marketsPath(mint))
	requireText(t, Render(mint), `<gno-form path="`+mint+`">`, `name="storage"`, `name="collateralIn"`)
	rejectText(t, Render(mint), "$help", "exec=")
	requireText(t, Render(mint+pay), "Review in Adena", webRoot+"router$help&func=MintAndVaultWithDeadline&marketId="+id+"&collateralIn=210000&keepYes=true&to="+account+"&deadline="+deadline+"&.send=210000ugnot&.max_deposit=300000ugnot)")
	requireText(t, Render("wallet/orderbook/CreateBidPool/"+id+"/false"+values+"&priceBps=4250&collateralIn=140"), "&buyYes=false", "&.send=140ugnot&.max_deposit=300000ugnot)")
	ask := Render("wallet/orderbook/DepositShares/" + id + "/true" + values + "&priceBps=4250&sharesIn=140")
	requireText(t, ask, "&isYes=true&sharesIn=140&priceBps=4250", "&.max_deposit=300000ugnot)")
	rejectText(t, ask, "&.send=")
	for _, bad := range []string{pay + "&.send=10ugnot", pay + "&to=" + account, pay + "&allowVaultMint=true",
		strings.Replace(pay, "210000", "0", 1), strings.Replace(pay, "210000", "1%26.send%3D1ugnot", 1),
		strings.Replace(pay, "210000", "9223372036854775808", 1), strings.Replace(pay, "300000", "10000001", 1),
		strings.Replace(pay, deadline, "1", 1), strings.Replace(pay, account, "not_an_address", 1)} {
		rejectText(t, Render(mint+bad), "$help", "Review in Adena")
	}
	rejectText(t, Render("wallet/router/BootstrapMarket/"+id+values), "$help")
	rejectText(t, Render(claim+values+"&amount=12"), "$help")
	pamm.CloseMarket(cross(cur), id)
	rejectText(t, Render(mint+pay), "$help")
	pamm.Resolve(cross(cur), id, true)
	partial := Render(claim + values + "&amount=12")
	requireText(t, partial, webRoot+"pamm$help&func=ClaimAmount&marketId="+id+"&amount=12&to="+account+"&.max_deposit=300000ugnot)", "Send: **0 ugnot**")
	rejectText(t, partial, "&.send=", "-send 12")
	rejectText(t, Render(claim+values+"&amount=0"), "$help")
}
