package router

// Stored records of the vault across growing histories (VAULT-SPEC D8 and
// section 7). tools/storage_counts.sh copies this file into a private copy of
// r/gaze/router and runs it. The regular suite does not run it. The STORAGE
// lines count stored entries, never bytes. The MONEY lines report the
// collateral and the shares every account of a run ends with, so that two
// revisions of the same run can be compared value by value.
//
// Each market of a run has nine providers. Three keep a right at the end: the
// dormant provider keeps its deposit, the pending provider keeps collateral it
// withdrew and did not claim, and the unrealized provider left before the
// close and never claimed its part of the pot. The six others collect
// everything. A refiller refills the YES side before each vault sale, so the
// side crosses scales, and a small pool sale per round updates the pool's
// price history.

import (
	"chain"
	"strconv"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// storageProviders is the number of providers that deposit in each market.
const storageProviders = 9

func storageLP(role string) address {
	return testutils.TestAddress("lp-" + role)
}

// storageCount holds the counts of one measurement.
type storageCount struct {
	markets, stored, deposit, pending, unrealized, collected int
	scaleStored, scaleNeeded, scalePrefix                     int
	checkpoints, poolSnapshots, issuers, routerBalances       int
}

// countStorage counts the stored positions by the right they keep, and for
// each market the scale records of both sides, the router's price
// checkpoints, the pool's price snapshots, the issuer records of the market's
// share ids and the router's nonzero share balances. A scale record is needed
// when it is the side's current scale or lies within sideMaxScaleGap scales
// above the snapshot of a stake that still has a deposit; prefix counts the
// records below the oldest such snapshot.
func countStorage(ids []string) storageCount {
	c := storageCount{markets: len(ids), stored: positions.Size()}
	positions.Iterate("", "", func(_ string, value any) bool {
		p := value.(*Position)
		switch {
		case !p.yes.amount.IsZero() || !p.no.amount.IsZero():
			c.deposit++
		case !p.yes.pending.IsZero() || !p.no.pending.IsZero():
			c.pending++
		case p.yes.participates() || p.no.participates():
			c.unrealized++
		default:
			c.collected++
		}
		return false
	})
	for _, market := range ids {
		v := getVault(market)
		for _, isYes := range []bool{true, false} {
			s := v.side(isYes)
			needed := map[uint64]bool{s.scale: true}
			oldest := s.scale
			positions.Iterate(market+"/", market+"0", func(_ string, value any) bool {
				st := value.(*Position).stake(isYes)
				if st.amount.IsZero() {
					return false
				}
				for k := st.scale; k <= s.scale && k <= st.scale+sideMaxScaleGap; k++ {
					needed[k] = true
				}
				if st.scale < oldest {
					oldest = st.scale
				}
				return false
			})
			c.scaleStored += len(s.sums) + len(s.times)
			c.scaleNeeded += 2 * len(needed)
			c.scalePrefix += 2 * int(oldest)
		}
		c.checkpoints += len(getCheckpoints(market).list)
		poolId, _ := poolFor(market)
		c.poolSnapshots += len(amm.PriceHistory(poolId))
		m := pamm.GetMarket(market)
		for _, id := range []string{m.Id, m.NoId, amm.LpId(poolId)} {
			if shares.IssuerOf(id) != "" {
				c.issuers++
			}
		}
		for _, id := range []string{m.Id, m.NoId} {
			if !shares.BalanceOf(routerAddr(), id).IsZero() {
				c.routerBalances++
			}
		}
	}
	return c
}

// line formats a measurement as key=value pairs. Positions are created once
// per provider and market; reclaimed ones are no longer stored.
func (c storageCount) line(label string, cycles int) string {
	created := storageProviders * c.markets
	var b strings.Builder
	b.WriteString("STORAGE " + label)
	for _, kv := range []struct {
		k string
		v int
	}{
		{"markets", c.markets}, {"cycles", cycles},
		{"positionsCreated", created}, {"positionsStored", c.stored},
		{"live", c.deposit + c.pending + c.unrealized}, {"deposit", c.deposit}, {"pending", c.pending},
		{"unrealized", c.unrealized}, {"collectedStored", c.collected}, {"positionsReclaimed", created - c.stored},
		{"scaleStored", c.scaleStored}, {"scaleNeeded", c.scaleNeeded},
		{"scaleObsolete", c.scaleStored - c.scaleNeeded}, {"scalePrefix", c.scalePrefix},
		{"checkpoints", c.checkpoints}, {"poolSnapshots", c.poolSnapshots},
		{"issuers", c.issuers}, {"routerBalances", c.routerBalances},
	} {
		b.WriteString(" " + kv.k + "=" + strconv.Itoa(kv.v))
	}
	return b.String()
}

// storageBooks fails unless every market's vault books are consistent and the
// router holds exactly the budgets, the sides' sale collateral and pot
// remainders, and every provider's pending collateral of all the markets.
func storageBooks(t *testing.T, ids []string, step string) {
	t.Helper()
	owed := zero()
	for _, market := range ids {
		if !invariantOk(market) {
			t.Fatalf("%s: the books of %s are inconsistent", step, market)
		}
		v := getVault(market)
		owed = math.Add(owed, v.Budget)
		for _, isYes := range []bool{true, false} {
			s := v.side(isYes)
			owed = math.Add(owed, math.Add(s.collateral, s.budgetRemaining()))
		}
	}
	positions.Iterate("", "", func(_ string, value any) bool {
		p := value.(*Position)
		owed = math.Add(owed, math.Add(p.yes.pending, p.no.pending))
		return false
	})
	if !owed.Eq(math.I64(routerBalance())) {
		t.Fatalf("%s: the router holds %d, the books say %s", step, routerBalance(), owed.String())
	}
}

// logMoney logs, for every account of a run, the collateral it received and
// the YES, NO and LP shares it holds of the given markets and their pools. The
// scenario pays collateral in through the router, so an account's collateral is
// what the realms paid it.
func logMoney(t *testing.T, label string, ids, poolIds []string) {
	t.Helper()
	type account struct {
		name string
		addr address
	}
	accounts := []account{}
	for _, role := range []string{"dormant", "pending", "unrealized", "early", "refiller", "late1", "late2",
		"late3", "late4"} {
		accounts = append(accounts, account{role, storageLP(role)})
	}
	accounts = append(accounts, account{"buyer", alice()}, account{"treasury", treasuryAddr()},
		account{"router", routerAddr()}, account{"pamm", pammRealmAddr()},
		account{"amm", chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm")})
	for _, a := range accounts {
		yes, no, lp := zero(), zero(), zero()
		for i, market := range ids {
			m := pamm.GetMarket(market)
			yes = math.Add(yes, shares.BalanceOf(a.addr, m.Id))
			no = math.Add(no, shares.BalanceOf(a.addr, m.NoId))
			lp = math.Add(lp, shares.BalanceOf(a.addr, amm.LpId(poolIds[i])))
		}
		t.Logf("MONEY %s %s collateral=%d yes=%s no=%s lp=%s", label, a.name, coinBalanceOf(a.addr),
			yes.String(), no.String(), lp.String())
	}
}

// storageCollect withdraws every deposit of a provider in a market and claims
// what its position holds, and returns the collateral of the claim.
var storageCollect = func(cur realm, market string, who address) int64 {
	for _, isYes := range []bool{true, false} {
		if p := getPositionIfAny(market, who); p != nil && !p.stake(isYes).amount.IsZero() {
			testing.SetRealm(testing.NewUserRealm(who))
			ageDeposit(market, who)
			WithdrawFromVault(cross(cur), market, isYes, 1<<62, who)
		}
	}
	p := getPositionIfAny(market, who)
	if p == nil {
		return 0
	}
	_, _, claimable := PositionOf(market, who)
	if claimable.IsZero() && !p.yes.participates() && !p.no.participates() {
		return 0
	}
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	return math.ToInt64(ClaimProceeds(cross(cur), market, who))
}

// storageMarket runs one market to its finalization with the given number of
// YES depletion rounds and returns its id.
var storageMarket = func(cur realm, t *testing.T, index, cycles int) string {
	t.Helper()
	market := bootstrapClosable(cur, t, "Storage count "+strconv.Itoa(index)+" over "+strconv.Itoa(cycles), deepSeed)
	warmUp()
	for _, d := range []struct {
		role   string
		isYes  bool
		amount int64
	}{
		{"dormant", true, 1_000}, {"late1", true, 10_000}, {"late2", true, 10_000},
		{"unrealized", false, 3_000}, {"early", false, 4_000}, {"pending", false, 2_000},
		{"late3", false, 10_000}, {"late4", false, 10_000},
	} {
		depositSide(cur, storageLP(d.role), market, d.isYes, d.amount)
	}
	fundBudget(cur, market, 1_000_003)
	passTime(600)
	refiller := storageLP("refiller")
	depositSide(cur, refiller, market, true, 9_000_000)
	for i := 0; i < cycles; i++ {
		if i > 0 {
			depositSide(cur, refiller, market, true, 9_000_000)
		}
		buyFromVault(cur, market, true, getVault(market).yes.forSale())
		if QuoteSell(market, false, math.I64(1_000)).IsZero() {
			t.Fatal("the pool has no route for the refiller's sale")
		}
		testing.SetRealm(testing.NewUserRealm(refiller))
		Sell(cross(cur), market, false, 1_000, 0, refiller)
		passTime(300)
	}
	// Two providers leave before the close and keep their share-time.
	for _, role := range []string{"early", "unrealized"} {
		who := storageLP(role)
		testing.SetRealm(testing.NewUserRealm(who))
		ageDeposit(market, who)
		WithdrawFromVault(cross(cur), market, false, 1<<62, who)
	}
	passTime(600)
	closeEarly(cur, market)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, index%2 == 0)
	FinalizeMarket(cross(cur), market)
	// After the close: early collects its reward, pending withdraws without
	// claiming, five providers collect everything, and dormant and unrealized
	// do nothing.
	storageCollect(cur, market, storageLP("early"))
	pending := storageLP("pending")
	testing.SetRealm(testing.NewUserRealm(pending))
	ageDeposit(market, pending)
	WithdrawFromVault(cross(cur), market, false, 1<<62, pending)
	for _, role := range []string{"refiller", "late1", "late2", "late3", "late4"} {
		storageCollect(cur, market, storageLP(role))
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	return market
}

// storageReturn has the three providers that kept a right collect it, each
// exactly the amount the position view showed, and finalizes the market again.
var storageReturn = func(cur realm, t *testing.T, market string) {
	t.Helper()
	for _, role := range []string{"dormant", "pending", "unrealized"} {
		who := storageLP(role)
		_, _, shown := PositionOf(market, who)
		if paid := storageCollect(cur, market, who); paid != math.ToInt64(shown) {
			t.Fatalf("%s collected %d of the %s it was shown", role, paid, shown.String())
		}
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
}

// checkStorage fails unless the live positions are exactly one of each kept
// right per market and the per-market records are one per market.
func checkStorage(t *testing.T, c storageCount, live int) {
	t.Helper()
	if c.deposit != live || c.pending != live || c.unrealized != live ||
		c.deposit+c.pending+c.unrealized+c.collected != c.stored {
		t.Fatalf("positions: %d stored, %d deposit, %d pending, %d unrealized, %d collected", c.stored,
			c.deposit, c.pending, c.unrealized, c.collected)
	}
	if markets.Size() != c.markets || vaults.Size() != c.markets || feeIds.Size() != c.markets ||
		checkpoints.Size() != c.markets || c.issuers != 3*c.markets {
		t.Fatalf("per-market records: %d markets, %d issuer records", markets.Size(), c.issuers)
	}
}

// Closed markets accumulate: one to eight markets in one history, each with
// sixteen depletion rounds, then a return of the three providers that kept a
// right after 400 days without activity.
func TestStorageCountsAcrossMarkets(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	useTestTreasury()
	pools := amm.PoolCount()
	list, poolIds := []string{}, []string{}
	for i := 1; i <= 8; i++ {
		list = append(list, storageMarket(cur, t, i, 16))
		poolId, _ := poolFor(list[i-1])
		poolIds = append(poolIds, poolId)
		storageBooks(t, list, "market "+strconv.Itoa(i))
		if i == 1 || i == 2 || i == 4 || i == 8 {
			c := countStorage(list)
			checkStorage(t, c, i)
			t.Logf("%s pools=+%d", c.line("history", 16), amm.PoolCount()-pools)
		}
	}
	logMoney(t, "history-A", list, poolIds)
	if amm.PoolCount()-pools != len(list) {
		t.Fatal("a market did not open exactly one pool")
	}
	passTime(400 * 86400)
	for _, market := range list {
		storageReturn(cur, t, market)
	}
	storageBooks(t, list, "return")
	c := countStorage(list)
	checkStorage(t, c, 0)
	if c.scaleStored != 4*len(list) || routerBalance() != 0 {
		t.Fatalf("after the return: %d scale records, router keeps %d", c.scaleStored, routerBalance())
	}
	t.Logf("%s pools=+%d", c.line("returned", 16), amm.PoolCount()-pools)
	logMoney(t, "history-B", list, poolIds)
}

// Activity within one market: zero to thirty-two depletion rounds, each
// followed by the return of the providers that kept a right.
func TestStorageCountsAcrossCycles(cur realm, t *testing.T) {
	defer keepTreasury()()
	// resetRealm forgets the earlier markets, so their pools are kept here.
	all, allPools := []string{}, []string{}
	for _, cycles := range []int{0, 8, 16, 32} {
		resetRealm()
		useTestTreasury()
		list := []string{storageMarket(cur, t, 100+cycles, cycles)}
		poolId, _ := poolFor(list[0])
		all, allPools = append(all, list[0]), append(allPools, poolId)
		storageBooks(t, list, "cycles "+strconv.Itoa(cycles))
		c := countStorage(list)
		checkStorage(t, c, 1)
		t.Logf("%s", c.line("activity", cycles))
		passTime(400 * 86400)
		storageReturn(cur, t, list[0])
		storageBooks(t, list, "return after "+strconv.Itoa(cycles))
		c = countStorage(list)
		checkStorage(t, c, 0)
		if c.scaleStored != 4 || routerBalance() != 0 {
			t.Fatalf("after the return: %d scale records, router keeps %d", c.scaleStored, routerBalance())
		}
		t.Logf("%s", c.line("activity-returned", cycles))
	}
	logMoney(t, "activity-B", all, allPools)
}

// scaleRun refills a bare vault side with 2^62 shares and sells all but one
// share, cycles times. A dormant stake of 1,000 shares joins before the first
// round, or after round joinAfter when it is positive, and the refiller leaves
// at the end. It returns the dormant snapshot scale, the records each index
// holds, the records the dormant stake and the current scale need, and the
// records each index holds after the dormant stake leaves too.
func scaleRun(t *testing.T, cycles, joinAfter int) (uint64, int, int, int) {
	v := newVaultSide()
	dormant, refiller := newSideStake(), newSideStake()
	if joinAfter == 0 {
		v.deposit(dormant, math.I64(1_000))
	}
	refill := new(uint256.Uint).Lsh(uint256.One(), 62)
	for i := 1; i <= cycles; i++ {
		v.deposit(refiller, refill)
		v.advance(60)
		v.sale(v.forSale(), math.I64(1_000))
		if i == joinAfter {
			v.deposit(dormant, math.I64(1_000))
		}
	}
	v.withdraw(refiller, refill)
	if v.deposits != 1 || len(v.sums) != len(v.times) {
		t.Fatalf("deposits %d, %d S and %d T records", v.deposits, len(v.sums), len(v.times))
	}
	snapshot, stored, needed := dormant.scale, len(v.sums), 1
	for k := snapshot; k < v.scale && k <= snapshot+sideMaxScaleGap; k++ {
		needed++
	}
	v.withdraw(dormant, refill)
	if v.deposits != 0 || len(v.sums) != 1 || len(v.times) != 1 {
		t.Fatal("the last withdrawal did not reset the side")
	}
	return snapshot, stored, needed, len(v.sums)
}

// Scale records of one side for a dormant stake that joined at the start or
// halfway, after up to 32 rounds that each cross about two scales.
func TestStorageCountsOfScaleRecords(cur realm, t *testing.T) {
	for _, cycles := range []int{1, 2, 4, 8, 16, 32} {
		joins := []int{0}
		if cycles > 1 {
			joins = append(joins, cycles/2)
		}
		for _, joinAfter := range joins {
			snapshot, stored, needed, after := scaleRun(t, cycles, joinAfter)
			t.Logf("STORAGE scale cycles=%d joinAfter=%d dormantSnapshot=%d stored=%d needed=%d obsolete=%d prefix=%d gap=%d afterLastExit=%d",
				cycles, joinAfter, snapshot, stored, needed, stored-needed, snapshot, stored-needed-int(snapshot), after)
		}
	}
}
