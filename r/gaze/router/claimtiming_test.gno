package router

import (
	"chain"
	"strconv"
	"testing"

	poolmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// Claim timing (VAULT-SPEC 3.6 and section 7): when a provider claims must not
// change what any provider earns. A claim pays collateral already earned and
// leaves the deposits and the side as they are; after the close it also
// realizes the provider's part of the incentive pot, which the share-time of
// the provider fixed (VAULT-SPEC D6). Every test runs the same operations
// twice, once with extra ClaimProceeds calls, and requires each provider's
// lifetime payout (collateral and shares) and the treasury's sweep to be
// exactly equal.

// payout is what an account received during one run.
type payout struct{ coins, yes, no int64 }

func payoutOf(market string, who address) payout {
	m := pamm.GetMarket(market)
	return payout{coinBalanceOf(who), math.ToInt64(shares.BalanceOf(who, m.Id)),
		math.ToInt64(shares.BalanceOf(who, m.NoId))}
}

func (p payout) minus(q payout) payout {
	return payout{p.coins - q.coins, p.yes - q.yes, p.no - q.no}
}

// claimIfAny claims the collateral a provider has earned, if any. It returns
// whether it claimed.
var claimIfAny = func(cur realm, market string, who address) bool {
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	if _, _, c := PositionOf(market, who); c.IsZero() {
		return false
	}
	ClaimProceeds(cross(cur), market, who)
	return true
}

// closeAndExit closes the market and settles the budget (claiming once more for
// each provider when extra is set), lets every actor leave, resolves YES and
// finalizes. It returns the number of extra claims, every actor's payout over
// the run, and the treasury's sweep.
var closeAndExit = func(cur realm, t *testing.T, market string, actors []address, extra bool,
	start []payout) (int, []payout, int64) {
	claims := 0
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	SettleRebalanceBudget(cross(cur), market)
	checkVaultBooks(t, market, "settlement")
	if extra {
		for _, who := range actors {
			if claimIfAny(cur, market, who) {
				claims++
			}
		}
	}
	for _, who := range actors {
		exitEverything(cur, t, market, who)
	}
	if vaultHasDeposits(market) {
		t.Fatal("a deposit remains after every provider left")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	before := coinBalanceOf(treasuryAddr())
	FinalizeMarket(cross(cur), market)
	out := []payout{}
	for i, who := range actors {
		out = append(out, payoutOf(market, who).minus(start[i]))
	}
	return claims, out, coinBalanceOf(treasuryAddr()) - before
}

// sameLifetimePayouts fails unless the two runs paid every actor exactly the
// same collateral and shares, and the treasury swept exactly the same amount.
func sameLifetimePayouts(t *testing.T, actors []address, base, early []payout,
	baseTreasury, earlyTreasury int64) {
	t.Helper()
	for i := range actors {
		label := "actor " + strconv.Itoa(i)
		near(t, label+" collateral", early[i].coins, base[i].coins, 0)
		near(t, label+" YES shares", early[i].yes, base[i].yes, 0)
		near(t, label+" NO shares", early[i].no, base[i].no, 0)
	}
	near(t, "treasury sweep", earlyTreasury, baseTreasury, 0)
}

// floorRun drives both sides to their floor shares. Two providers hold both
// sides for a while; buyers take all but three shares of each side, so each
// provider holds one and a half shares of each side for a while longer; a
// budget arrives; at the close the budget is divided by the share-time each
// provider supplied, and every provider leaves the side's floor shares in
// fractions. With extra set, every provider claims after the trades and after
// settlement.
var floorRun = func(cur realm, t *testing.T, extra bool) (int, []payout, int64) {
	resetRealm()
	market := pricedClosable(cur, t, "Claim timing floor "+boolString(extra))
	useTestTreasury()
	// Alice buys from the vault; she counts as an actor in case a purchase
	// makes her a provider.
	actors := []address{bob(), carol(), alice()}
	for _, isYes := range []bool{true, false} {
		depositSide(cur, bob(), market, isYes, 30_001)
		depositSide(cur, carol(), market, isYes, 30_000)
	}
	start := []payout{payoutOf(market, bob()), payoutOf(market, carol()), payoutOf(market, alice())}
	testing.SkipHeights(60)
	buyFromVault(cur, market, true, math.I64(59_998))
	buyFromVault(cur, market, false, math.I64(59_998))
	testing.SkipHeights(60)
	claims := 0
	if extra {
		for _, who := range actors {
			if claimIfAny(cur, market, who) {
				claims++
			}
		}
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(80_500)
	FundBudget(cross(cur), market, 80_500)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(10)
	n, out, swept := closeAndExit(cur, t, market, actors, extra, start)
	return claims + n, out, swept
}

// keepTreasury restores the configured treasury after a test that points it at
// treasuryAddr, because tests in later files expect the deploying account.
func keepTreasury() func() {
	saved := treasury
	return func() { treasury = saved }
}

func TestClaimTimingKeepsPayoutsAtTheFloor(cur realm, t *testing.T) {
	defer keepTreasury()()
	_, base, baseTreasury := floorRun(cur, t, false)
	claims, early, earlyTreasury := floorRun(cur, t, true)
	if claims < 4 {
		t.Fatalf("only %d extra claims ran", claims)
	}
	t.Logf("no extra claims: bob %d, carol %d, treasury %d", base[0].coins, base[1].coins, baseTreasury)
	t.Logf("extra claims: bob %d, carol %d, treasury %d", early[0].coins, early[1].coins, earlyTreasury)
	sameLifetimePayouts(t, []address{bob(), carol(), alice()}, base, early, baseTreasury, earlyTreasury)
	// The budget and the sale proceeds go to the providers. The treasury gets
	// only rounding: the winning side's floor share and division remainders.
	if baseTreasury > 10 {
		t.Fatalf("the treasury swept %d", baseTreasury)
	}
}

// lowOwnedRun has little owned inventory and a large budget. Bob and Carol
// deposit YES at a ratio of 999,999 to 3; in the same block a buyer takes all
// but the floor share, so Carol holds 3/1,000,002 of it, and Bob leaves, so his
// fraction of the share becomes ownerless and he supplied no share-time. Only
// Carol's tiny deposit then supplies share-time, and the whole budget of 10^15
// goes to it, so each fine unit of her deposit is worth hundreds of collateral
// units. The pool is deep enough to cover the side's million shares. With
// extra set, every provider claims after Bob leaves and after settlement.
var lowOwnedRun = func(cur realm, t *testing.T, extra bool) (int, []payout, int64) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Claim timing low owned "+boolString(extra), 2_000_000)
	warmUp()
	useTestTreasury()
	actors := []address{bob(), carol(), alice()}
	depositSide(cur, bob(), market, true, 999_999)
	depositSide(cur, carol(), market, true, 3)
	start := []payout{payoutOf(market, bob()), payoutOf(market, carol()), payoutOf(market, alice())}
	buyFromVault(cur, market, true, math.I64(1_000_001))
	exitEverything(cur, t, market, bob())
	exitEverything(cur, t, market, alice())
	if no := getVault(market).no; no.deposits != 0 || !no.exposure().IsZero() {
		t.Fatal("the NO side would take part of the budget")
	}
	if owned := getVault(market).yes.owned(); owned.Gt(dec("10000000000000000000000000000000")) {
		t.Fatalf("owned inventory %s is not small", owned.String())
	}
	claims := 0
	if extra {
		for _, who := range actors {
			if claimIfAny(cur, market, who) {
				claims++
			}
		}
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1_000_000_000_000_000)
	FundBudget(cross(cur), market, 1_000_000_000_000_000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(10)
	n, out, swept := closeAndExit(cur, t, market, actors, extra, start)
	return claims + n, out, swept
}

func TestClaimTimingWithLittleOwnedInventory(cur realm, t *testing.T) {
	defer keepTreasury()()
	_, base, baseTreasury := lowOwnedRun(cur, t, false)
	claims, early, earlyTreasury := lowOwnedRun(cur, t, true)
	if claims < 2 {
		t.Fatalf("only %d extra claims ran", claims)
	}
	t.Logf("no extra claims: carol %d, treasury %d", base[1].coins, baseTreasury)
	t.Logf("extra claims: carol %d, treasury %d", early[1].coins, earlyTreasury)
	sameLifetimePayouts(t, []address{bob(), carol(), alice()}, base, early, baseTreasury, earlyTreasury)
	// Carol's deposit supplied all the share-time, so she takes the budget up
	// to rounding, besides her part of the sale.
	near(t, "Carol's collateral", base[1].coins, 1_000_000_000_000_000, 2)
}

// claimOp is one recorded operation of the randomized claim-timing sequence.
type claimOp struct {
	kind   int
	who    address
	isYes  bool
	amount int64
}

// playClaimOp runs one recorded operation.
var playClaimOp = func(cur realm, market string, op claimOp) {
	testing.SetRealm(testing.NewUserRealm(op.who))
	defer testing.SetOriginSend(chain.NewCoins())
	switch op.kind {
	case 0:
		fundRouter(op.amount)
		MintAndVault(cross(cur), market, op.amount, !op.isYes, op.who)
	case 1:
		ageDeposit(market, op.who)
		WithdrawFromVault(cross(cur), market, op.isYes, op.amount, op.who)
	case 2:
		fundRouter(op.amount)
		Buy(cross(cur), market, op.isYes, op.amount, 0, op.who)
	case 3:
		Sell(cross(cur), market, op.isYes, op.amount, 0, op.who)
	case 4:
		testing.SkipHeights(op.amount)
	case 5:
		fundRouter(op.amount)
		FundBudget(cross(cur), market, op.amount)
	default:
		claimIfAny(cur, market, op.who)
	}
}

// nextClaimOp draws an operation from r and sizes it against the current
// state so that it does not abort. It returns false when the draw is skipped.
var nextClaimOp = func(market string, r *rng, actors []address) (claimOp, bool) {
	op := claimOp{kind: int(r.next(7)), who: actors[r.next(int64(len(actors)))], isYes: r.next(2) == 0}
	v := getVault(market)
	switch op.kind {
	case 0:
		op.amount = 1 + r.next(200_000)
	case 1:
		st := stakeOf(market, op.who, op.isYes)
		if st.amount.IsZero() {
			return op, false
		}
		units := math.ToInt64(v.side(op.isYes).compounded(st))
		op.amount = 1 + units*r.next(16)/10
	case 2:
		price, offered := vaultOffer(market, op.isYes)
		if offered.IsZero() {
			return op, false
		}
		q := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), offered))
		op.amount = math.ToInt64(invoiceFor(q, price))
	case 3:
		// A sale of part of the actor's shares through the pool, as in the
		// sequence of TestRandomRouterSequenceKeepsVaultBooks.
		held := shares.BalanceOf(op.who, sideOf(market, op.isYes))
		if held.IsZero() {
			return op, false
		}
		amount := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), held))
		if QuoteSell(market, op.isYes, amount).IsZero() {
			return op, false
		}
		op.amount = math.ToInt64(amount)
	case 4:
		op.amount = 1 + r.next(60)
	case 5:
		op.amount = 1 + r.next(50_000)
	}
	return op, true
}

// alignToWindowInterval waits until the block time has the residue modulo
// the interval of the pool's window (amm.WindowInterval) that it had at the
// recorded run, so a replay sees the same interval boundaries at the same
// times after its bootstrap.
func alignToWindowInterval(residue int64) {
	for nowUnix()%poolmath.WindowInterval != residue {
		testing.SkipHeights(1)
	}
}

// A randomized sequence like that of TestRandomRouterSequenceKeepsVaultBooks,
// recorded once and replayed with claims inserted at random points (VAULT-SPEC
// 3.6). Every recorded operation runs unchanged in the replay, so a claim must
// not remove a deposit that a later withdrawal uses. The replay starts at the
// same offset from the pool window's interval boundaries, so it repeats every
// vault fill exactly.
func TestClaimTimingInARandomSequence(cur realm, t *testing.T) {
	defer keepTreasury()()
	actors := []address{alice(), bob(), carol(), dave(), erin()}
	starts := func(market string) []payout {
		out := []payout{}
		for _, who := range actors {
			out = append(out, payoutOf(market, who))
		}
		return out
	}

	resetRealm()
	residue := nowUnix() % poolmath.WindowInterval
	market := bootstrapClosable(cur, t, "Claim timing random", deepSeed)
	warmUp()
	useTestTreasury()
	start := starts(market)
	r := &rng{seed: 20261212}
	ops := []claimOp{}
	for len(ops) < 160 {
		op, ok := nextClaimOp(market, r, actors)
		if !ok {
			continue
		}
		playClaimOp(cur, market, op)
		checkVaultBooks(t, market, "recorded op "+strconv.Itoa(op.kind))
		ops = append(ops, op)
	}
	_, base, baseTreasury := closeAndExit(cur, t, market, actors, false, start)

	resetRealm()
	alignToWindowInterval(residue)
	market = bootstrapClosable(cur, t, "Claim timing random replay", deepSeed)
	warmUp()
	start = starts(market)
	insert := &rng{seed: 777}
	claims := 0
	for _, op := range ops {
		for insert.next(3) == 0 {
			if claimIfAny(cur, market, actors[insert.next(int64(len(actors)))]) {
				claims++
			}
		}
		playClaimOp(cur, market, op)
		checkVaultBooks(t, market, "replayed op "+strconv.Itoa(op.kind))
	}
	n, early, earlyTreasury := closeAndExit(cur, t, market, actors, true, start)
	claims += n
	if claims < 20 {
		t.Fatalf("only %d extra claims ran", claims)
	}
	sameLifetimePayouts(t, actors, base, early, baseTreasury, earlyTreasury)
}
