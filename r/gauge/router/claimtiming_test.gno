package router

import (
	"chain"
	"strconv"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Claim timing (VAULT-SPEC 3.6, section 7 items 13 and 16): when a provider
// claims must not change what any provider earns. A claim pays collateral
// already earned and leaves the deposits and the side as they are. Every test
// runs the same operations twice, once with extra ClaimProceeds calls, and
// requires each provider's lifetime payout (collateral and shares) and the
// treasury's sweep to be exactly equal.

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
	if getVault(market).hasDeposits() {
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

// floorRun is the owner's shape. Two providers hold both sides; buyers take all
// but three shares of each side, so each provider holds one and a half shares
// of each side; a budget arrives; the settlement merge leaves each side at its
// one-share floor, with the providers holding fractions of it. With extra set,
// every provider claims after the trades and after settlement.
var floorRun = func(cur realm, t *testing.T, extra bool) (int, []payout, int64) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Claim timing floor "+boolString(extra), 0)
	useTestTreasury()
	// Alice buys; her purchase may mint its last share, which makes her a
	// provider of the other side too.
	actors := []address{bob(), carol(), alice()}
	for _, isYes := range []bool{true, false} {
		depositSide(cur, bob(), market, isYes, 30_001)
		depositSide(cur, carol(), market, isYes, 30_000)
	}
	start := []payout{payoutOf(market, bob()), payoutOf(market, carol()), payoutOf(market, alice())}
	buyFromVault(cur, market, true, math.I64(59_998))
	buyFromVault(cur, market, false, math.I64(59_998))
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
	FundBudget(cross(cur), market, math.I64(80_500))
	testing.SetOriginSend(chain.NewCoins())
	n, out, swept := closeAndExit(cur, t, market, actors, extra, start)
	return claims + n, out, swept
}

// keepTreasury restores the configured treasury after a test that points it at
// treasuryAddr, because tests in later files expect it unset.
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
// deposit YES at a ratio of 999,999 to 3; a buyer takes all but the floor
// share, so Carol holds 3/1,000,002 of it; Bob leaves, and his fraction of the
// share becomes ownerless. The whole budget of 10^15 then goes to Carol's tiny
// deposit, so each fine unit of her deposit is worth hundreds of collateral
// units. With extra set, every provider claims after Bob leaves and after
// settlement.
var lowOwnedRun = func(cur realm, t *testing.T, extra bool) (int, []payout, int64) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Claim timing low owned "+boolString(extra), 0)
	useTestTreasury()
	actors := []address{bob(), carol(), alice()}
	depositSide(cur, bob(), market, true, 999_999)
	depositSide(cur, carol(), market, true, 3)
	start := []payout{payoutOf(market, bob()), payoutOf(market, carol()), payoutOf(market, alice())}
	buyFromVault(cur, market, true, math.I64(1_000_001))
	// The buy may mint its last share, which gives Alice a NO deposit; she
	// leaves too, so the YES side takes the whole budget.
	exitEverything(cur, t, market, bob())
	exitEverything(cur, t, market, alice())
	if getVault(market).no.takesGains() {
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
	FundBudget(cross(cur), market, math.I64(1_000_000_000_000_000))
	testing.SetOriginSend(chain.NewCoins())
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
		MintAndVault(cross(cur), market, math.I64(op.amount), !op.isYes, op.who)
	case 1:
		ageDeposit(market, op.who)
		WithdrawFromVault(cross(cur), market, op.isYes, math.I64(op.amount), op.who)
	case 2:
		fundRouter(op.amount)
		Buy(cross(cur), market, op.isYes, math.I64(op.amount), zero(), op.who)
	case 3:
		Sell(cross(cur), market, op.isYes, math.I64(op.amount), zero(), op.who)
	case 4:
		RebalanceBootstrapVault(cross(cur), market, zero(), 0)
	case 5:
		fundRouter(op.amount)
		FundBudget(cross(cur), market, math.I64(op.amount))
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
		avail := v.side(op.isYes).forSale()
		if avail.IsZero() {
			return op, false
		}
		q := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), avail))
		op.amount = math.ToInt64(collateralForShares(q, buyPrice(midPrice(market, op.isYes))))
		if op.amount == 0 {
			return op, false
		}
	case 3:
		held := shares.BalanceOf(op.who, sideOf(market, op.isYes))
		amount := math.Min(held, v.side(!op.isYes).forSale())
		amount = math.Min(amount, math.I64(1+r.next(100_000)))
		price := buyPrice(midPrice(market, !op.isYes))
		for !amount.IsZero() && collateralForShares(amount, price).Gt(v.Budget) {
			amount = math.Div(amount, math.I64(2))
		}
		if amount.IsZero() {
			return op, false
		}
		op.amount = math.ToInt64(amount)
	case 5:
		op.amount = 1 + r.next(50_000)
	}
	return op, true
}

// The randomized sequence of item 1, recorded once and replayed with claims
// inserted at random points (VAULT-SPEC section 7 item 16). Every recorded
// operation runs unchanged in the replay, so a claim must not remove a deposit
// that a later withdrawal uses.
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
	market := bootstrapClosable(cur, t, "Claim timing random", 0)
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
	market = bootstrapClosable(cur, t, "Claim timing random replay", 0)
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
	if claims < 30 {
		t.Fatalf("only %d extra claims ran", claims)
	}
	sameLifetimePayouts(t, actors, base, early, baseTreasury, earlyTreasury)
}
