// Storage proof markets and cross chain price average markets.
//
// The oracle realm of the port settles a market from a signed report. This file
// adds the trustless path. A market binds to one storage slot of one contract on
// one chain, and any caller can settle it by presenting a Merkle Patricia Trie
// proof that the slot holds the value at a registered block. The proof is checked
// in r/gauge/stateoracle against the state root of that block, so the settlement
// depends on the foreign chain and not on a relayer report or a dispute window.
//
// The second path binds a market to the average of a cumulative price counter over
// two blocks, which is the manipulation resistant form of a price market. See
// docs/STATE-ORACLE-SPEC.md for the derivation.
package resolver

import (
	"gno.land/p/gauge/errors"
	"chain"
	"strconv"
	"strings"

	"gno.land/p/gauge/mpt"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/stateoracle"
)

// StorageCondition binds a market to one storage slot of a foreign contract.
type StorageCondition struct {
	MarketId       string
	ChainId        uint64
	Contract       string
	Slot           string
	BlockNumberMin uint64
	Op             Op
	Threshold      *uint256.Uint
	Upper          *uint256.Uint
	Value          *uint256.Uint
	BlockNumber    uint64
	Settled        bool
}

// TwapCondition binds a market to a cumulative price average over two blocks.
type TwapCondition struct {
	MarketId       string
	ChainId        uint64
	Contract       string
	CumulativeSlot string
	TimestampSlot  string
	BlockA         uint64
	BlockB         uint64
	Decimals       int64
	Op             Op
	Threshold      *uint256.Uint
	Upper          *uint256.Uint
	Average        *uint256.Uint
	Price          *uint256.Uint
	Seconds        int64
	Settled        bool
}

var (
	storageConditions *avl.Tree
	storageIndex      []string
	twapConditions    *avl.Tree
	twapIndex         []string
)

func init() {
	storageConditions = avl.NewTree()
	twapConditions = avl.NewTree()
	storageIndex = make([]string, 0, 16)
	twapIndex = make([]string, 0, 16)
}

// CreateStorageMarket opens a market that settles from a verified foreign storage
// slot and registers the binding in the same call.
func CreateStorageMarket(cur realm, description string, chainId uint64, contractAddr, storageSlot string,
	blockNumberMin uint64, op Op, threshold, upper *uint256.Uint,
	close int64, dispute int64, canClose bool) (string, string) {
	marketId, noId := CreateMarket(cross(cur), description, Scalar, op, threshold, upper, close, dispute, canClose)
	registerStorage(marketId, chainId, contractAddr, storageSlot, blockNumberMin, op, threshold, upper)
	chain.Emit("StorageMarketCreated", "marketId", marketId, "chainId", strconv.FormatUint(chainId, 10),
		"contract", contractAddr, "slot", storageSlot)
	return marketId, noId
}

func registerStorage(marketId string, chainId uint64, contractAddr, storageSlot string,
	blockNumberMin uint64, op Op, threshold, upper *uint256.Uint) {
	if storageConditions.Has(marketId) {
		errors.Fail(errors.State, "storage condition already registered")
	}
	requireBinding(chainId, contractAddr)
	requireSlot(storageSlot)
	if blockNumberMin == 0 {
		errors.Fail(errors.Validation, "block number is zero")
	}
	condition := &StorageCondition{
		MarketId:       marketId,
		ChainId:        chainId,
		Contract:       contractAddr,
		Slot:           storageSlot,
		BlockNumberMin: blockNumberMin,
		Op:             op,
		Threshold:      threshold.Clone(),
		Upper:          upper.Clone(),
		Value:          uint256.Zero(),
	}
	storageConditions.Set(marketId, condition)
	storageIndex = append(storageIndex, marketId)
}

// requireBinding refuses a binding that no proof could ever settle: a zero chain id
// or a contract that is not a 20 byte address.
func requireBinding(chainId uint64, contractAddr string) {
	if chainId == 0 {
		errors.Fail(errors.Validation, "chain id is zero")
	}
	if _, ok := mpt.AddressBytes(contractAddr); !ok {
		errors.Fail(errors.Validation, "contract must be a 20 byte hex address")
	}
}

// requireSlot refuses a storage slot that is not hex of at most 32 bytes and
// returns its 32 byte word, the form that the proof walk reads. A slot needs at
// least one hex digit, because the walk pads an empty slot to slot zero.
func requireSlot(storageSlot string) []byte {
	word, ok := mpt.WordBytes(storageSlot)
	if !ok || strings.TrimPrefix(strings.ToLower(storageSlot), "0x") == "" {
		errors.Fail(errors.Validation, "storage slot must be nonempty hex of at most 32 bytes")
	}
	return word
}

// hasProofBinding reports whether a market settles from a state proof. Such a
// market never takes a relayer report, because the proof is its only source.
func hasProofBinding(marketId string) bool {
	return storageConditions.Has(marketId) || twapConditions.Has(marketId) || payoutConditions.Has(marketId)
}

// StorageConditionOf returns a copy of the storage binding of a market. The copy
// shares no pointer with the stored binding.
func StorageConditionOf(marketId string) (StorageCondition, bool) {
	stored, ok := storageConditionPtr(marketId)
	if !ok {
		return StorageCondition{}, false
	}
	condition := *stored
	condition.Threshold = stored.Threshold.Clone()
	condition.Upper = stored.Upper.Clone()
	condition.Value = stored.Value.Clone()
	return condition, true
}

// storageConditionPtr returns the binding that the realm stores, so that a
// settlement writes through to the table rather than to a copy.
func storageConditionPtr(marketId string) (*StorageCondition, bool) {
	v := storageConditions.Get(marketId)
	if v == nil {
		return nil, false
	}
	return v.(*StorageCondition), true
}

// StorageMarketCount returns the number of storage bound markets.
func StorageMarketCount() int {
	return len(storageIndex)
}

// StorageMarketAt returns the market id at an index.
func StorageMarketAt(i int) (string, bool) {
	if i < 0 || i >= len(storageIndex) {
		return "", false
	}
	return storageIndex[i], true
}

// ResolveFromStateOracle settles a storage bound market from a Merkle proof. The
// caller supplies the proofs of the account and of the slot, the oracle realm
// verifies them against the registered header, and the market resolves on the
// value that the proof establishes.
func ResolveFromStateOracle(cur realm, marketId string, blockNumber uint64,
	accountProof, storageProof []string) bool {
	condition, ok := storageConditionPtr(marketId)
	if !ok {
		errors.Fail(errors.NotFound, "market has no storage binding")
	}
	if condition.Settled {
		errors.Fail(errors.State, "market already settled")
	}
	if blockNumber < condition.BlockNumberMin {
		errors.Fail(errors.Timing, "block is before the minimum of the condition")
	}
	value := stateoracle.VerifyAndStoreSlot(cross(cur), condition.ChainId, blockNumber,
		condition.Contract, condition.Slot, accountProof, storageProof)
	outcome := evaluateValue(condition.Op, value, condition.Threshold, condition.Upper)
	settleMarket(cross(cur), marketId, outcome)
	condition.Value = value.Clone()
	condition.BlockNumber = blockNumber
	condition.Settled = true
	chain.Emit("StorageMarketResolved", "marketId", marketId, "blockNumber",
		strconv.FormatUint(blockNumber, 10), "value", value.String(), "outcome", boolString(outcome))
	return outcome
}

// ResolveFromVerifiedSlot settles a storage bound market from a slot that the
// oracle realm has already verified. It lets a caller pay for the proof once and
// settle several markets from the same read.
func ResolveFromVerifiedSlot(cur realm, marketId string, blockNumber uint64) bool {
	condition, ok := storageConditionPtr(marketId)
	if !ok {
		errors.Fail(errors.NotFound, "market has no storage binding")
	}
	if condition.Settled {
		errors.Fail(errors.State, "market already settled")
	}
	if blockNumber < condition.BlockNumberMin {
		errors.Fail(errors.Timing, "block is before the minimum of the condition")
	}
	value, found := stateoracle.ReadSlot(condition.ChainId, blockNumber, condition.Contract, condition.Slot)
	if !found {
		errors.Fail(errors.NotFound, "slot is not verified at that block")
	}
	outcome := evaluateValue(condition.Op, value, condition.Threshold, condition.Upper)
	settleMarket(cross(cur), marketId, outcome)
	condition.Value = value.Clone()
	condition.BlockNumber = blockNumber
	condition.Settled = true
	chain.Emit("StorageMarketResolved", "marketId", marketId, "blockNumber",
		strconv.FormatUint(blockNumber, 10), "value", value.String(), "outcome", boolString(outcome))
	return outcome
}

// CreateTwapMarket opens a market that settles from a verified cumulative price
// average between two blocks.
func CreateTwapMarket(cur realm, description string, chainId uint64, contractAddr, cumulativeSlot, timestampSlot string,
	blockA, blockB uint64, decimals int64, op Op, threshold, upper *uint256.Uint,
	close int64, dispute int64, canClose bool) (string, string) {
	if blockA == 0 {
		errors.Fail(errors.Validation, "block A is zero")
	}
	if blockB <= blockA {
		errors.Fail(errors.Validation, "block B must be later than block A")
	}
	requireBinding(chainId, contractAddr)
	cumulative := requireSlot(cumulativeSlot)
	if mpt.EqualBytes(cumulative, requireSlot(timestampSlot)) {
		errors.Fail(errors.Validation, "the cumulative slot and the timestamp slot are the same")
	}
	if decimals < 0 || decimals > 36 {
		errors.Fail(errors.Validation, "decimals outside the supported range")
	}
	marketId, noId := CreateMarket(cross(cur), description, Scalar, op, threshold, upper, close, dispute, canClose)
	condition := &TwapCondition{
		MarketId:       marketId,
		ChainId:        chainId,
		Contract:       contractAddr,
		CumulativeSlot: cumulativeSlot,
		TimestampSlot:  timestampSlot,
		BlockA:         blockA,
		BlockB:         blockB,
		Decimals:       decimals,
		Op:             op,
		Threshold:      threshold.Clone(),
		Upper:          upper.Clone(),
		Average:        uint256.Zero(),
		Price:          uint256.Zero(),
	}
	twapConditions.Set(marketId, condition)
	twapIndex = append(twapIndex, marketId)
	chain.Emit("TwapMarketCreated", "marketId", marketId, "chainId", strconv.FormatUint(chainId, 10),
		"contract", contractAddr, "blockA", strconv.FormatUint(blockA, 10), "blockB", strconv.FormatUint(blockB, 10))
	return marketId, noId
}

// TwapConditionOf returns a copy of the average binding of a market. The copy
// shares no pointer with the stored binding.
func TwapConditionOf(marketId string) (TwapCondition, bool) {
	stored, ok := twapConditionPtr(marketId)
	if !ok {
		return TwapCondition{}, false
	}
	condition := *stored
	condition.Threshold = stored.Threshold.Clone()
	condition.Upper = stored.Upper.Clone()
	condition.Average = stored.Average.Clone()
	condition.Price = stored.Price.Clone()
	return condition, true
}

// twapConditionPtr returns the binding that the realm stores.
func twapConditionPtr(marketId string) (*TwapCondition, bool) {
	v := twapConditions.Get(marketId)
	if v == nil {
		return nil, false
	}
	return v.(*TwapCondition), true
}

// TwapMarketCount returns the number of average bound markets.
func TwapMarketCount() int {
	return len(twapIndex)
}

// TwapMarketAt returns the market id at an index.
func TwapMarketAt(i int) (string, bool) {
	if i < 0 || i >= len(twapIndex) {
		return "", false
	}
	return twapIndex[i], true
}

// ResolveTwapFromStateOracle settles an average bound market. The caller supplies
// the proof of the cumulative slot and of the timestamp slot at both blocks, the
// oracle realm verifies them and computes the average, and the market resolves on
// the price that the average decodes to.
func ResolveTwapFromStateOracle(cur realm, marketId string,
	accountProofA []string, cumulativeProofA, timestampProofA []string,
	accountProofB []string, cumulativeProofB, timestampProofB []string) bool {
	condition, ok := twapConditionPtr(marketId)
	if !ok {
		errors.Fail(errors.NotFound, "market has no average binding")
	}
	if condition.Settled {
		errors.Fail(errors.State, "market already settled")
	}
	average, seconds := stateoracle.VerifyAndComputeTwap(cross(cur), condition.ChainId,
		condition.BlockA, condition.BlockB, condition.Contract, condition.CumulativeSlot,
		condition.TimestampSlot,
		accountProofA, cumulativeProofA, timestampProofA,
		accountProofB, cumulativeProofB, timestampProofB)
	return settleTwap(cur, condition, average, seconds)
}

// ResolveTwapFromVerifiedAverage settles an average bound market from an average
// that the oracle realm already recorded for the same contract, slots, and blocks.
// The first market on a range pays for the six proofs, and every later market on
// that range settles without reading a proof.
func ResolveTwapFromVerifiedAverage(cur realm, marketId string) bool {
	condition, ok := twapConditionPtr(marketId)
	if !ok {
		errors.Fail(errors.NotFound, "market has no average binding")
	}
	if condition.Settled {
		errors.Fail(errors.State, "market already settled")
	}
	average, seconds, found := stateoracle.TwapOf(condition.ChainId, condition.BlockA, condition.BlockB,
		condition.Contract, condition.CumulativeSlot, condition.TimestampSlot)
	if !found {
		errors.Fail(errors.NotFound, "average is not recorded for that range")
	}
	return settleTwap(cur, condition, average, seconds)
}

func settleTwap(cur realm, condition *TwapCondition, average *uint256.Uint, seconds int64) bool {
	price := stateoracle.TwapPrice(average, condition.Decimals)
	outcome := evaluateValue(condition.Op, price, condition.Threshold, condition.Upper)
	settleMarket(cross(cur), condition.MarketId, outcome)
	condition.Average = average.Clone()
	condition.Price = price.Clone()
	condition.Seconds = seconds
	condition.Settled = true
	chain.Emit("TwapMarketResolved", "marketId", condition.MarketId, "average", average.String(),
		"price", price.String(), "seconds", strconv.FormatInt(seconds, 10), "outcome", boolString(outcome))
	return outcome
}

// evaluateValue applies the operator of a condition, and the upper bound when the
// condition carries one, to a verified value.
func evaluateValue(op Op, value, threshold, upper *uint256.Uint) bool {
	if !compare(op, value, threshold) {
		return false
	}
	if upper != nil && !upper.IsZero() {
		return value.Lte(upper)
	}
	return true
}

// settleMarket closes the collateral market when it is still open and resolves it.
func settleMarket(cur realm, marketId string, outcome bool) {
	m := getMarket(marketId)
	if m.Finalized {
		errors.Fail(errors.State, "market already settled")
	}
	info := pamm.MarketInfo(marketId)
	if nowUnix() < info.Close {
		if !info.CanClose {
			errors.Fail(errors.Timing, "market is not closed yet")
		}
		pamm.CloseMarket(cross(cur), marketId)
	}
	m.Finalized = true
	m.Outcome = outcome
	pamm.Resolve(cross(cur), marketId, outcome)
	chain.Emit("MarketResolved", "marketId", marketId, "outcome", boolString(outcome))
}

// renderStorage adds the storage and average markets to the realm view.
func renderStorage() string {
	out := "\n## Storage markets\n"
	for i := 0; i < len(storageIndex); i++ {
		condition, ok := StorageConditionOf(storageIndex[i])
		if !ok {
			continue
		}
		out += "\n### " + condition.MarketId + "\n"
		out += "- chain: " + strconv.FormatUint(condition.ChainId, 10) + "\n"
		out += "- contract: " + condition.Contract + "\n"
		out += "- slot: " + condition.Slot + "\n"
		out += "- block at least: " + strconv.FormatUint(condition.BlockNumberMin, 10) + "\n"
		out += "- threshold: " + condition.Threshold.String() + "\n"
		if condition.Settled {
			out += "- value: " + condition.Value.String() + "\n"
			out += "- settled at block: " + strconv.FormatUint(condition.BlockNumber, 10) + "\n"
		}
	}
	out += "\n## Average markets\n"
	for i := 0; i < len(twapIndex); i++ {
		condition, ok := TwapConditionOf(twapIndex[i])
		if !ok {
			continue
		}
		out += "\n### " + condition.MarketId + "\n"
		out += "- chain: " + strconv.FormatUint(condition.ChainId, 10) + "\n"
		out += "- contract: " + condition.Contract + "\n"
		out += "- blocks: " + strconv.FormatUint(condition.BlockA, 10) + " to " +
			strconv.FormatUint(condition.BlockB, 10) + "\n"
		out += "- decimals: " + strconv.FormatInt(condition.Decimals, 10) + "\n"
		out += "- threshold: " + condition.Threshold.String() + "\n"
		if condition.Settled {
			out += "- average: " + condition.Average.String() + "\n"
			out += "- price: " + condition.Price.String() + "\n"
			out += "- seconds: " + strconv.FormatInt(condition.Seconds, 10) + "\n"
		}
	}
	return out
}
