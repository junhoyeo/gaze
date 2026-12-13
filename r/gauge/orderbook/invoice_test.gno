package orderbook

import (
	"testing"

	"gno.land/p/gauge/math"
)

// The reference computes the invoice from the cumulative quantity, whereas
// the level keeps only a bounded remainder. Zero increments are never executed.
func TestInvoiceSplitsUseOneRoundingPerCycle(t *testing.T) {
	for _, price := range []int64{1, 37, 2500, 3333, 5000, 8751, 9999} {
		var bought, sold, charged, paid, credit, unpaid int64
		for _, size := range []int64{1, 10_001, 5, 21, 111, 3, 7, 1, 10_000, 9_999} {
			ask, nextCredit := askInvoice(math.I64(size), price, credit)
			if !ask.IsZero() {
				charged += math.ToInt64(ask)
				bought += size
				credit = nextCredit
			}
			bid, nextUnpaid := bidInvoice(math.I64(size), price, unpaid)
			if !bid.IsZero() {
				paid += math.ToInt64(bid)
				sold += size
				unpaid = nextUnpaid
			}
			if charged != (bought*price+Bps-1)/Bps || credit != charged*Bps-bought*price ||
				paid != sold*price/Bps || unpaid != sold*price-paid*Bps {
				t.Fatalf("inconsistent cumulative invoices at %d bps after lot %d", price, size)
			}
		}
	}
}

func TestSweepLotsRespectBothInvoiceLimits(t *testing.T) {
	for _, price := range []int64{1, 3001, 5000, 9999} {
		for _, carry := range []int64{0, 99, 9999} {
			for _, depth := range []int64{1, 7, 50_000} {
				for _, remaining := range []int64{1, 3, 80_000} {
					a, c := askLot(math.I64(depth), math.I64(remaining), price, carry)
					q, cost := math.ToInt64(a), math.ToInt64(c)
					if q > depth || cost > remaining || (q == 0) != (cost == 0) ||
						cost != (q*price+Bps-1-carry)/Bps ||
						(q < depth && depth*price > carry && (q+1)*price <= remaining*Bps+carry) {
						t.Fatalf("incorrect ask lot: p=%d carry=%d depth=%d budget=%d", price, carry, depth, remaining)
					}
					b, d := bidLot(math.I64(depth), math.I64(remaining), price, carry)
					q, cost = math.ToInt64(b), math.ToInt64(d)
					if q > remaining || cost > depth || (q == 0) != (cost == 0) ||
						cost != (q*price+carry)/Bps || (cost == depth && ((q-1)*price+carry)/Bps >= depth) ||
						(cost < depth && q < remaining && remaining*price+carry >= Bps) {
						t.Fatalf("incorrect bid lot: p=%d carry=%d depth=%d offered=%d", price, carry, depth, remaining)
					}
				}
			}
		}
	}
}
