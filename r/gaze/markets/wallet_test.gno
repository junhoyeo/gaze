package markets

import (
	"chain"
	"strconv"
	"strings"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func requireText(t *testing.T, page string, texts ...string) {
	t.Helper()
	for _, text := range texts {
		if !strings.Contains(page, text) {
			t.Fatalf("missing %q in %s", text, page)
		}
	}
}

func rejectText(t *testing.T, page string, texts ...string) {
	t.Helper()
	for _, text := range texts {
		if strings.Contains(page, text) {
			t.Fatalf("unexpected %q in %s", text, page)
		}
	}
}

func setFixtureSend(realmName string, amount int64) {
	coins := chain.NewCoins(chain.NewCoin("ugnot", amount))
	testing.IssueCoins(chain.PackageAddress(realmRoot+realmName), coins)
	testing.SetOriginSend(coins)
}

func TestPortfolioAddressAndPageWithTransferredShares(cur realm, t *testing.T) {
	maker, viewer := testutils.TestAddress("portfolio maker"), testutils.TestAddress("portfolio viewer")
	testing.SetRealm(testing.NewUserRealm(maker))
	testing.IssueCoins(viewer, chain.NewCoins(chain.NewCoin("ugnot", 310000)))
	close := time.Now().Unix() + 3600
	start := pamm.MarketCount()
	offset := (start/pageSize + 1) * pageSize
	for i := start; i < offset; i++ {
		pamm.CreateMarket(cross(cur), "Empty portfolio market "+strconv.Itoa(i), maker, "ugnot", close, false)
	}
	id, _ := pamm.CreateMarket(cross(cur), "Book-only portfolio fixture", maker, "ugnot", close, true)
	setFixtureSend("pamm", 900000)
	pamm.Split(cross(cur), id, 900000, maker)
	testing.SetOriginSend(chain.NewCoins())
	shares.Transfer(cross(cur), viewer, id, 123456)
	base := "portfolio/" + viewer.String()
	prev := base
	if offset > pageSize {
		prev += "/" + strconv.Itoa(offset-pageSize)
	}
	target := base + "/" + strconv.Itoa(offset)
	first := Render(prev)
	requireText(t, first, "310000 ugnot", "No wallet or vault balances found in this page", marketsPath(target), marketsPath("orders/"+viewer.String()))
	rejectText(t, first, id, "$help")
	last := Render(target)
	requireText(t, last, "Book&#45;only portfolio fixture", "YES 123456 / NO 0", marketsPath(prev))
	rejectText(t, last, "Next markets", "$help")
	requireText(t, Render("portfolio"), "<g1-address>", "no wallet is connected")
	badChecksum := viewer.String()[:39] + "q"
	if badChecksum == viewer.String() {
		badChecksum = viewer.String()[:39] + "p"
	}
	for _, raw := range []string{"g1invalid", strings.ToUpper(viewer.String()), badChecksum, "<script>"} {
		page := Render("portfolio/" + raw)
		requireText(t, page, "Invalid public address")
		rejectText(t, page, raw)
	}
	for _, raw := range []string{"", "0", "010", strconv.Itoa(offset + pageSize), "99999999999999999999999999999"} {
		requireText(t, Render(base+"/"+raw), "Invalid portfolio page")
	}
	pamm.CloseMarket(cross(cur), id)
	pamm.Resolve(cross(cur), id, true)
	requireText(t, Render(target), "Resolved: YES", "Wallet winnings after resolver fee, before transaction costs: 123456 raw ugnot")
}

func TestPooledLimitPlacementAndBoundedManagement(cur realm, t *testing.T) {
	maker := testutils.TestAddress("pooled maker")
	testing.SetRealm(testing.NewUserRealm(maker))
	id, _ := pamm.CreateMarket(cross(cur), "Book-only pooled fixture", maker, "ugnot", time.Now().Unix()+3600, true)
	setFixtureSend("pamm", 900000)
	pamm.Split(cross(cur), id, 900000, maker)
	testing.SetOriginSend(chain.NewCoins())
	requireText(t, Render(id), marketsPath("limit/"+id))
	place := Render("limit/" + id)
	requireText(t, place, "not individually queued orders", "-send <collateralIn>ugnot", "DepositShares&marketId="+id+"&isYes=true)", "CreateBidPool&marketId="+id+"&buyYes=false)")
	rejectText(t, place, "&priceBps=", "&to=", "&collateralIn=", "&.send=", "&sharesIn=", "pmrouter")
	for i := 1; i <= pageSize; i++ {
		orderbook.DepositShares(cross(cur), id, true, 1000, int64(4900+i), maker)
	}
	setFixtureSend("orderbook", 130000)
	orderbook.CreateBidPool(cross(cur), id, 130000, false, 4300, maker)
	testing.SetOriginSend(chain.NewCoins())
	base := "orders/" + maker.String()
	page := Render(base)
	cursor := orderbook.PositionsPageOf(maker, "", pageSize).NextCursor
	requireText(t, page, "Remaining to withdraw: 1000 raw shares", "WithdrawFromPool&marketId="+id+"&isYes=true&priceBps=4901)", "MigrateAskPosition&marketId="+id+"&isYes=true&oldPriceBps=4901)", marketsPath(base+"/"+cursor))
	rejectText(t, page, "130000 ugnot", "&newPriceBps=", "&sharesToMigrate=", "&to=")
	last := Render(base + "/" + cursor)
	requireText(t, last, "Remaining to withdraw: 130000 ugnot", "WithdrawFromBidPool&marketId="+id+"&isYes=false&priceBps=4300)", "MigrateBidPosition&marketId="+id+"&isYes=false&oldPriceBps=4300)")
	rejectText(t, last, "Next positions", "&newPriceBps=", "&collateralToWithdraw=", "&to=")
	for _, cursor := range []string{"", "a" + strings.Repeat("0", 64), "A" + strings.Repeat("z", 64), "A/other"} {
		requireText(t, Render(base+"/"+cursor), "Invalid position cursor")
	}
	pamm.CloseMarket(cross(cur), id)
	rejectText(t, Render("limit/"+id), "$help")
	last = Render(base + "/" + cursor)
	requireText(t, last, "WithdrawFromBidPool", "Closed, awaiting settlement")
	rejectText(t, last, "MigrateBidPosition")
}

func TestVaultActionsRequireExplicitAccountAndCurrentEligibility(cur realm, t *testing.T) {
	owner := testutils.TestAddress("vault position owner")
	testing.SetRealm(testing.NewUserRealm(owner))
	id, _ := router.BootstrapMarket(cross(cur), "Managed vault fixture", owner, time.Now().Unix()+3600, true, "30", 0, owner)
	setFixtureSend("pamm", 900000)
	pamm.Split(cross(cur), id, 900000, owner)
	testing.SetOriginSend(chain.NewCoins())
	root := "vault/" + id
	base := root + "/" + owner.String()
	noAccount := Render(root)
	requireText(t, noAccount, "Total vault inventory (raw shares): YES 0 / NO 0", "<g1-address>")
	rejectText(t, noAccount, "$help")
	before := Render(base)
	requireText(t, before, "DepositToVaultWithDeadline&marketId="+id+"&isYes=false)", "No recorded deposit to withdraw", "No vault claim is indicated")
	rejectText(t, before, "&shareAmount=", "&receiver=", "&deadline=", "WithdrawFromVaultWithDeadline", "func=ClaimProceeds")
	router.DepositToVault(cross(cur), id, true, 250000, owner)
	cooling := Render(base)
	requireText(t, cooling, "Current vault shares (raw): YES 250000 / NO 0", "seconds remain", "not available until the cooldown ends")
	rejectText(t, cooling, "WithdrawFromVaultWithDeadline", "func=ClaimProceeds")
	portfolioPath := "portfolio/" + owner.String()
	if offset := (pamm.MarketCount() - 1) / pageSize * pageSize; offset > 0 {
		portfolioPath += "/" + strconv.Itoa(offset)
	}
	requireText(t, Render(portfolioPath), "Vault shares (raw): YES 250000 / NO 0", marketsPath(base))
	pamm.CloseMarket(cross(cur), id)
	testing.SkipHeights(20000)
	mature := Render(base)
	requireText(t, mature, "Deposits are closed", "WithdrawFromVaultWithDeadline&marketId="+id+"&isYes=true)", "Settling it may pay zero", "router$help&func=ClaimProceeds&marketId="+id+")")
	rejectText(t, mature, "DepositToVaultWithDeadline", "&vaultShares=", "&deadline=", "&to=", "pamm$help")
	pamm.Resolve(cross(cur), id, false)
	requireText(t, Render(id), "pamm$help&func=Claim&marketId="+id+")")
}
