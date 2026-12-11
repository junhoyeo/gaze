// Package gaspm is the metric market factory of Gauge.
//
// It ports GasPM.sol, which builds markets on the EVM base fee. A Gno realm has
// no base fee accessor, so the equivalent series is a reporter fed metric with
// the same statistics the Solidity contract offers: current value, average,
// maximum, minimum, spread, and windowed averages since a market was created.
// The factory keeps the ownership, reward, cooldown, and public creation rules
// of the original.
//
// Derived from z-fi/pm (MIT License, by z0r0z / Ross Campbell,
// https://github.com/z-fi/pm). The economic design is theirs; the Gno
// adaptation is described in docs/PORTING.md. See README.md for the credit.
package gaspm

import (
	"gno.land/p/gauge/errors"
	"chain"
	"chain/banker"
	"chain/runtime"
	"chain/runtime/unsafe"
	"strconv"
	"strings"
	"time"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
)

// Denom is the collateral denom of metric markets.
const Denom = "ugnot"

// WindowSize is the number of observations the statistics run over.
const WindowSize = 32

// Kind is the market condition of a metric market.
type Kind int

const (
	// GTE wins when the value is at or above the threshold.
	GTE Kind = iota
	// LTE wins when the value is at or below the threshold.
	LTE
	// RangeMarket wins when the value stays inside the interval.
	RangeMarket
	// SpreadMarket wins when the max minus min of the window is at least the
	// threshold.
	SpreadMarket
	// AverageMarket wins when the window average is at or above the threshold.
	AverageMarket
)

// Observation is one metric sample.
type Observation struct {
	Value     *uint256.Uint
	Timestamp int64
	Height    int64
}

// Market is the factory record of a metric market.
type Market struct {
	MarketId   string
	Kind       Kind
	Threshold  *uint256.Uint
	Upper      *uint256.Uint
	Window     int
	CreatedAt  int64
	StartIndex int
	// Windowed markets count only the samples recorded after creation.
	Windowed bool
	// StartValue is the metric value when the market opened, and StartHeight
	// is the chain height at that moment.
	StartValue  *uint256.Uint
	StartHeight int64
	Resolved    bool
	Outcome     bool
}

var (
	series       [WindowSize]Observation
	seriesIndex  int
	seriesCount  int
	lastReported int64
	lastReporter address

	markets     *avl.Tree
	marketIndex *avl.Tree
	marketCount int

	owner              address
	rewardAmount       *uint256.Uint
	rewardCooldown     int64
	lastRewardAt       int64
	publicCreation     bool
	reporters          *avl.Tree
	maxRewardSamples   int64
	observationReward  *uint256.Uint
)

func init() {
	markets = avl.NewTree()
	marketIndex = avl.NewTree()
	reporters = avl.NewTree()
	rewardAmount = uint256.Zero()
	observationReward = uint256.Zero()
	rewardCooldown = 3600
	publicCreation = true
}

func thisAddr() address {
	return unsafe.CurrentRealm().Address()
}

func callerAddr() address {
	return unsafe.PreviousRealm().Address()
}

func nowUnix() int64 {
	return time.Now().Unix()
}

func zero() *uint256.Uint {
	return uint256.Zero()
}

func indexKey(i int) string {
	out := strconv.Itoa(i)
	for len(out) < 10 {
		out = "0" + out
	}
	return out
}

// Init sets the owner. It is idempotent for the first caller.
func Init(cur realm) {
	if owner == (address("")) {
		owner = callerAddr()
		chain.Emit("OwnershipTransferred", "owner", owner.String())
	}
}

// Owner returns the factory owner.
func Owner() address {
	return owner
}

func requireOwner() {
	if callerAddr() != owner {
		errors.Fail(errors.Unauthorized, "caller is not the owner")
	}
}

// AddReporter authorizes a metric reporter.
func AddReporter(cur realm, reporter address) {
	if owner != (address("")) {
		requireOwner()
	}
	reporters.Set(reporter.String(), true)
}

// IsReporter reports whether an address may submit observations.
func IsReporter(reporter address) bool {
	return reporters.Has(reporter.String())
}

// Update records a metric observation. Only one observation per block is taken.
func Update(cur realm, value *uint256.Uint) {
	if !IsReporter(callerAddr()) {
		errors.Fail(errors.Unauthorized, "caller is not a reporter")
	}
	height := runtime.ChainHeight()
	if lastReporter == callerAddr() && lastReported == height && seriesCount > 0 {
		errors.Fail(errors.State, "already updated in this block")
	}
	series[seriesIndex] = Observation{Value: value.Clone(), Timestamp: nowUnix(), Height: height}
	seriesIndex = (seriesIndex + 1) % WindowSize
	if seriesCount < WindowSize {
		seriesCount++
	}
	lastReported = height
	lastReporter = callerAddr()
	payObservationReward(cur, callerAddr())
	chain.Emit("Updated", "value", value.String())
}

// Current returns the most recent value.
func Current() *uint256.Uint {
	if seriesCount == 0 {
		return zero()
	}
	idx := seriesIndex - 1
	if idx < 0 {
		idx = WindowSize - 1
	}
	return series[idx].Value.Clone()
}

// Observations returns up to count observations from newest to oldest.
func Observations(count int) []Observation {
	out := []Observation{}
	if count > seriesCount {
		count = seriesCount
	}
	idx := seriesIndex
	for i := 0; i < count; i++ {
		idx--
		if idx < 0 {
			idx = WindowSize - 1
		}
		out = append(out, series[idx])
	}
	return out
}

// ObservationCount returns the number of stored samples.
func ObservationCount() int {
	return seriesCount
}

// stats computes count, sum, max, and min over the newest n samples.
func stats(n int) (int, *uint256.Uint, *uint256.Uint, *uint256.Uint) {
	if n <= 0 || n > seriesCount {
		n = seriesCount
	}
	sum := zero()
	max := zero()
	min := zero()
	for i := 0; i < n; i++ {
		idx := seriesIndex - 1 - i
		for idx < 0 {
			idx += WindowSize
		}
		v := series[idx].Value
		sum = math.Add(sum, v)
		if i == 0 {
			max = v.Clone()
			min = v.Clone()
			continue
		}
		if v.Gt(max) {
			max = v.Clone()
		}
		if v.Lt(min) {
			min = v.Clone()
		}
	}
	return n, sum, max, min
}

// Average returns the average of the newest n samples.
func Average(n int) *uint256.Uint {
	count, sum, _, _ := stats(n)
	if count == 0 {
		return zero()
	}
	return math.Div(sum, math.I64(int64(count)))
}

// Max returns the maximum of the newest n samples.
func Max(n int) *uint256.Uint {
	_, _, max, _ := stats(n)
	return max
}

// Min returns the minimum of the newest n samples.
func Min(n int) *uint256.Uint {
	_, _, _, min := stats(n)
	return min
}

// Spread returns max minus min over the newest n samples.
func Spread(n int) *uint256.Uint {
	_, _, max, min := stats(n)
	return math.Sub(max, min)
}

// SetReward configures the creation reward and its cooldown.
func SetReward(cur realm, amount *uint256.Uint, cooldown int64) {
	requireOwner()
	if cooldown <= 0 {
		errors.Fail(errors.Validation, "invalid cooldown")
	}
	rewardAmount = amount.Clone()
	rewardCooldown = cooldown
	chain.Emit("RewardConfigured", "amount", amount.String(), "cooldown", math.FormatI64(cooldown))
}

// SetPublicCreation toggles whether anyone may create markets.
func SetPublicCreation(cur realm, enabled bool) {
	requireOwner()
	publicCreation = enabled
	chain.Emit("PublicCreationSet", "enabled", boolString(enabled))
}

// TransferOwnership hands the factory to a new owner.
func TransferOwnership(cur realm, next address) {
	requireOwner()
	owner = next
	chain.Emit("OwnershipTransferred", "owner", next.String())
}

// Withdraw sends factory collateral to the owner.
func Withdraw(cur realm, to address, amount *uint256.Uint) {
	requireOwner()
	n := math.ToInt64(amount)
	have := banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
	if have < n {
		errors.Fail(errors.Transfer, "balance below withdrawal")
	}
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), to,
		chain.NewCoins(chain.NewCoin(Denom, n)))
}

// CreateMarket opens a metric market with the supplied condition.
func CreateMarket(
	cur realm, description string, kind Kind, threshold, upper *uint256.Uint, window int, close int64,
) (string, string) {
	if !publicCreation && callerAddr() != owner {
		errors.Fail(errors.State, "creation is restricted")
	}
	if close <= nowUnix() {
		errors.Fail(errors.Validation, "invalid close time")
	}
	if window <= 0 || window > WindowSize {
		errors.Fail(errors.Validation, "invalid window")
	}
	marketId, noId := pamm.CreateMarket(cross(cur), description, thisAddr(), Denom, close, true)
	m := &Market{
		MarketId:    marketId,
		Kind:        kind,
		Threshold:   threshold.Clone(),
		Upper:       upper.Clone(),
		Window:      window,
		CreatedAt:   nowUnix(),
		StartIndex:  seriesIndex,
		StartValue:  Current(),
		StartHeight: runtime.ChainHeight(),
	}
	markets.Set(marketId, m)
	marketIndex.Set(indexKey(marketCount), marketId)
	marketCount++
	payReward(cur)
	return marketId, noId
}

// payReward sends the configured creation reward to the creator when the
// cooldown has elapsed.
func payReward(cur realm) {
	if rewardAmount.IsZero() || lastRewardAt+rewardCooldown > nowUnix() {
		return
	}
	have := banker.NewReadonlyBanker().GetCoin(thisAddr(), Denom)
	if uint256.NewUint(uint64(have)).Lt(rewardAmount) {
		return
	}
	lastRewardAt = nowUnix()
	banker.NewBanker(banker.BankerTypeRealmSend, cur).SendCoins(thisAddr(), callerAddr(),
		chain.NewCoins(chain.NewCoin(Denom, math.ToInt64(rewardAmount))))
	chain.Emit("RewardPaid", "to", callerAddr().String(), "amount", rewardAmount.String())
}

// BatchCreate opens several markets in one call.
func BatchCreate(cur realm, requests []Kind, descriptions []string, thresholds, uppers []*uint256.Uint,
	windows []int, closes []int64) []string {
	if len(requests) != len(descriptions) || len(thresholds) != len(descriptions) ||
		len(uppers) != len(descriptions) || len(windows) != len(descriptions) ||
		len(closes) != len(descriptions) {
		errors.Fail(errors.Validation, "batch length mismatch")
	}
	out := []string{}
	for i := 0; i < len(descriptions); i++ {
		id, _ := CreateMarket(cross(cur), descriptions[i], requests[i], thresholds[i], uppers[i], windows[i], closes[i])
		out = append(out, id)
	}
	return out
}

// Resolve settles a metric market against the recorded series.
func Resolve(cur realm, marketId string) bool {
	m := getMarket(marketId)
	if m.Resolved {
		errors.Fail(errors.State, "already resolved")
	}
	info := pamm.MarketInfo(marketId)
	if nowUnix() < info.Close {
		if !info.CanClose {
			errors.Fail(errors.State, "market is not closed")
		}
		pamm.CloseMarket(cross(cur), marketId)
	}
	outcome := evaluate(m)
	m.Resolved = true
	m.Outcome = outcome
	pamm.Resolve(cross(cur), marketId, outcome)
	chain.Emit("MarketResolved", "marketId", marketId, "outcome", boolString(outcome))
	return outcome
}

func evaluate(m *Market) bool {
	count, windowAvg, windowMax, windowMin := windowMetrics(m)
	if count == 0 && m.Windowed {
		// A window market has no evidence until a sample arrives after it opened.
		return false
	}
	spread := math.Sub(windowMax, windowMin)
	switch m.Kind {
	case GTE:
		return windowMax.Gte(m.Threshold)
	case LTE:
		return windowMin.Lte(m.Threshold)
	case RangeMarket:
		return windowMax.Lte(m.Upper) && windowMin.Gte(m.Threshold)
	case SpreadMarket:
		return spread.Gte(m.Threshold)
	case AverageMarket:
		return windowAvg.Gte(m.Threshold)
	case Peak:
		return windowMax.Gte(m.Threshold)
	case Trough:
		return windowMin.Lte(m.Threshold)
	case VolatilityMarket:
		return spread.Gte(m.Threshold)
	case StabilityMarket:
		return count > 0 && spread.Lte(m.Threshold)
	case SpotMarket:
		return Current().Gte(m.Threshold)
	case BreakoutMarket:
		return Current().Gt(m.Upper)
	case ComparisonMarket:
		return Current().Gte(math.Add(m.StartValue, m.Threshold))
	}
	return false
}

func getMarket(marketId string) *Market {
	v := markets.Get(marketId)
	if v == nil {
		errors.Fail(errors.NotFound, "unknown market")
	}
	return v.(*Market)
}

// Info returns the factory record of a market.
func Info(marketId string) *Market {
	return getMarket(marketId)
}

// MarketCount returns the number of markets.
func MarketCount() int {
	return marketCount
}

// MarketAt returns the market id at an index.
func MarketAt(i int) (string, bool) {
	v := marketIndex.Get(indexKey(i))
	if v == nil {
		return "", false
	}
	return v.(string), true
}

// RewardConfig returns the reward amount and cooldown.
func RewardConfig() (*uint256.Uint, int64) {
	return rewardAmount.Clone(), rewardCooldown
}

// PublicCreation reports whether anyone may create a market.
func PublicCreation() bool {
	return publicCreation
}

func boolString(v bool) string {
	if v {
		return "true"
	}
	return "false"
}

// Render shows the metric series and the factory state.
func Render(path string) string {
	var b strings.Builder
	b.WriteString("# Gauge metric markets\n\n")
	b.WriteString("observations: " + strconv.Itoa(seriesCount) + "\n")
	b.WriteString("current: " + Current().String() + "\n")
	b.WriteString("average: " + Average(seriesCount).String() + "\n")
	b.WriteString("max: " + Max(seriesCount).String() + "\n")
	b.WriteString("min: " + Min(seriesCount).String() + "\n")
	b.WriteString("spread: " + Spread(seriesCount).String() + "\n")
	b.WriteString("public creation: " + boolString(publicCreation) + "\n")
	b.WriteString("markets: " + strconv.Itoa(marketCount) + "\n")
	if path != "" {
		m := getMarket(path)
		b.WriteString("\nmarket " + path + "\n")
		b.WriteString("- kind: " + strconv.Itoa(int(m.Kind)) + "\n")
		b.WriteString("- threshold: " + m.Threshold.String() + "\n")
		b.WriteString("- window: " + strconv.Itoa(m.Window) + "\n")
		b.WriteString("- resolved: " + boolString(m.Resolved) + "\n")
	}
	return b.String()
}
