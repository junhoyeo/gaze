# Cross chain state oracle

This document specifies the cross chain state oracle of Gaze: the header
registry in `r/gaze/stateoracle`, the proof verifier in `p/gaze/mpt`, and the
market consumers in `r/gaze/resolver`. It is written for a reviewer who will
read the code next to it, and it states the trust assumptions, the byte formats,
and the arithmetic in enough detail to reimplement a client.

## 1. Motivation and architecture

The upstream resolver reads foreign state through `staticcall`, which a Gno realm
cannot do. The port replaces that read with a signed report and a dispute window.
The report is cheap and it works, but it moves the risk of a market onto the
relayers: a relayer that reports a false value, or two relayers that agree on one,
settle a market wrongly, and every market pays for its own report.

The state oracle removes the report from the settlement path. A foreign chain
commits to its entire state with one 32 byte root per block. If a relayer submits
that root once, any party can prove a single value of that state with the nodes
along one path of the Merkle Patricia Trie, and the proof is checked inside the
realm. A false settlement then requires a false root, not a false report, and one
header serves every market on that chain and block.

The system has three layers.

```
Layer 1  r/gaze/stateoracle   header registry      (chainId, blockNumber) -> (timestamp, stateRoot)
Layer 2  p/gaze/mpt           proof verifier       (stateRoot, key, proof) -> value
Layer 3  r/gaze/resolver      market consumers     (chainId, contract, slot, block) -> outcome
```

Layer 1 answers one question: which state root belongs to which block of which
chain. Layer 2 answers one question: which value does this root give to this key.
Layer 3 binds a market to a key and a comparison, and settles the market from the
verified value. A consumer never parses a proof and never trusts a report.

The data flow of a settlement is:

```
relayer        SubmitHeader(chainId, blockNumber, timestamp, stateRoot, sig)
                    |
                    v
        header table: (chain, block) -> stateRoot
                    |
caller         VerifyAndStoreSlot(chainId, block, contract, slot, accountProof, storageProof)
                    |
                    v
        p/gaze/mpt: keccak(address) -> account -> storageRoot
                     keccak(slot)    -> storage proof -> value
                    |
                    v
        slot cache: (chain, block, contract, slot) -> value
                    |
caller         ResolveFromStateOracle(marketId, accountProof, storageProof)
                    |
                    v
        r/gaze/resolver: compare(value, threshold) -> pamm.Resolve -> pamm.Claim
```

The market names the block, so `ResolveFromStateOracle` verifies the proofs
against the header of that block and takes no block from its caller. The slot
cache is the reason one header serves many markets. The first caller pays for the
proof and every later market reads the cached value through `ReadSlot`, which
also makes `ResolveFromVerifiedSlot` sufficient for the second and later markets
on the same slot and block. The average record does the same for price
averages: `ResolveTwapFromVerifiedAverage` settles every later market on a range
without a proof.

## 2. Header finality and upgradeability

A header is the only trust anchor of the system. Everything downstream is a pure
function of the root, so the security of the system equals the security of the
header set.

### 2.1 The attestation of today

The registry accepts a header when a registered relayer signs the payload

```
HeaderPayload(chainId, blockNumber, timestamp, stateRoot)
  = "<chainId>|<blockNumber>|<timestamp>|<stateRoot>"
```

with an Ed25519 key and the signature covers the exact bytes of that string. The
registry stores the lowercase hexadecimal form of the root, so a client that
formats the payload from a JSON response reproduces the signed bytes.

The owner of the registry, the account that deployed it, controls the relayer
set, the signature requirement, and the quorum, and hands the role over with
`TransferOwnership`, which requires a canonical address. `SetThreshold` raises
the number of distinct relayer keys that a header needs, up to the number of
distinct keys registered, and `SubmitHeaderBundle` accepts a comma separated
list of `address:signature` attestations where every signer must be registered
and no key counts twice, even when the owner registered it under two addresses
or in two spellings. The registry stores each key as its 32 bytes in 64 lower
case hex digits and counts keys by those bytes. `SetRequireSignature(false)`
lifts the requirement, which is appropriate only on a local chain where the
submission path is already controlled, and the default keeps the requirement in
force.

The registry rejects a second header for a block that carries a different root and
treats a repeated header with the same root as a no operation. The first rule
prevents a relayer from rewriting history inside the registry, and the second makes
submission idempotent for concurrent clients.

### 2.2 The upgrade path

The three layers meet at one interface:

```go
func HeaderOf(chainId, blockNumber uint64) (Header, bool)
```

Layer 2 and layer 3 read a header and never see how it was attested. The
attestation can therefore be replaced without touching a consumer:

1. A light client of the foreign consensus. A Tendermint chain can be verified
   from validator signatures and a trusted validator set, and the CometBLS
   verifier that the Gnoland ecosystem uses for cross chain proofs is the
   intended drop in on that side.
2. A sync committee verifier for Ethereum, which checks the aggregate signature of
   the next committee against the current one and yields a header root at the
   cost of one pair of committee updates.
3. A zero knowledge proof of the header and of a batch of storage proofs, which
   removes the per slot gas cost of the walk in layer 2.

Each of those replaces the body of `SubmitHeader` and keeps the header table. The
events, the slot cache, the TWAP record, and every market that reads them stay as
they are, which is the property the separation exists for.

### 2.3 Finality depth

A storage market names one **exact** proof block, `BlockNumber`, when it opens,
and an average market names its two blocks. Settlement reads those blocks and no
others. The proof entry verifies the proofs against the header of the market's
block, and the cache entry reads the value or the average recorded for exactly
that block, so a value at another height never settles the market, earlier or
later. For example, a storage market on block 1,000 refuses the values at block
999 and at block 1,200, even when both headers are registered. The block number
does not count confirmations, compare the block with a canonical tip, or verify
consensus finality.

A payout market is the one exception: its `BlockNumberMin` is a lower bound.
Section 5.3 states why a lower bound still gives that market one answer.

Relayers must apply the source chain's finality policy **before** attesting each
header, including both endpoints of a price average. The registry rejects a
different root for the same chain and height. There is no header replacement
procedure or proof challenge window. A market close time limits when settlement
can occur; it does not make an already registered root reversible.

## 3. Storage proofs

A proof is the answer of `eth_getProof` for one account and one or more storage
slots, expressed as a list of hexadecimal nodes. This section states what the
verifier accepts and why.

### 3.1 RLP

Every trie node is RLP encoded, so the decoder is the first gate.

| Input | Encoding |
| --- | --- |
| one byte below 0x80 | the byte itself |
| string of 0 to 55 bytes | `0x80 + length` then the bytes |
| longer string | `0xb7 + lengthOfLength`, the length, then the bytes |
| list with 0 to 55 payload bytes | `0xc0 + length` then the items |
| longer list | `0xf7 + lengthOfLength`, the length, then the items |

The decoder rejects a byte string of one byte below 0x80 that was wrapped in a
header, a long form header whose length fits the short form, a length with a
leading zero byte, a payload that runs past the buffer, and any byte after a
complete item. Those forms never appear in a canonical encoding, and accepting
them would let a caller present two encodings of one node.

### 3.2 Node shapes and the hex prefix

A node is one of three shapes.

1. A branch holds sixteen child references and one value. Item 16 is the value of
   the empty remainder of the key.
2. A leaf holds a path and a value.
3. An extension holds a path and one child reference.

The path of a leaf or an extension is a sequence of nibbles packed two per byte.
The high nibble of the first byte carries the flag: zero for an even extension,
one for an odd extension, two for an even leaf, and three for an odd leaf. An odd
path stores its first nibble in the low half of the flag byte, and an even path
leaves that half at zero. The decoder rejects a flag above three and an even path
with a non zero low half.

### 3.3 References and hashing

An embedded child is a nested RLP list whose entire encoding is shorter than
32 bytes. The parent includes that list directly, without wrapping its encoding
as a byte string. A nonempty byte-string reference is exactly the 32-byte
Keccak-256 digest of the child encoding. An empty string marks an absent branch
child.

The verifier checks the hash of every node that it reaches through a hash
reference, including a node shorter than 32 bytes that a parent references by
hash. It does not decide by the length of the node it holds, because a parent that
stores a hash has committed to that hash regardless of the size of the child.

### 3.4 The walk

The verifier walks the proof from the root.

1. Start with the root hash as the expected reference and the first node.
2. Recompute the hash and compare it with the expected reference.
3. Decode the node and read the next nibble.
4. At a branch, follow the child of that nibble and lose one nibble. An empty child
   proves absence. With no nibble left, the branch value is the answer.
5. At an extension, require that the path is a prefix of the remaining nibbles,
   drop the path, and follow the child.
6. At a leaf, require that the path equals the remaining nibbles exactly. A
   mismatch proves absence.

The result is a value, a presence flag, and a validity flag. Absence and validity
are different facts: a branch without a child is a valid proof that the key holds
no value, and a hash mismatch is an invalid proof that says nothing. The realm
turns a false validity into the `PROOF` abort and turns a false presence into a
zero value, which is the value of a slot that was never written.

### 3.5 Account and storage keys

The account trie is keyed by the Keccak-256 digest of the twenty byte address, and
the value is the RLP list `[nonce, balance, storageRoot, codeHash]`. The storage
trie of an account is keyed by the Keccak-256 digest of the 32 byte slot word, and
the value is the RLP encoding of the integer that the slot holds, with leading
zeros removed.

`VerifyAccountProof` returns the storage root, the nonce, the balance, and the code
hash. `VerifyStorageSlotIn` takes that storage root and one storage slot so that a
caller verifies the account once and reads several slots of the same account at the
same block, which is what the price average needs.

Two helpers cover the absence case. `AccountExists` is true only for a valid proof
of a present account, and `ProveAbsent` is true only for a valid proof of an
absent one. A caller that reads a balance decides which of the two answers it
accepts.

### 3.6 Recorded evidence

The repository replays six captures taken from public nodes with
`tools/fetch_eth_proof.py`. The test suite verifies them with the same code that a
realm runs.

| Fixture | Chain | Block | Contract | Key | Value |
| --- | --- | --- | --- | --- | --- |
| `EthereumPairA` | 1 | 26603408 | Uniswap V2 USDC/WETH | slot 8 | packed reserves and update time |
| `EthereumPairA` | 1 | 26603408 | Uniswap V2 USDC/WETH | slot 9 | price0CumulativeLast |
| `EthereumPairA` | 1 | 26603408 | Uniswap V2 USDC/WETH | slot 10 | price1CumulativeLast |
| `EthereumPairB` | 1 | 26603418 | Uniswap V2 USDC/WETH | slots 8, 9, 10 | the same keys at the later block |
| `EthereumWETH` | 1 | 26603419 | WETH9 | keccak(holder, slot 3) | 2176977416040445173 |
| `PolygonPool` | 137 | 98829170 | Uniswap V3 USDC/WETH | slot 4 | 7411034958572527 |
| `PolygonPool` | 137 | 98829170 | Uniswap V3 USDC/WETH | slot 6 | absent, proof of exclusion |
| `EthereumAbsent` | 1 | 26603469 | 0x55ab31a2e349d7b8281659c62faaf46486cbe680 | account | absent, proof of exclusion |
| `PolygonCTF` | 137 | 98850642 | Polymarket ConditionalTokens | YES numerator and denominator of a resolved YES condition | 1 and 1 |
| `PolygonCTF` | 137 | 98850642 | Polymarket ConditionalTokens | the same slots of a resolved NO condition | 0 (exclusion) and 1 |
| `PolygonCTF` | 137 | 98850642 | Polymarket ConditionalTokens | the same slots of an open condition | 0 and 0, both exclusions |

The Ethereum capture uses the canonical storage layout of the pair: slot 0 holds
the LP token supply, slot 1 the LP balances, slot 2 the allowances, slot 3 the
permit domain separator, slot 4 the nonces, slot 5 the factory, slot 6 token0,
slot 7 token1, slot 8 the packed reserves with the timestamp of the last update,
slot 9 the cumulative price of token0, slot 10 the cumulative price of token1,
slot 11 the product of the reserves at the last update, and slot 12 the reentrancy
flag.

## 4. Cumulative price averages

A storage slot is a sample of one block, and a single sample can be moved by a
trade inside that block. A market that settles on a price needs a value that
weights each price by how long it held, and the cumulative counters of a Uniswap V2
pair give one. Section 4.3 states how far a distorted price moves that average.

### 4.1 The counter

A pair stores two counters. On every update it adds the marginal price,
represented as a Q112.112 fixed point number, multiplied by the seconds since the
previous update:

```
price0Cumulative += (reserve1 << 112) / reserve0 * elapsed
price1Cumulative += (reserve0 << 112) / reserve1 * elapsed
```

The counter is a plain uint256 and it is allowed to wrap. The difference between
two readings is still correct while the counter wraps at most once between them,
which at current prices takes centuries.

### 4.2 The average

For two verified blocks A and B with B later than A,

```
average = (cumulativeB - cumulativeA) / (timestampB - timestampA)
```

and the result is a Q112.112 number. The timestamps are the ones that the pair
recorded in slot 8, not the timestamps of the headers. The difference matters: a
pair that nobody touched does not advance its counters, so two headers five
minutes apart with no trade between them would divide a zero delta by three
hundred seconds and report a price of zero. The pair timestamp moves only when the
pair updates, so the divisor is exactly the number of seconds that the numerator
covers. A pair that did not update between the blocks produces equal timestamps,
and the realm refuses the average with `gaze: STATE the pair recorded no update
between the blocks`.

The wrap of the counter is handled by `CumulativeDelta`, which takes the plain
difference when the second reading is at least the first and takes
`2^256 - a + b` otherwise, computed in 256 bit arithmetic from the all one word.

The average is decoded into a human price in two steps. `TwapPrice` returns the
price scaled by 1e18, adjusted for the decimal difference of the two assets:

```
price = average * 10^(18 + decimals) / 2^112
```

so the USDC/WETH pair with six and eighteen decimals passes twelve and the result
is the number of USDC per WETH scaled by 1e18.

### 4.3 Resistance to manipulation

A trade inside one block can move the spot price arbitrarily. A time weighted
average gives each price a weight proportional to how long it held, so a price that
is moved by `ΔP` for `Δt` seconds of a window of `W` seconds moves the average by

```
ΔTWAP = ΔP × Δt / W
```

The effect therefore depends on the size of the move as well as on its duration. A
longer window dilutes a short distortion, but a large enough move held for one
block still shifts the average, and a trader who holds a distorted price pays the
swap fee and the slippage of the trades that produce it for as long as it is held.
Gaze recommends a window of at least thirty minutes. The realm does not enforce a
minimum window. It records the window in seconds next to the average, and a client
should check it before trading.

The window is measured by the pair's own clock, from the last update that the pair
recorded at or before block A to the last update at or before block B. When the
pair trades rarely, that interval can differ from the time between the two blocks.
In the recorded demo run the two blocks were 228 seconds apart and the average
covered 720 seconds.

Both observations inherit the trust boundary in section 2. Neither the length
of the averaging window nor the separation between endpoints establishes
finality for either header.

### 4.4 A worked example

The two captures of the pair produce the following numbers.

| Field | Value |
| --- | --- |
| Block A | 26603408, pair update time 1796949023 |
| Block B | 26603418, pair update time 1796949203 |
| Cumulative price of token1 at A | 2452308646687395493582109073313790 |
| Cumulative price of token1 at B | 2452310001129895579103740242222950 |
| Delta | 1354442500085521631168909160 |
| Seconds | 180 |
| Average, Q112.112 | 7524680556030675728716162 |
| Price, 1e18 scaled | 1449200760480787426257 |
| Spot price at block A | 1449200760480787426257 |

The average equals the spot price at the start of the window to the last digit,
because the pair traded inside the window and the two readings bracket a period
in which the price was nearly constant. A market configured with a threshold of
1400 USDC per WETH resolves YES on this capture, and a market with a threshold of
1500 resolves NO.

## 5. Mirroring a Polymarket market

Polymarket settles a binary market on Polygon when its oracle calls
`reportPayouts` on the ConditionalTokens contract. For a standard market the
oracle is the UMA adapter (`UmaCtfAdapter`), and for a negative risk market it is
the `NegRiskAdapter`. The adapter keeps only its own question records, keyed by the
question id, and does not store the answer. The answer is stored in
ConditionalTokens at `0x4D97DCd97eC945f40cF65F87097ACe5EA0476045` on chain 137, so
a mirror binds to that contract.

The `PolygonCTF` test uses Polygon state proofs from a public node, not a
Polymarket API response. The [separate vault study](VAULT-ECONOMICS.md) uses
Polygon exchange events. Polymarket does not sponsor or endorse Gaze.

### 5.1 Where the payout is stored

ConditionalTokens keeps two tables keyed by the condition id:

```solidity
mapping(bytes32 => uint[]) public payoutNumerators;  // slot 3
mapping(bytes32 => uint) public payoutDenominator;   // slot 4
```

Slots 0 to 2 hold the ERC165 and ERC1155 tables that the contract inherits. The
condition id is `keccak256(oracle . questionId . outcomeSlotCount)`. The oracle is
the address in the market's `resolvedBy` field, which is the UMA adapter for a
standard market and the `NegRiskAdapter` for a negative risk market. A binary
market has two outcomes, and outcome 0 is YES. The slots of one condition are:

```
numerator of YES  = keccak256(keccak256(conditionId . uint256(3)))
denominator       = keccak256(conditionId . uint256(4))
```

`resolver.PayoutSlots(conditionId)` returns both words.

`reportPayouts` writes the numerators and their sum once. It refuses a second
report for a condition, and the contract is not a proxy, so the layout cannot
move. The UMA adapter reports `[1, 0]` for YES, `[0, 1]` for NO, and `[1, 1]` for
a 50-50 split.

### 5.2 Why one slot is not enough

Before the oracle reports, both numerators and the denominator are zero. A market
bound to the YES numerator alone therefore reads an open condition as NO, and any
holder can settle it NO with a proof from a block before the report. The minimum
block does not prevent this, because the report block is not known when the market
opens. A market bound to the denominator alone learns that the condition is
resolved, but not which side won.

### 5.3 The payout market

`CreatePayoutMarket` binds a market to one condition and stores both slots.
`ResolvePayoutFromStateOracle` takes the account proof and the proofs of the two
slots at one registered block, and it refuses to settle while the denominator is
zero. The market resolves YES when the YES share of the payout, scaled by 1e18, is
at or above the threshold. A threshold of 1e18 asks for a clean YES and settles a
50-50 split as NO, and a threshold of 5e17 counts the split as YES.

A payout market is therefore a binary market on the payout ratio. It does not copy
the Polymarket position: on a 50-50 split the Polymarket YES and NO tokens each
redeem for half, while the Gaze market pays one side in full.
`TestPayoutOutcomeAtTheSplit` checks the boundaries: a `[1, 1]` payout resolves YES
at 5e17, NO at 5e17 + 1, and NO at 1e18.

The procedure is:

1. Read the market from the Polymarket Gamma API. Check that its `version` field
   is `v1` (see 5.4), and take its `conditionId` and `resolvedBy` address.
2. Open the market with `CreatePayoutMarket` on chain 137, on ConditionalTokens, on
   the condition id, with `BlockNumberMin` set to the earliest source block that
   the market terms accept.
3. After the oracle reports, any holder submits `eth_getProof` for the two slots at
   a registered block at or above the minimum, and the market resolves.

The minimum is a lower bound on purpose, unlike the exact block of a storage
market. The oracle reports at a block that nobody knows when the mirror opens, so
an exact block chosen at creation could fall before the report and leave the
mirror unable to settle. The lower bound still gives one answer. `reportPayouts`
writes the numerators and their sum once, in one transaction, and refuses a
second report, so at any block either the denominator is zero and the market
refuses the proof, or the numerators and the denominator hold the one reported
payout. Every block that the market accepts therefore settles it the same way.
The argument relies on the bound contract being ConditionalTokens, and a contract
that can rewrite those slots has no such guarantee. `PayoutConditionOf` and
`Render` show the minimum, and after the settlement the block that settled the
market. `TestPayoutMarketSettlesAtALaterBlock` settles a mirror whose minimum lies
1,000 blocks below the capture.

`TestPayoutMarketResolvesYes`, `TestPayoutMarketResolvesNo`, and
`TestPayoutMarketRefusesAnOpenCondition` replay `proofs.PolygonCTF`, a capture of
ConditionalTokens at Polygon block 98850642 that holds a resolved YES condition, a
resolved NO condition, and a condition that was still open.

### 5.4 Assumptions of a mirror

1. Source finality. A minimum proof height only excludes older blocks. Relayers
   must verify finality independently before submitting the root.
2. Settlement timing. Storage proofs do not enter the signed-report dispute
   window. Once a valid proof settles a market, the result cannot be challenged
   or superseded by a later proof. The close time of the mirror ends trading
   only. The source may report well after it, so the mirror stays open for
   settlement, and the expiry path that settles a report market NO refuses it.
3. No outcome. A condition that is never reported leaves the mirror unsettled.
   The market realm has no cancellation or refund path today, so a holder can
   only merge a YES and NO pair back into collateral.
4. Oracle replacement. Polymarket replaces an adapter with a new deployment
   instead of upgrading it. A new adapter changes the condition id of the markets
   that it creates, so the condition id must come from the market itself and not
   from an adapter address.
5. Protocol version. Markets created on Polymarket Protocol V2 since 2026-11-23
   resolve through a separate oracle contract and do not write to
   ConditionalTokens. The Gamma API marks them with `version: "v2"`. A payout
   market on such a condition never settles from a proof. Gaze has no binding for
   V2 markets yet.
6. Monitoring. `SlotVerified`, `PayoutMarketResolved`, and `HeaderSubmitted`
   carry the chain, block, contract, slots, and values, so a monitor can compare
   every settlement with a second provider. Monitoring does not delay payout.

Sources: the `ConditionalTokens.sol` source in
[gnosis/conditional-tokens-contracts](https://github.com/gnosis/conditional-tokens-contracts/blob/master/contracts/ConditionalTokens.sol),
`UmaCtfAdapter.sol` in
[Polymarket/uma-ctf-adapter](https://github.com/Polymarket/uma-ctf-adapter/blob/main/src/UmaCtfAdapter.sol),
the [Polymarket contract list](https://docs.polymarket.com/resources/contracts.md),
and the [Protocol V2 rollout](https://docs.polymarket.com/migrate/polymarket-v2/overview.md).
The slot derivation was checked on 2026-12-11 by comparing `eth_getStorageAt` at
the derived slots with `payoutNumerators` and `payoutDenominator` calls on a
public Polygon node.

## 6. Realm API, events, and error codes

### 6.1 The registry

| Function | Caller | Effect |
| --- | --- | --- |
| `Owner()` | any | returns the owner, which is the deploying account until it transfers the role |
| `TransferOwnership(cur, address)` | owner | hands the registry to another account; refuses an address that is not canonical |
| `SetRequireSignature(cur, bool)` | owner | toggles the attestation requirement |
| `SetThreshold(cur, int)` | owner | sets the number of distinct keys that must attest, at most the number of distinct registered keys while signatures are required |
| `RegisterRelayer(cur, address, hexKey)` | owner | adds an Ed25519 key, stored as 64 lower case hex digits |
| `RevokeRelayer(cur, address)` | owner | removes a key |
| `SubmitHeader(cur, chain, block, timestamp, root, sig)` | relayer | records an attested header |
| `SubmitHeaderBundle(cur, chain, block, timestamp, root, bundle)` | any | records a header with a quorum |
| `VerifySlot(chain, block, contract, slot, accountProof, storageProof)` | any | read only verification |
| `VerifyAndStoreSlot(cur, chain, block, contract, slot, accountProof, storageProof)` | any | verifies and caches |
| `VerifyAndComputeTwap(cur, chain, blockA, blockB, contract, cumulativeSlot, timestampSlot, proofs...)` | any | verifies four slots and records the average |
| `HeaderOf(chain, block)` | any | returns the header |
| `LatestBlock(chain)` | any | returns the highest block of a chain |
| `ReadSlot(chain, block, contract, slot)` | any | returns a cached value |
| `TwapOf(chain, blockA, blockB, contract, cumulativeSlot, timestampSlot)` | any | returns a recorded average and its window |
| `TwapPrice(average, decimals)` | any | decodes Q112.112 into a 1e18 price |
| `Render(path)` | any | renders the registry |

The read only `VerifySlot` and `VerifyHex` take each proof as a `[]string` list of
hexadecimal nodes, one entry per node in the answer of `eth_getProof`. A MsgCall
cannot pass a list, so `VerifyAndStoreSlot`, `VerifyAndComputeTwap`, and the proof
entries of the resolver in 6.2 take each proof as one string: the same nodes in
the same order joined by commas, and the empty string for a proof with no nodes
([PROOF-MESSAGES.md](PROOF-MESSAGES.md)). The account proof is passed separately
from the storage proof so that a caller can reuse one account proof for several
slots.

### 6.2 The market side

| Function | Effect |
| --- | --- |
| `CreateStorageMarket(cur, description, chain, contract, slot, block, op, threshold, upper, close, dispute, canClose)` | opens a market and binds it to a slot at one block; refuses block zero, a zero chain, and a malformed contract or slot |
| `ResolveFromStateOracle(cur, marketId, accountProof, storageProof)` | settles from a proof against the header of the market's block |
| `ResolveFromVerifiedSlot(cur, marketId)` | settles from the value cached at the market's block |
| `CreateTwapMarket(cur, description, chain, contract, cumulativeSlot, timestampSlot, blockA, blockB, decimals, op, threshold, upper, close, dispute, canClose)` | opens an average market; refuses a zero chain, a malformed contract or slot, the same slot twice, and decimals outside 0 to 36 |
| `ResolveTwapFromStateOracle(cur, marketId, proofsA..., proofsB...)` | verifies six proofs, records the average, and settles |
| `ResolveTwapFromVerifiedAverage(cur, marketId)` | settles from an average that is already recorded for the same range |
| `PayoutSlots(conditionId)` | returns the YES numerator slot and the denominator slot of a ConditionalTokens condition |
| `CreatePayoutMarket(cur, description, chain, contract, conditionId, blockMin, threshold, close, dispute, canClose)` | opens a market on a reported payout, with the lowest accepted block |
| `ResolvePayoutFromStateOracle(cur, marketId, block, accountProof, numeratorProof, denominatorProof)` | settles from the YES numerator and the denominator at one registered block at or above the minimum |

The operator is the same set that the report path uses: `EQ`, `GT`, `LT`, `GTE`,
`LTE`, and `NEQ`. A condition with a non zero upper bound also requires the value
to stay at or below it, which expresses a range. A market with a proof binding
refuses `SubmitReport`, so a relayer report cannot settle it against the proof.

A storage market and an average market fix their blocks when they open, and
their settlement entries take no block. The binding views `StorageConditionOf`
and `TwapConditionOf` and the realm's `Render` show those blocks before and after
the settlement. A payout market takes the block from its caller and records it
in `PayoutConditionOf` when it settles (section 5.3).

The average record is keyed by the chain, the contract, the cumulative slot, the
timestamp slot, and both blocks. Every slot in the slot cache and in the average
record is keyed by its 32 byte word, the same word the proof walk reads, so `0xa`
and its zero padded form name one slot.

The first market on a range pays for the six proofs. Every later market on that
range should settle with `ResolveTwapFromVerifiedAverage`, which reads the record
and no proof. The proof entry `ResolveTwapFromStateOracle` verifies all six proofs
on every call, even when the average is already recorded. Measured in `gno test`
with the captured Ethereum pair:

| Settlement | Gas |
| --- | ---: |
| First market on a range, from six proofs | 446,411,637 |
| Second market on the range, from six proofs again | 442,036,161 |
| Third market on the range, from the recorded average | 8,472,578 |

A proof bound market of any kind refuses `ResolveExpiredFalse`. Its close time
ends trading, and the market then waits for a proof, because the expiry rule of
the report path, which settles a market NO when no report arrived by its close
plus its expiry grace, would let any caller settle a mirror before the source
chain reports. The market realm has no cancellation or refund path today, so a
market whose source never reports stays unsettled, and a holder can only merge a
YES and NO pair back into collateral.

### 6.3 Events

| Event | Fields |
| --- | --- |
| `OwnershipTransferred` | owner |
| `SignaturePolicyChanged` | required |
| `ThresholdChanged` | threshold |
| `RelayerRegistered`, `RelayerRevoked` | relayer, publicKey |
| `HeaderSubmitted` | chainId, blockNumber, timestamp, stateRoot |
| `SlotVerified` | chainId, blockNumber, contract, slot, value |
| `TwapVerified` | chainId, contract, slot, timestampSlot, blockA, blockB, seconds, average |
| `StorageMarketCreated` | marketId, chainId, contract, slot, blockNumber |
| `TwapMarketCreated` | marketId, chainId, contract, blockA, blockB |
| `PayoutMarketCreated` | marketId, chainId, contract, conditionId, blockNumberMin |
| `StorageMarketResolved`, `TwapMarketResolved`, `PayoutMarketResolved`, `MarketResolved` | marketId, block, value, price, or payout, outcome |

### 6.4 Error codes

Every abort starts with `gaze: <CODE>` and a client reads the code with
`p/gaze/errors.CodeOf`.

| Code | When |
| --- | --- |
| `VALIDATION` | a malformed root, signature, key, contract, slot, threshold, decimals, or window, or a block of zero |
| `UNAUTHORIZED` | a caller that is not the owner or not a registered relayer |
| `STATE` | a header with a different root, a settlement of a settled market, a quorum that is not met, an average with no update, a payout that is not reported, a report or an expiry on a proof bound market |
| `TIMING` | a payout block below the minimum of its condition, a market that is not closed |
| `NOT_FOUND` | an unknown header, slot, average, market, or binding, including a slot that is not cached at the block of a storage market |
| `PROOF` | a header signature or a Merkle proof that does not verify |
| `OVERFLOW` | arithmetic that does not fit the fixed width |

The `PROOF` code is new in this extension. It separates a rejected proof from a
malformed request, which lets a client tell a wrong provider from a wrong input.

### 6.5 Verification record

The implementation was verified at three levels.

1. `gno test ./...` runs the whole suite, including the replay of the captures in
   section 3.6 with the exact bytes that a public node served.
2. `gnodev local --no-web` loads the workspace, and `abci_query` with `vm/qeval`
   renders every realm, including `r/gaze/stateoracle`.
3. `tools/demo_state_oracle.sh` fetches fresh proofs from public nodes, settles
   markets from them with `gno test`, then sends the same settlement to a gnodev
   node as `gnokey maketx run` transactions and reads the settled markets back
   from the node.
