package orderbook

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
)

// More than one page across both sides/kinds is returned once, preserving
// every unit, remaining inventory and accrued payout in the existing view.
func TestPositionPagesExactAndBounded(t *testing.T) {
	resetRealm()
	for i := int64(1); i <= 57; i++ {
		yes := i%2 == 0
		ask := newAskPool("page-market", yes, i)
		askId := AskPoolId("page-market", yes, i)
		ask.Account.deposit(positionFor(askPositions, askId, alice()), math.I64(i*10))
		trackAsk(alice(), askId)
		bid := newBidPool("other-market", yes, i)
		bidId := BidPoolId("other-market", yes, i)
		bid.Account.deposit(positionFor(bidPositions, bidId, alice()), math.I64(i*100))
		trackBid(alice(), bidId)
	}
	all := PositionsOf(alice(), 200)
	if len(all) != 114 {
		t.Fatal("fixture did not pass the old global limit")
	}
	for _, size := range []int{1, 17, 100} {
		cursor, n := "", 0
		for {
			page := PositionsPageOf(alice(), cursor, size)
			if len(page.Positions) > size {
				t.Fatal("a page exceeded the bound")
			}
			for _, got := range page.Positions {
				want := all[n]
				if got.PoolId != want.PoolId || got.MarketId != want.MarketId || got.IsYes != want.IsYes || got.IsBid != want.IsBid ||
					!got.Scaled.Eq(want.Scaled) || !got.Withdrawable.Eq(want.Withdrawable) || !got.Pending.Eq(want.Pending) {
					t.Fatal("paging dropped, duplicated or changed a maker position")
				}
				n++
			}
			if !page.HasMore {
				if page.NextCursor != "" || n != len(all) {
					t.Fatal("the last page hid a position")
				}
				break
			}
			if page.NextCursor <= cursor {
				t.Fatal("cursor did not advance")
			}
			cursor = page.NextCursor
		}
	}
	if page := PositionsPageOf(bob(), "", 100); len(page.Positions) != 0 || page.HasMore || page.NextCursor != "" {
		t.Fatal("a page crossed into another owner's index")
	}
}

func positionPageInRealm(cur realm, account address, after string, count int) UserPositionsPage {
	return PositionsPageOf(account, after, count)
}

func TestPositionPagesRejectInvalidCursorOrBound(cur realm, t *testing.T) {
	resetRealm()
	for _, count := range []int{-1, 0, 101} {
		mustAbort(t, "page size", func() { positionPageInRealm(cross(cur), alice(), "", count) })
	}
	for _, cursor := range []string{"../other", "A", "B000000000000000000000000000000000000000000000000000000000000000z"} {
		mustAbort(t, "position cursor", func() { positionPageInRealm(cross(cur), alice(), cursor, 20) })
	}
}
