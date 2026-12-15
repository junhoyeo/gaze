package amm

import (
	"strings"
	"testing"

	poolmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
)

func snapshotField(fields []string, key string) string {
	for i := 0; i+1 < len(fields); i += 2 {
		if fields[i] == key {
			return fields[i+1]
		}
	}
	return ""
}

// The price chart must use committed YES orientation, and an event reader
// must be able to reconstruct the exact close accumulator through idle time.
func TestPoolSnapshotUsesYesOrientationAndCloseAccumulator(t *testing.T) {
	p := poolmath.NewPool("no", "yes", "30")
	p.Hook.Active, p.Hook.YesIsToken0 = true, false
	p.Hook.State = feehook.MarketState{Close: nowUnix() - 5}
	p.BlockTimestampLast = nowUnix() - 15
	p.Reserve0, p.Reserve1 = math.I64(300), math.I64(100)
	p.YesCumulative = math.I64(123)
	fields := poolSnapshotFields(p)
	if snapshotField(fields, "spotYesBps") != "7500" || snapshotField(fields, "yesProbability") != "750000000000000000" {
		t.Fatal("event price inverted the market's YES orientation")
	}
	if snapshotField(fields, "cumulativeAtClose") != "7500000000000000123" || p.YesCumulative.String() != "123" {
		t.Fatal("close snapshot lost idle-time accrual or wrote pool state")
	}
	p.Reserve0 = math.I64(0)
	fields = poolSnapshotFields(p)
	if snapshotField(fields, "liquid") != "false" || snapshotField(fields, "spotYesBps") != "0" {
		t.Fatal("empty liquidity must not create a plotted market price")
	}
	p.FeeId = strings.Repeat("x", 4097)
	fields = poolSnapshotFields(p)
	if snapshotField(fields, "feeIdOmitted") != "true" || snapshotField(fields, "feeId") != "" {
		t.Fatal("optional fee metadata must not exceed the event attribute limit")
	}
}
