# Gauge

Gauge is a prediction market protocol written for Gno.land. It ports the nine
Solidity contracts of [z-fi/pm](https://github.com/z-fi/pm) by z0r0z (Ross
Campbell) and the [ZAMM](https://github.com/zammdefi/ZAMM) constant product AMM
that they depend on, and it adds a Gauge native layer that the source does not
have: a cross chain state oracle with a Merkle Patricia Trie proof verifier and a
two block price average, so a market can settle on a value of a foreign chain
without trusting a report at settlement time.

The port keeps the economic design of the source. A collateralized market emits
one YES share and one NO share per unit of collateral, a parimutuel market pools
collateral and pays the winning side pro rata, and a vault, an AMM, a price level
orderbook, and an escrowed limit order book make those shares tradable before
resolution. What changes is the execution environment, the arithmetic library,
the storage layout, and the oracle model, and every change is recorded with its
reason in [docs/PORTING.md](docs/PORTING.md).

The repository was built for the Gnome Tavern Hackathon and is licensed under the
GNU Affero General Public License, version 3 or later.

## At a glance

| Item | Value |
| --- | --- |
| Upstream | z-fi/pm (MIT, nine contracts) and ZAMM (MIT) |
| Realms under `r/gauge` | 10 |
| Packages under `p/gauge` | 8, including `mpt`, `mpt/proofs`, `math`, and `errors` |
| Test suite | 506 test functions across 17 packages, all passing |
| Settlement paths | Ed25519 attested relayer reports with a dispute window, and permissionless storage proofs with no dispute window |
| License | AGPL-3.0-or-later |

## Contents

1. [Overview](#1-overview)
2. [Architecture and module reference](#2-architecture-and-module-reference)
3. [Cross chain state oracle and TWAP](#3-cross-chain-state-oracle-and-twap)
4. [Developer quickstart](#4-developer-quickstart)
5. [Repository layout](#5-repository-layout)
6. [Test coverage](#6-test-coverage)
7. [Documentation](#7-documentation)
8. [Credit](#8-credit)
9. [License](#9-license)

## 1. Overview

### 1.1 Market primitives

Gauge keeps two economic primitives and one market making layer.

1. A collateralized market in `r/gauge/pamm` locks one collateral denom, mints one
   YES share and one NO share per unit of collateral, and lets a holder merge the
   pair back into collateral or claim the winning side after resolution. The pair
   is always redeemable at par, so share supply is fully backed at every moment.
2. A parimutuel market in `r/gauge/pm` collects a single pot of collateral, sells
   YES and NO at par, and pays the winning side pro rata. When one side is empty
   at resolution the pot refunds at par, and the resolver may take a fee of at
   most ten percent of the pot.
3. The market making layer makes those shares tradable. `r/gauge/router` runs a
   vault and a typed multicast, `r/gauge/amm` runs the constant product pools,
   `r/gauge/orderbook` runs ask and bid pools at fixed price levels, and
   `r/gauge/pmrouter` runs peer to peer orders with escrow.

The vault of `r/gauge/router` has a YES side and a NO side, and each side holds
only its own token. A provider deposits shares of one side. When the vault sells
shares of a side, to a buyer or in a merge, every deposit on that side shrinks by
the same fraction and earns the same fraction of the collateral paid for the
shares. The router does not update every deposit. It keeps a running product of
those fractions and a running sum of collateral per share, and it reads a deposit
from the two values it recorded when the deposit last changed. This is the
product-sum method of "Scalable Reward Distribution with Compounding Stakes"
(Liquity, 2020), which Liquity v1 also uses. Deposits are recorded in fine units
of 10^-36 share, so settling a deposit never cuts it to whole shares, and only
withdrawals move whole shares. Each side also tracks its ownerless inventory U:
fractions left behind by deposits that withdrew every whole share, and the dust
left when a side empties. A budget gain is divided by the owned inventory,
D * 10^36 - U, so all of it reaches the deposits except a rounding shortfall of
less than n * 10^-18 + s * 10^-27 of the budget, with n settles and sales and s
sales since the side last emptied. A side takes part in the budget only when it
has a deposit and owns at least 10^-18 share; otherwise its part goes to the
other side, or stays for the treasury. `FundBudget` is allowed only while the
market trades, so settlement distributes the budget once. A claim pays the collateral a
deposit has earned and records it as claimed, without settling the deposit, so
when a provider claims does not change what anyone earns: every lifetime payout
is exactly the same with or without the claim. Every division rounds down, so providers are never owed
more than the vault holds. The remainders belong to nobody, and `FinalizeMarket`
sends them to the treasury after the last provider leaves. [docs/VAULT-SPEC.md](docs/VAULT-SPEC.md) states the rules, and
[docs/DESIGN.md](docs/DESIGN.md#vault-accounting) explains how value moves.

The vault takes its YES price from the pool's accumulator of the YES
probability, never from the pool's reserves at the moment of a call, which a
caller can move and restore inside one transaction (VAULT-SPEC D7). Each pool
update adds the YES probability since the previous update, with 10^18 precision,
times the seconds in between. The router records checkpoints, a block time with
the accumulator at that time, at bootstrap and on each call that acts on a
market, at most one per block and at most four per market. The price p is the
average over a window of 30 to 60 minutes that starts at a checkpoint. The
probability lies between 0 and 1, so a swap moves p by at most the share of the
window it lasts, however far it moves the pool: one block moves p by at most 28
basis points. The reserve ratio that the pool used to accumulate has no bound,
and one block at an extreme ratio moved p from 5000 to 9709. The window lags a
real move of the pool, so a vault fill sells a side at the higher of its p and
its block-open probability, plus the spread, and a sale merged against the
vault pays the providers the same price. The block-open probability is the
pool's probability before the first update of the current block, the price at
the end of the previous block, and no trade in the block changes it. A floor at
the spot of the moment did not hold: after a real move to 8037 in a 1,000,000
pool, a caller pushed the spot back to p, bought the vault's 300,000 YES at p
and swapped back in one block, which took 94,320 from the providers.
`RebalanceBootstrapVault` merges at p, and only while p is within 200 basis
points of the block-open probability, so from the block after a real move it
waits until p catches up instead of moving collateral between the sides at the
lagging p.
Settlement uses p alone. The pool keeps its times as full 64-bit seconds, so the
accumulator and its value at the close stay correct past 2^32 seconds, in 2106.
Without such a window the market has no price: in the first 30 minutes after
bootstrap, after a gap of more than 30 minutes without a checkpoint, and on a
market whose pool never had liquidity. The vault then sells nothing, so a buy
goes to the AMM and the mint path, and a sale that would merge against the vault
and `RebalanceBootstrapVault` abort. Settlement prices the market over the
window that ends at the close; with no checkpoint 30 to 60 minutes before the
close it skips its merge and splits the budget at even odds. `TwapPriceBps`
reads 0 while no window qualifies, and `Render` shows `none`. These protections
hold within one transaction; the known limits below list what they leave open.

#### Known limits

The review of the block-open floor measured these limits in a 1,000,000 pool
with a provider's 300,000 YES in the vault, after a real move of YES from 5000 to
about 8030. [docs/DESIGN.md](docs/DESIGN.md#known-limits) gives the details.

- In the block of a real move, a vault fill and a rebalance still use the price
  before the move. A buyer of the vault's YES gains about 89,000, and a caller
  who deposits NO and rebalances takes about 91,000 from the provider, both at
  no cost.
- A push held across one block boundary moves the block-open probability. In a
  quiet pool holding it costs 1,736, and a vault fill after it nets about
  87,000. When an arbitrageur restores the pool first, it costs about 207,000
  and pays only for a vault of more than about 694,000 YES.
- The settlement merge uses the window price, which lags a move near the close:
  a caller who deposits the other side before the close takes about 91,000.
- The rebalance tolerance of 200 basis points moves up to 2% of the merged
  collateral between the sides at no cost.
- A deposit for a valid address that nobody controls can never be withdrawn,
  so `FinalizeMarket` waits for it forever.
- A pool much thinner than the vault's inventory can be held at a distorted
  price for a whole window when nobody arbitrages it: with 300,000 YES in the
  vault and a 10,000 pool, the vault sold 299,971 YES for 10,378.

### 1.2 The Gauge native extension

The Solidity resolver reads foreign state with `staticcall`, which a Gno realm
cannot execute. The port first replaces that read with an Ed25519 signed report
that enters a dispute window. That path is cheap, and it moves the risk of a
market onto the relayers: a relayer that reports a false value settles a market
wrongly, and every market pays for its own report.

The state oracle removes the report from the settlement path. A foreign chain
commits to its entire state with one 32 byte root per block. A relayer submits
that root once, and any caller can then prove a single storage slot with the nodes
along one path of the Merkle Patricia Trie. The realm checks the proof against the
root itself. A false settlement then requires a false root rather than a false
report, and one header serves every market on that chain and block.

The extension has three layers.

| Layer | Location | Question it answers |
| --- | --- | --- |
| Header registry | `r/gauge/stateoracle` | Which state root belongs to which block of which chain |
| Proof verifier | `p/gauge/mpt` | Which value does this root give to this account and slot |
| Market consumer | `r/gauge/resolver` | Did the verified value satisfy the condition of this market |

### 1.3 What is verified

The repository was verified at three levels, and each level has a command in
section 4.

1. `gno test ./...` compiles every package and realm and runs 506 test functions
   across 17 packages, including a replay of captures that real Ethereum and
   Polygon nodes served.
2. `gnodev local --no-web .` loads the workspace into a node, and `vm/qeval`
   renders all ten realms through the RPC endpoint.
3. `tools/demo_state_oracle.sh` fetches fresh proofs from public nodes, runs the
   attestation, verification, average, and settlement path against those bytes in
   `gno test`, then settles the same markets as transactions in a gnodev node and
   reads the settled markets back from the node.

## 2. Architecture and module reference

### 2.1 Settlement and execution paths

```
  execution plane

    user or client
         |
         +--> r/gauge/router      vault, typed multicast, quotes
         +--> r/gauge/pamm        collateralized market entry
         +--> r/gauge/pm          parimutuel market entry
         +--> r/gauge/pmrouter    escrowed peer to peer orders
                    |
                    v
    r/gauge/orderbook    ask and bid pools at fixed price levels
    r/gauge/amm          constant product pools, fee policy record
    r/gauge/shares       ERC6909 share ledger


  settlement plane

    r/gauge/resolver -----> r/gauge/stateoracle -----> p/gauge/mpt
    condition, storage,          header registry,          RLP, hex prefix,
    and TWAP markets             verified slot cache,      trie walk,
         |                       TWAP records              eth_getProof
         |                            ^
         v                            | SubmitHeader (Ed25519)
    r/gauge/pamm                      |
    Resolve and Claim            relayer
                                      ^
                                      | eth_getProof JSON over HTTPS
                                      |
                             external EVM RPC node
                             Ethereum, Polygon, and any EVM chain
```

The entry realms create and trade markets, and the pools, the orderbook, and the
share ledger hold the assets behind them. The settlement plane is separate: the
resolver evaluates a condition against a signed report, a verified slot, or a
verified average, and then calls the market realm to resolve and to pay out. The
proof travels in the opposite direction from the settlement call, and it reaches
the verifier as the answer of `eth_getProof` that the relayer fetched from an EVM
node.

The execution graph is acyclic. `pamm` calls `amm` to swap and to add liquidity,
and `amm` never calls `pamm`. Instead, `pamm` pushes close and resolution state
into the pool registry with `SyncMarket`, which replaces the EVM hook callback
that a Gno realm cannot perform. Only `pamm` and `amm` may call `OpenMarket` and
`SyncMarket`, so no other caller can open, halt, or reopen a pool. The proof
path is a straight line: the resolver reads a header and a cached slot from the
oracle realm, and the oracle realm calls the pure verifier with no storage of
its own.

### 2.2 Realms under `r/gauge`

The repository holds ten realms. A realm owns storage and coins, so the boundary
of each realm follows the custody of the assets it accounts for.

| Realm | Role | Principal entry points |
| --- | --- | --- |
| `r/gauge/shares` | ERC6909 style multi token ledger for YES and NO shares: balances, operators, allowances, per id supply, and mint and burn for a compile time list of realms, each id only by the realm that issued it | `Mint`, `Burn`, `Move`, `Approve`, `BalanceOf`, `TotalSupply`, `IssuerOf` |
| `r/gauge/amm` | ZAMM singleton: pool registry, pool inventory of shares, LP supply, swaps, spot price, accumulator of the YES probability and its value at the market close, the probability at the start of each block, and the fee policy record of each market | `OpenMarket`, `SyncMarket`, `AddLiquidity`, `SwapExactIn`, `SpotPriceBps`, `CumulativeAt`, `CumulativeAtClose`, `BlockOpenYesBps` |
| `r/gauge/pamm` | Collateral custody and market lifecycle of the collateralized markets: per denom reserve, split, merge, claim, buy and sell helpers, fee policy configuration | `CreateMarket`, `Split`, `Merge`, `Claim`, `BuyYes`, `SellNo`, `Resolve`, `ReserveOf`, `FreeReserve` |
| `r/gauge/pm` | Parimutuel markets: one pot per market, pro rata payout, refund at par, resolver fee | `CreateMarket`, `BuyYes`, `SellYes`, `Resolve`, `Claim`, `Info` |
| `r/gauge/router` | Market making router: vault positions, three venue routing, collateral budget, unpaid multicast, checkpoints of the pool accumulator that price the vault, quotes and portfolio views | `Buy`, `Sell`, `BuyWithSweep`, `Multicall`, `ProvideLiquidity`, `QuoteBuy`, `GetUserFullPosition`, `TwapPriceBps` |
| `r/gauge/orderbook` | Price level orderbook of `MasterRouter`: ask pools, bid pools, reward accumulators, sweeps, position migration, and the orderbook views | `MintAndPool`, `FillAsk`, `SellToBid`, `SweepAsks`, `SweepBids`, `GetOrderbook`, `AskDepths` |
| `r/gauge/pmrouter` | Escrowed peer to peer limit orders of `PMRouter`: make, fill, cancel, claim, discovery views, and the fill then swap entry | `MakeOrder`, `FillOrder`, `CancelOrder`, `ClaimProceeds`, `GetOrderbook`, `FillOrdersThenSwap` |
| `r/gauge/resolver` | Oracle realm: the condition types of `Resolver.sol` on signed reports with a dispute window, plus storage slot markets and TWAP markets settled from state proofs | `CreateNumericMarket`, `SubmitReport`, `Finalize`, `CreateStorageMarket`, `ResolveFromStateOracle`, `CreateTwapMarket`, `ResolveTwapFromStateOracle` |
| `r/gauge/gaspm` | Metric market factory of `GasPM.sol`: 32-sample rolling views and indexed history, statistics, market kinds, window variants, rewards, cooldown, and ownership | `Update`, `CreateMarket`, `CreateWindowMarket`, `AverageSince`, `InRange`, `SetObservationReward` |
| `r/gauge/stateoracle` | Cross chain header registry, verified slot cache, and TWAP records that settlement reads | `SubmitHeader`, `SubmitHeaderBundle`, `VerifyAndStoreSlot`, `VerifyAndComputeTwap`, `ReadSlot`, `TwapOf`, `HeaderOf` |

### 2.3 Packages under `p/gauge`

The repository holds eight packages. A `p/` package holds stateless logic that a
realm stores and calls, so it can be tested without a chain.

| Package | Role |
| --- | --- |
| `p/gauge/math` | Checked 256 bit arithmetic on top of `gno.land/p/onbloc/uint256/v0`: `Add`, `Sub`, `Mul`, `Div`, `MulDiv`, `MulDivUp`, basis point helpers, `Sqrt` by Newton iteration, absolute difference, decimal parsing, and formatting |
| `p/gauge/errors` | The failure vocabulary shared by every realm. Every first party abort reads `gauge: <CODE> <detail>`, and `CodeOf` extracts the code. `RequireAddress` is the one check of an address that a realm stores |
| `p/gauge/ledger` | The ERC6909 style multi token ledger data structure over AVL trees: balances, operators, allowances, and supply per id, plus `DeriveId`, the length prefixed hash behind every share id |
| `p/gauge/amm` | The constant product pool engine: pool state, LP shares, minimum liquidity, exact in and exact out swap math, price impact, and the accumulator of the YES probability |
| `p/gauge/feehook` | The dynamic fee policy that replaces `PMFeeHook.sol`: bootstrap decay on four curves, skew protection, asymmetric imbalance, volatility, the four close window modes, fee cap, and the price impact limit |
| `p/gauge/router` | Pure routing math: the quadratic merge solver `CalcSwapAmountForMerge` with its seven overflow guards, `OptimalSplit`, `CollateralFromMerge`, and `VaultQuote` |
| `p/gauge/mpt` | RLP decoding and encoding, the hex prefix path encoding, the branch, extension, leaf, and exclusion walk, and the Ethereum account and storage proof helpers that consume the answer of `eth_getProof` |
| `p/gauge/mpt/proofs` | Data only package of captures taken from live chains, so the verifier is tested against bytes that a real chain produced without a network connection |

### 2.4 Storage and arithmetic

Gno realms must not keep unbounded native maps, so every growable collection is an
`avl.Tree` keyed by a string. Market ids and pool ids stay keccak256 hashes
encoded as hex, which gives `O(log n)` reads. Each realm that mints shares hashes
its own package path and length prefixed fields, so the ids differ from those of
the Solidity helpers (section 2.5, Share ids). The composite keys are `id/owner`
for a share balance, `id` for supply, `owner/operator` for an operator,
`owner/operator/id` for an allowance, `marketId/user` for a vault position, and a
zero padded creation index for the market tables.

Gno integers are 64 bit and wrap on overflow, so every amount is a `uint256.Uint`
and every operation that Solidity 0.8 checks is checked here. The paid entry
points are the exception at their boundary: a MsgCall passes only primitive
arguments, so they take `int64` amounts and decimal string bounds and convert
them to `uint256.Uint` before any accounting (section 2.5). Two behaviors stay
deliberately unchecked because the source does the same: the seven overflow guards
of the merge solver return zero, and the volatility fee clamps its variance at
zero before the square root.

### 2.5 Trust boundaries

The realms that may mint shares are a compile time list, and only the realm that
issued an id mints or burns it (Share ids below). A user realm may act only
on its own position, a deployment realm may act for a position it services, and
the share ledger and the pool realm check which case applies before they move
shares. Collateral custody stays with `r/gauge/pamm`, which tracks a reserve per
denom and accepts a mint only when the reserve covers everything it owes in the
denom plus the new one: the collateral that unresolved markets lock and the
winnings that resolved markets still owe the holders who have not claimed. A
mint is paid in the call that makes it. A user's MsgCall sends exactly the
collateral and the mint raises the reserve by it; a trusted deployment realm
sends the coins and credits the reserve with `Credit` just before its mint. No
collateral waits in the reserve between calls, so `FreeReserve`, the reserve
minus everything owed, is zero after every message. There is no `Deposit`: the
port first had one, and a deposit that no mint spent in the same call was
reserve that anyone could split and merge out.

The pool realm has three more rules.

- Only `pamm` and `amm` change the lifecycle and the policy of a pool:
  `OpenMarket`, `SyncMarket`, `SetPolicy`, and `SetBootstrapStart` abort for
  every other caller.
- Every state change of a pool reads the time and the height of the chain
  inside `r/gauge/amm` and takes neither from its caller. Only chain time feeds
  the YES accumulator behind the router's time weighted price, the probability
  the pool records at the first update of each block (`BlockOpenYesBps`), the
  volatility history, and the close halt. The pool keeps full 64-bit seconds,
  where ZAMM keeps them modulo 2^32. `CumulativeAt` reads the block time too;
  the fee and quote views that take a `now` argument, such as `QuoteExactIn`,
  change nothing. Swaps stop at the close, but liquidity can still move after
  it, so the first update after the close keeps the accumulator at the close,
  and `CumulativeAtClose` returns it for the router's settlement price.
- `GetPool` returns a copy of the pool. A method of a package type runs with the
  storage of the realm that owns its receiver, so a caller that held the stored
  pool could change it through the pool methods.

The market realm bounds the pools of a market. `Resolve`, `CloseMarket`, and
every fee policy change of `r/gauge/pamm` update the pool of each fee tier of the
market in one message, so a market keeps at most `MaxFeeTiers`, eight, tiers.
Only a deployment realm may call `EnsurePool` or `RegisterFeeId`, or add a tier
through another entry point of `pamm`. A user call may use only a tier that the
market has, or the default tier 30 while it has none, and `CreateMarketAndSeed`
gives a new market the tier it seeds. A fee id is one non empty tier without a
comma. Before these rules anyone could append any number of tiers to any market,
and about 20,000 of them put `Resolve` above the block gas limit. With the cap
alone, anyone could still fill the eight tiers of another creator's market with
the smallest seeds, 8,008 ugnot in all, and lock out the creator's tier.

A view must not return a pointer into the storage of its realm. A caller in
another realm cannot assign to a field of the record, but it can run a method of
a `p/` package type on the pointer, such as `SetUint64` of `uint256.Uint`, and
the write persists. `pm.GetMarket`, `resolver.GetMarket`, the binding views of
the resolver (`StorageConditionOf`, `TwapConditionOf`, `PayoutConditionOf`), and
`gaspm.Info` therefore return copies with every `uint256.Uint` cloned, and
`pmrouter.GetMarketOrPanic` returns the copy that `pamm.MarketInfo` makes.

A realm that spends collateral for its caller, or credits a balance that can
later be withdrawn, first checks that the coins reached it in this call. It
accepts two ways:

- A direct user call. The previous realm is a user call (`IsUserCall`, not
  `IsUser`), `runtime.AssertOriginCall` passes, and the message's send carries
  the coins. In a `MsgCall` the chain credits the send to the called realm before
  execution.
- A listed deployment realm, which transfers the coins in before it calls.

Every other caller aborts, including another realm and a user call without the
coins. A `gnokey maketx run` script cannot pay any of these realms: `OriginSend`
reports the script's coins, but they never leave its caller. The realms that
take payments are:

| Realm | Entry points | Payers | Send |
| --- | --- | --- | --- |
| `r/gauge/router` | `Buy`, `BuyWithSweep`, `FundBudget`, `MintAndSellOther`, `MintAndVault`, `ProvideLiquidity`, `BootstrapMarket` with a seed | direct user call | exactly the collateral argument, ugnot only |
| `r/gauge/orderbook` | `MintAndPool`, `FillAsk`, `CreateBidPool` | direct user call, or the router, pamm or orderbook realm | exactly the amount spent, ugnot only |
| `r/gauge/orderbook` | `SweepAsks` | direct user call, or the router, pamm or orderbook realm | exactly the `collateralIn` ceiling, ugnot only; the unused part is refunded to `refundTo`, the caller by default |
| `r/gauge/pmrouter` | `MakeOrder` (buy), `FillOrder` (buy side) | direct user call, or the router, pamm or pmrouter realm | exactly the amount spent, ugnot only |
| `r/gauge/pmrouter` | `FillOrdersThenSwap` (buy) | direct user call, or the router, pamm or pmrouter realm | exactly the `amount` budget, ugnot only; dust the AMM cannot use is refunded to the caller |
| `r/gauge/pamm` | `Split`, `BuyYes`, `BuyNo`, `SplitAndAddLiquidity`, `CreateMarketAndSeed` | direct user call, or the router, gaspm, pamm, orderbook, pmrouter or resolver realm after `Credit` | exactly the collateral argument, ugnot only; a deployment realm sends nothing |
| `r/gauge/pamm` | `Credit` | the router, gaspm, pamm, orderbook, pmrouter or resolver realm | none; the caller transferred the coins first and spends the credit on a mint in the same call |
| `r/gauge/pm` | `BuyYes`, `BuyNo` | direct user call | exactly the amount, ugnot only |
| `r/gauge/resolver` | `CreateNumericMarketAndSeed`, `CreateRatioMarketAndSeed`, `CreateNumericMarketSeedAndBuy`, `CreateRatioMarketSeedAndBuy` | direct user call | exactly the seed plus the buy, ugnot only |
| `r/gauge/gaspm` | `CreateMarketAndBuy`, `CreateRangeMarketAndBuy`, `CreateWindowMarketAndBuy`, `CreateWindowRangeMarketAndBuy` | direct user call | exactly the seed plus the buy, ugnot only |

An exact send leaves no excess stranded in the realm. An entry point that takes
a spending ceiling requires exactly the ceiling and refunds the unused part
before it returns. The resolver and gaspm
constructors need no payment when they spend nothing. `r/gauge/pm` also accepts
a buy only when its balance covers the pot of every market, including what
resolved markets still owe winners who have not claimed, and `r/gauge/pamm`
counts those winnings when it checks a mint. The owner of
`r/gauge/gaspm` withdraws the factory's reward reserve with `Withdraw`.

#### Paying by MsgCall

Every entry point in the table that a user pays takes only arguments a MsgCall
can pass. The VM
converts MsgCall arguments only into types whose base is a primitive (bool,
string, integers, floats) or a byte slice or array, so amounts, minimum outputs,
limits and ceilings are `int64`, and market thresholds and bounds (`threshold`,
`lower`, `upper`) are decimal strings such as `1500`. A negative amount or a
malformed decimal aborts with a `VALIDATION` error. The enum arguments (`Op` and
`Kind`) are integers. A buy of 250000ugnot that needs at least 440000 YES shares
is one MsgCall whose send equals the amount:

```
gnokey maketx call -pkgpath gno.land/r/gauge/router -func Buy \
  -args <marketId> -args true -args 250000 -args 440000 -args <address> \
  -send 250000ugnot -gas-fee 1000000ugnot -gas-wanted 100000000 \
  -broadcast -chainid dev -remote 127.0.0.1:26657 <key>
```

Several paid calls compose as several MsgCalls in one transaction. Each message
carries its own send, and the transaction is atomic: if one message fails,
every message reverts, including the coins they sent. Build each message without
broadcasting, join their `msg` arrays into one document, then sign and broadcast
it:

```
gnokey maketx call -broadcast=false -pkgpath gno.land/r/gauge/router -func MintAndVault \
  -args <marketId> -args 100000 -args true -args <address> -send 100000ugnot \
  -gas-fee 1000000ugnot -gas-wanted 100000000 <key> > a.json
gnokey maketx call -broadcast=false -pkgpath gno.land/r/gauge/router -func Buy \
  -args <marketId> -args true -args 250000 -args 440000 -args <address> -send 250000ugnot \
  -gas-fee 1000000ugnot -gas-wanted 100000000 <key> > b.json
# tx.json: a.json with b.json's msg entries appended to its msg array
gnokey sign -tx-path tx.json -chainid dev -account-number <n> -account-sequence <seq> <key>
gnokey broadcast tx.json
```

`router.Multicall` is for unpaid operations only. Its `[]Op` argument cannot be
passed by a MsgCall, so it is called from a `gnokey maketx run` script, whose
coins never leave the caller. It takes no payment: it accepts `sell`, `deposit`,
`withdraw`, `merge`, `claim`, `ask`, and `sellBid`, and the paid kinds of the
source (`buy`, `split`, `bid`, `fillAsk`) abort as unknown operations.
`tools/node_rollback_check.sh` pays one entry point of every realm by MsgCall on
a real node; docs/DEMO.md records a run.

The report path of the resolver accepts values only from the Ed25519 keys that
its owner registered, and refuses to settle before the dispute window of the
market has passed. Like the state oracle, it stores each key as its 32 bytes in
64 lower case hex digits, whatever spelling the owner used, and refuses a string
that is not 32 bytes of hex. The proof path has a different boundary, and
section 3 states it in one place.

#### Administrators

Six realms have an administrator. Each realm records it once, in `init`, as the
account that deployed the package. Deployment and init run in one transaction,
so `unsafe.OriginCaller()` in `init` is the deployer, and no later caller can
claim the role. Only the current holder hands the role to another account, and
the former holder then loses it. `r/gauge/shares`, `r/gauge/amm`,
`r/gauge/orderbook`, and `r/gauge/pm` have no administrator.

| Realm | Role | What the role does | Handover |
| --- | --- | --- | --- |
| `r/gauge/resolver` | owner | `RegisterRelayer`, `RevokeRelayer`, `SetRequireSignature` | `TransferOwnership` |
| `r/gauge/stateoracle` | owner | `RegisterRelayer`, `RevokeRelayer`, `SetRequireSignature`, `SetThreshold` | `TransferOwnership` |
| `r/gauge/gaspm` | owner | `AddReporter`, `RemoveReporter`, `SetReward`, `SetPublicCreation`, `SetObservationReward`, `Withdraw`, and market creation while public creation is off | `TransferOwnership` |
| `r/gauge/pamm` | fee admin | `SetDefaultFeeConfig`, `SetMarketFeeConfig`, `ClearMarketFeeConfig`, `AdjustBootstrapStart` | `SetFeeAdmin` |
| `r/gauge/router` | treasury | receives the value of a market that no liquidity provider owns | `SetTreasury` |
| `r/gauge/pmrouter` | admin | `Register`, which enables orders on a market and sets its fee tier | `SetAdmin` |

A MsgCall passes an `address` argument as a string that the VM does not check.
`TransferOwnership`, `SetFeeAdmin`, `SetAdmin`, `SetTreasury`, `RegisterRelayer`,
and `AddReporter` therefore require a canonical address
(`errors.RequireAddress`): valid bech32 with the chain's prefix, in lower case,
with the bech32 checksum, which is how the chain writes the address of a call.
`address.IsValid` alone also accepts the upper case spelling of an address and a
bech32m checksum, which name the same account but never equal the address of a
call. A role therefore cannot go to a string that no account acts from, and
`pm.CreateMarket` and `pamm.CreateMarket` refuse such a resolver. The router
applies the same check to every account it credits with a vault deposit
(`DepositToVault`, `Multicall` deposits, `MintAndVault`, `ProvideLiquidity`, and
the mint fallback of `Buy`): only the owner of a deposit can withdraw it, and
`FinalizeMarket` waits for every deposit. The check makes an address canonical,
not controlled, so a deposit for a valid address that nobody controls still
holds `FinalizeMarket` (see [Known limits](#known-limits)).

On a gnodev node the deployer is the gnodev deployer key, and
`tools/node_rollback_check.sh` checks that every realm names it.

#### Share ids

`r/gauge/pamm`, `r/gauge/pm`, and `r/gauge/amm` mint into the one ledger of
`r/gauge/shares`. Each derives its ids with `ledger.DeriveId`: the keccak256 hash
of its package path, a tag, and the fields, where each of them is written as its
length in bytes in decimal, a colon, and its bytes.

| Id | Hashed after the package path |
| --- | --- |
| pamm YES (`pamm.GetMarketId`) | `YES`, description, resolver, collateral |
| pamm NO (`pamm.GetNoId`) | `NO`, YES id |
| pm YES (`pm.GetMarketId`) | `YES`, description, resolver |
| pm NO (`pm.GetNoId`) | `NO`, YES id |
| pool (`amm.PoolIdOf`) | `POOL`, token0 id, token1 id, fee tier; the LP token id is the pool id with the prefix `lp:` |

A list of fields has exactly one encoding, so two realms, or two markets of one
realm, share an id only through a keccak256 collision. The Solidity helpers hash
`PMARKET:YES` and the fields packed back to back. In one ledger that let the ids
meet: a pm market whose description was a pamm market's description followed by
its resolver, and whose resolver was the string `ugnot`, had that pamm market's
YES and NO ids. pm sold those shares at par from its own pot and pamm paid
winnings for them.

The ledger also records the issuer of every id, the first realm that minted it,
and `IssuerOf` returns it. Afterwards only the issuer mints or burns the id. A
`Move` of the id is refused to every other realm except the custodians that hold
shares another realm issued: `r/gauge/amm` for pool inventory, `r/gauge/router`
for vaults, and `r/gauge/orderbook` and `r/gauge/pmrouter` for escrow.
`Transfer`, `TransferFrom`, `Approve`, and `SetOperator` act for the calling
account and have no such check.

### 2.6 Failure codes and events

Every first party abort goes through `p/gauge/errors` and reads
`gauge: <CODE> <detail>`. The codes are `VALIDATION`, `STATE`, `TIMING`,
`TRANSFER`, `LIQUIDITY`, `SLIPPAGE`, `UNAUTHORIZED`, `NOT_FOUND`, `OVERFLOW`,
`PRICE_IMPACT`, `WITHDRAWAL_TOO_SOON`, `HALTED`, and `PROOF`, where `PROOF`
belongs to the state oracle and separates a rejected proof from a malformed
request. A client branches on the code and a person still reads the detail.

Events follow one schema. The name is a CamelCase verb phrase, the first argument
names the subject, and every value is a string, so a client indexes the emitted
attributes without a decoder. `MarketCreated`, `Split`, `Merged`, `Bought`, `Sold`,
`VaultDeposit`, `AskDeposited`, `BidFilled`, `OrderPlaced`, `OrderFilled`,
`ReportSubmitted`, `ConditionFinalized`, `HeaderSubmitted`, `SlotVerified`,
`TwapVerified`, `StorageMarketResolved`, and `TwapMarketResolved` are the events
that a monitor consumes. The full table is in
[docs/PORTING.md](docs/PORTING.md#failure-codes-and-events), and the oracle events
are in [docs/STATE-ORACLE-SPEC.md](docs/STATE-ORACLE-SPEC.md#63-events).

## 3. Cross chain state oracle and TWAP

The full specification, written for a reviewer who reads the code next to it, is
[docs/STATE-ORACLE-SPEC.md](docs/STATE-ORACLE-SPEC.md). This section states the
architecture, the byte formats, the arithmetic, and the safety rules that a market
deployer must apply.

### 3.1 Header finality and the upgrade path

A header is the only trust anchor of the system. Everything below it is a pure
function of the root, so the security of a settlement equals the security of the
header set.

The registry today accepts a header when a registered relayer signs the exact
payload

```
HeaderPayload(chainId, blockNumber, timestamp, stateRoot)
  = "<chainId>|<blockNumber>|<timestamp>|<stateRoot>"
```

with an Ed25519 key. The registry stores the lowercase hexadecimal form of the
root, so a client that formats the payload from a JSON response reproduces the
signed bytes. `SetThreshold` raises the number of distinct relayer keys that a
header needs, up to the number of distinct keys registered, and
`SubmitHeaderBundle` accepts a comma separated list of `address:signature`
attestations where every signer must be registered and no key counts twice, even
when the owner registered it under two addresses or in two spellings. The
registry stores each key as its 32 bytes in 64 lower case hex digits and counts
keys by those bytes. `SetRequireSignature(false)` lifts the requirement, which is
appropriate only on a local chain where the submission path is already
controlled, and the default keeps the requirement in force.

The registry rejects a second header for a block that carries a different root and
treats a repeated header with the same root as a no operation. The first rule
prevents a relayer from rewriting history inside the registry, and the second
makes submission idempotent for concurrent clients.

The three layers meet at one interface,
`HeaderOf(chainId, blockNumber uint64) (Header, bool)`, and the layers below never
see how a header was attested. The attestation is therefore replaceable without a
change to a consumer:

1. A light client of the foreign consensus, such as the CometBLS verifier that the
   Gnoland ecosystem uses for cross chain proofs on a Tendermint chain.
2. A sync committee verifier for Ethereum, which checks the aggregate signature of
   the next committee against the current one.
3. A zero knowledge proof of a header and a batch of storage proofs, which removes
   the per slot cost of the trie walk.

A storage market's `BlockNumberMin` is an **absolute lower bound** on the proof
block. For example, a minimum of 1,000 rejects block 999 and accepts both block
1,000 and a newly produced block 1,200. It does not count confirmations, compare
the block with a canonical tip, or verify consensus finality.

Relayers must apply the source chain's finality policy **before** attesting each
header, including both endpoints of a price average. The registry rejects a
different root for the same chain and height. There is no header replacement
procedure or proof challenge window. A market close time limits when settlement
can occur; it does not make an already registered root reversible.

### 3.2 Merkle Patricia Trie proof verification

A proof is the answer of `eth_getProof` for one account and one or more storage
slots, expressed as a list of hexadecimal nodes. `p/gauge/mpt` is a pure function
of those bytes.

**RLP.** The decoder accepts only canonical forms: a single byte below `0x80` as
itself, a string of up to 55 bytes behind `0x80 + length`, a longer string behind
`0xb7 + lengthOfLength`, a short list behind `0xc0 + length`, and a long list
behind `0xf7 + lengthOfLength`. It rejects a one byte string that was wrapped in a
header, a long form whose length fits the short form, a length with a leading zero
byte, a payload that runs past the buffer, and any byte after a complete item.
Those forms never appear in a canonical encoding, and accepting them would let a
caller present two encodings of one node.

**Node shapes and the hex prefix.** A branch holds sixteen child references and
one value. A leaf holds a path and a value. An extension holds a path and one
child. A path packs two nibbles per byte, and the high nibble of the first byte
carries the flag: zero for an even extension, one for an odd extension, two for an
even leaf, and three for an odd leaf. An odd path stores its first nibble in the
low half of the flag byte. The decoder rejects a flag above three and an even path
with a non zero low half.

**Hashing.** An embedded child is a nested RLP list whose entire encoding is
shorter than 32 bytes. A nonempty byte-string reference must be a 32-byte
Keccak-256 digest. The verifier checks the hash of every node that it reaches
through a hash reference, including a node shorter than 32 bytes that a parent
referenced by hash, because the parent committed to that hash regardless of the
size of the child.

**The walk.** The verifier starts from the root hash, recomputes the hash of each
node, decodes it, and reads the next nibble. At a branch it follows the child of
that nibble and loses one nibble. At an extension it requires the path to be a
prefix of the remaining nibbles. At a leaf it requires the path to equal the
remaining nibbles exactly. The result is a value, a presence flag, and a validity
flag. Absence and validity are different facts: a branch without a child is a
valid proof that the key holds no value, and a hash mismatch is an invalid proof
that says nothing. The realm turns a false validity into the `PROOF` abort and a
false presence into a zero value, which is the value of a slot that was never
written.

**Keys and values.** The account trie is keyed by the Keccak-256 digest of the
twenty byte address, and the value is the RLP list
`[nonce, balance, storageRoot, codeHash]`. The storage trie is keyed by the
Keccak-256 digest of the 32 byte slot word, and the value is the RLP encoding of
the integer that the slot holds with leading zeros removed. `VerifyAccountProof`
returns the storage root, the nonce, the balance, and the code hash, and
`VerifyStorageSlotIn` takes that storage root and one slot, so a caller verifies
an account once and reads several slots at the same block. `AccountExists` is true
only for a valid proof of a present account, and `ProveAbsent` is true only for a
valid proof of an absent one.

### 3.3 Two block price average

A storage slot is a sample of one block, and a trade inside that block can move it.
A market that settles on a price needs a value that weights each price by how long
it held, and the cumulative counters of a Uniswap V2 pair give one.

A pair stores two counters. On every update it adds the marginal price as a
Q112.112 fixed point number multiplied by the seconds since the previous update.

```
price0Cumulative += (reserve1 << 112) / reserve0 * elapsed
price1Cumulative += (reserve0 << 112) / reserve1 * elapsed
```

For two verified blocks A and B with B later than A, the average is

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
and the realm refuses the average with the `STATE` code.

The counter is a plain uint256 and is allowed to wrap. `CumulativeDelta` takes the
plain difference when the second reading is at least the first and takes
`2^256 - a + b` otherwise, computed in 256 bit arithmetic from the all one word.
`TwapPrice` decodes the average into a human price scaled by 1e18, adjusted for the
decimal difference of the two assets.

```
price = average * 10^(18 + decimals) / 2^112
```

A time weighted average gives each price a weight proportional to how long it
held. A price that is moved by `ΔP` for `Δt` seconds of a window of `W` seconds
moves the average by `ΔP × Δt / W`, so the effect depends on the size of the move
as well as on its duration. A longer window dilutes a short distortion, and a
trader who holds a distorted price pays the swap fee and the slippage of the trades
that produce it for as long as it is held. Gauge recommends a window of at least
thirty minutes. The realm does not enforce a minimum window. It records the window
in seconds next to the average, and a client should check it before trading.

The window is measured by the pair's own clock: it runs from the last update that
the pair recorded at or before block A to the last update at or before block B.
When the pair trades rarely, that interval can differ from the time between the
two blocks. In the recorded demo run the blocks were 228 seconds apart and the
average covered 720 seconds.

### 3.4 Settlement in the resolver

`r/gauge/resolver` binds a market to a slot or to a pair of blocks and settles the
market from a verified value.

| Function | Effect |
| --- | --- |
| `CreateStorageMarket(cur, description, chainId, contractAddr, storageSlot, blockNumberMin, op, threshold, upper, close, dispute, canClose)` | Opens a market bound to one storage slot, with the lowest accepted block and the comparison |
| `ResolveFromStateOracle(cur, marketId, blockNumber, accountProof, storageProof)` | Verifies the slot against a registered header and settles the market |
| `ResolveFromVerifiedSlot(cur, marketId, blockNumber)` | Settles from the slot cache, so the second and later markets on one slot need no proof |
| `CreateTwapMarket(cur, description, chainId, contractAddr, cumulativeSlot, timestampSlot, blockA, blockB, decimals, op, threshold, upper, close, dispute, canClose)` | Opens a market bound to one average over two blocks |
| `ResolveTwapFromStateOracle(cur, marketId, accountProofA, cumulativeProofA, timestampProofA, accountProofB, cumulativeProofB, timestampProofB)` | Verifies both blocks, computes and records the average, and settles the market |
| `ResolveTwapFromVerifiedAverage(cur, marketId)` | Settles from the average that is already recorded for the same contract, slots, and blocks, with no proof |
| `CreatePayoutMarket(cur, description, chainId, contractAddr, conditionId, blockNumberMin, threshold, close, dispute, canClose)` | Opens a market on the payout that a ConditionalTokens contract records for one condition |
| `ResolvePayoutFromStateOracle(cur, marketId, blockNumber, accountProof, numeratorProof, denominatorProof)` | Verifies the YES numerator and the denominator at one block and settles, refusing a condition with no reported payout |

The operator is the same set that the report path uses: `EQ`, `GT`, `LT`, `GTE`,
`LTE`, and `NEQ`. A condition with a non zero upper bound also requires the value
to stay at or below it, which expresses a range. The market stores the block and
the value that the proof established, so a second settlement cannot use a
different block or a different value. The proof path needs no report and no
dispute window, because the value is a cryptographic fact about the root. A market
with a proof binding refuses `SubmitReport` and `ResolveExpiredFalse`, so neither a
relayer report nor the close time can settle it against the proof. After its close
it waits for a proof. The report path keeps its dispute window for the condition
types that have no slot to prove.

The average record is keyed by the chain, the contract, the two slots, and the two
blocks. Every slot is keyed by its 32 byte word, so `0xa` and its zero padded form
name the same slot. Only `ResolveTwapFromVerifiedAverage` skips the proofs. The
proof entry `ResolveTwapFromStateOracle` verifies all six proofs on every call,
even when the average is already recorded. Measured in `gno test` with the
captured Ethereum pair:

| Settlement | Gas |
| --- | ---: |
| First market on a range, from six proofs | 415,087,819 |
| Second market on the range, from six proofs again | 410,676,220 |
| Third market on the range, from the recorded average | 9,241,565 |

### 3.5 Mirroring a Polymarket market

Polymarket settles a binary market on Polygon when its oracle, the UMA adapter or
the `NegRiskAdapter`, calls `reportPayouts` on the ConditionalTokens contract at
`0x4D97DCd97eC945f40cF65F87097ACe5EA0476045`. The adapter keeps only its own
question records and does not store the answer. ConditionalTokens stores it in
`payoutNumerators` (slot 3) and `payoutDenominator` (slot 4), keyed by the
condition id, so a mirror binds to ConditionalTokens.

One slot cannot carry the answer, because an open condition reads zero in every
slot and a one slot market would settle it as NO. A payout market proves the YES
numerator and the denominator at the same block and refuses to settle while the
denominator is zero.

1. Read the market from the Polymarket Gamma API and check its `version` field.
   Only a `v1` market resolves through ConditionalTokens. Markets created on
   Polymarket Protocol V2 since 2026-11-23 resolve through a separate oracle, and a
   payout market on such a condition never settles.
2. Take the `conditionId` of the market. Open the mirror with
   `CreatePayoutMarket` on chain 137, on ConditionalTokens, on that condition id,
   with `BlockNumberMin` set to the earliest source block that the market terms
   accept. `PayoutSlots` derives the two slots.
3. After the oracle reports, any holder supplies the account proof and the proofs
   of the two slots at a registered block at or above the minimum, and calls
   `ResolvePayoutFromStateOracle`. The market resolves YES when the YES share of
   the payout, scaled by 1e18, is at or above the threshold.

A payout market is a binary market on the payout ratio. A 50-50 resolution writes
`[1, 1]`, which resolves YES at a threshold of 5e17 and NO above it, while a
Polymarket position on the same split pays half to each side.

The following assumptions matter when evaluating a mirror:

1. Source finality. A minimum proof height only excludes older blocks. Relayers
   must verify finality independently before submitting the root.
2. Settlement timing. Storage proofs do not enter the signed-report dispute
   window. Once a valid proof settles a market, the result cannot be challenged
   or superseded by a later proof. The close time of the market ends trading, and
   the market then stays open for settlement until a proof arrives; the expiry
   path that settles a report market NO does not apply to it.
3. No outcome. When the source never reports, the market never settles. The
   market realm has no cancellation or refund path today, so a holder can only
   merge a YES and NO pair back into collateral.
4. Oracle replacement. ConditionalTokens is not a proxy, and it writes a payout
   once. Polymarket replaces an adapter with a new deployment, which changes the
   condition id of new markets, so the condition id must come from the market.
5. Monitoring. `SlotVerified`, `PayoutMarketResolved`, and `HeaderSubmitted` carry
   the chain, block, contract, slots, and values, so a monitor compares every
   settlement with a second provider. Monitoring does not delay payout.

Section 5 of [docs/STATE-ORACLE-SPEC.md](docs/STATE-ORACLE-SPEC.md) gives the slot
derivation and the sources. `proofs.PolygonCTF` replays a resolved YES condition,
a resolved NO condition, and an open condition from one Polygon block.

### 3.6 Recorded evidence

`p/gauge/mpt/proofs` holds six captures taken from public nodes with
`tools/fetch_eth_proof.py`. The test suite verifies them with the same code that a
realm runs.

| Fixture | Chain | Block | Content |
| --- | --- | --- | --- |
| `EthereumPairA` | Ethereum (1) | 26603408 | Uniswap V2 USDC/WETH slots 8, 9, and 10, which hold the packed reserves with the update time and the two cumulative prices |
| `EthereumPairB` | Ethereum (1) | 26603418 | The same slots at the later block, which gives the pair for the average |
| `EthereumWETH` | Ethereum (1) | 26603419 | WETH9 storage, keyed by the keccak hash of a holder and slot 3 |
| `PolygonPool` | Polygon (137) | 98829170 | Uniswap V3 USDC/WETH slot 4, which holds the liquidity, and the exclusion of the empty slot 6 |
| `EthereumAbsent` | Ethereum (1) | 26603469 | Exclusion of an address that holds no account |
| `PolygonCTF` | Polygon (137) | 98850642 | Polymarket ConditionalTokens: the YES numerator and the denominator of a resolved YES condition, a resolved NO condition, and an open condition |

One recorded run of the live demo on 2026-12-11 produced the following numbers.
The pair recorded updates 720 seconds apart at or before block 26606467 and block
26606486, whose headers were 228 seconds apart. The average was
`7561949179640622834754697` in Q112.112, and the decoded price was
`1456378436300436851760` scaled by 1e18, which is 1456.378436300436851760 USDC per
WETH. The storage market asked whether the Polygon liquidity was at least one
unit, and resolved YES. The average market asked whether the price was at or
above 1400 USDC, and resolved YES. In the node, a second average market on the
same range asked whether the price was below 1400 USDC, settled from the recorded
average without a proof, and resolved NO. The full log is in
[docs/DEMO.md](docs/DEMO.md#a-recorded-run).

The specification has a second worked example over a 180 second window in which
the average equals the spot price to the last digit and a threshold of 1400 USDC
per WETH resolves YES.

## 4. Developer quickstart

### 4.1 Requirements

1. A checkout of [gnolang/gno](https://github.com/gnolang/gno) with a Go toolchain
   that the checkout supports.
2. The `gno` and `gnodev` commands, built from that checkout, and `GNOROOT`
   pointing at it.
3. `python3` with the `pycryptodome` package for the demo and the fixture tool,
   which provides Keccak-256 and Ed25519.
4. Outbound HTTPS to a public JSON RPC node for the live demo. The defaults are
   `https://ethereum-rpc.publicnode.com` and
   `https://polygon-bor-rpc.publicnode.com`.

### 4.2 Build the toolchain

```
git clone https://github.com/gnolang/gno
cd gno
make install
export GNOROOT=$PWD
```

`make install` builds `gnokey`, `gno`, and `gnodev` into the Go binary directory.
A single component can be built on its own, for example
`cd contribs/gnodev && go build -o gnodev .`.

### 4.3 Run the test suite

```
export GNOROOT=/path/to/gnolang/gno
gno test ./...
```

Every package has its own `gnomod.toml`, and `gnowork.toml` at the root marks the
workspace, so the command resolves `gno.land/p/gauge/...` and
`gno.land/r/gauge/...` from this repository and resolves
`gno.land/p/nt/avl/v0` and `gno.land/p/onbloc/uint256/v0` from the local
`GNOROOT` checkout. A full run reports seventeen packages as `ok` and reports
`p/gauge/mpt/proofs` as having no test files. An excerpt of one run follows.

```
ok      ./p/gauge/errors        3.39s
ok      ./p/gauge/math          0.72s
ok      ./p/gauge/mpt           0.42s
ok      ./r/gauge/pamm          1.05s
ok      ./r/gauge/resolver      2.12s
ok      ./r/gauge/stateoracle   1.15s
ok      ./p/gauge/router        8.60s
```

One package can be run with its test names and gas:

```
gno test ./r/gauge/stateoracle -v
```

`gno test` keeps realm storage between test functions in one package while it
resets bank balances, so every test clears the market registry of its own package
and funds its own coins in the same function. The negative tests use the test
builtin `revive`, because a panic that crosses a realm boundary is transaction
fatal and cannot be caught by `defer` and `recover`.

`gno test` also runs the `init` of every package without a signer, so
`unsafe.OriginCaller()` is empty there. Each realm with an administrator has an
`admin_test.gno` whose `init` calls `testing.SetOriginCaller`. gno runs init
functions in file name order, so that call comes before the realm's own `init`,
which then records the test account as the deployer. A package that a test only
imports keeps an empty signer. The state oracle then belongs to its own address,
and the resolver tests and the live demo act as that address to register
relayers.

### 4.4 Run a local node and query the realms

```
cd /path/to/gauge
gnodev local --no-web .
```

The node loads the workspace and serves the RPC endpoint on
`http://127.0.0.1:26657`. A realm renders through `vm/qeval`, where the data
parameter is the base64 form of the expression. The command below renders the
state oracle, and it was run against a local node for this README.

```
curl -s "http://127.0.0.1:26657/abci_query?path=%22vm/qeval%22&data=Z25vLmxhbmQvci9nYXVnZS9zdGF0ZW9yYWNsZS5SZW5kZXIoIiIp"
```

All ten realms rendered through the node, and an empty node returned the following
state.

| Realm | Render output on an empty node |
| --- | --- |
| `r/gauge/shares` | `# Gauge share ledger` with `ids with supply: 0` |
| `r/gauge/amm` | `# Gauge AMM` with `pools: 0` |
| `r/gauge/pamm` | `# Gauge collateralized markets` with `markets: 0` |
| `r/gauge/pm` | `# Gauge parimutuel markets` with `markets: 0` |
| `r/gauge/router` | `# Gauge router` with `bootstrapped markets: 0` |
| `r/gauge/orderbook` | `# Gauge orderbook` with `markets with levels: 0` |
| `r/gauge/pmrouter` | `# Gauge limit orders` with `markets: 0` |
| `r/gauge/resolver` | `# Gauge resolver` with `markets: 0`, `relayers: 0`, and the storage and average market sections |
| `r/gauge/gaspm` | `# Gauge metric markets` with the observation statistics, `public creation: true`, and `markets: 0` |
| `r/gauge/stateoracle` | `# Gauge state oracle` with `headers: 0`, `verified slots: 0`, `averages: 0`, `relayers: 0`, `signatures required: true`, `threshold: 1`, the `owner:` that deployed it, and the header, slot, and average sections |

### 4.5 Run the live mainnet demo

`docs/DEMO.md` walks through the demo, and the entry point is one script.

```
export GNOROOT=/path/to/gnolang/gno
tools/demo_state_oracle.sh
```

The script takes two to three minutes, most of which is the wait for an Ethereum
block in which the pair actually updated its counters. When the pair does not
update within the gap, the fetch retries, so a run can take several minutes. It
needs `gno`, `gnodev`, and `gnokey` on the path and no node listening at
`NODE_RPC`, because it starts a fresh gnodev node for the transactions. It
performs six steps.

1. Fetches `eth_getProof` for slot 4 and slot 6 of the Polygon Uniswap V3
   USDC/WETH pool, together with the header that roots the answer.
2. Fetches `eth_getProof` for slot 8, slot 9, and slot 10 of the Ethereum Uniswap
   V2 USDC/WETH pair at two blocks, and waits for a pair update between them.
3. Signs the three headers with one fresh Ed25519 key, so the run exercises the
   attested path of the registry.
4. Runs `gno test ./live -v` on a throwaway package under `live/`, which is
   ignored by git. The test registers the relayer, submits three headers, verifies
   two storage slots and the average, and settles a storage market and an average
   market. The expected outcomes come from the verified liquidity and price, so
   the test passes whether WETH averages above or below 1400 USDC.
5. Starts gnodev and sends three `gnokey maketx run` transactions built from
   `tools/demo_node`: the headers and a storage market settled from its proof, an
   average market settled from six proofs, and the opposite average market on the
   same range settled from the recorded average with no proof.
6. Reads the market, resolver, and state oracle views back from the node, asks
   the node to verify one live slot through `r/gauge/stateoracle.VerifyHex`, and
   exits non zero unless the node holds three resolved markets, two average
   markets with opposite outcomes, one recorded average, and a verified slot.

A condensed excerpt of the recorded run follows.

```
== running the settlement path against the live proofs
slot 0x0000...0004 of 0x45dD...0608 at Polygon block 98853696 = 7420371570418134
slot 0x0000...0006 of 0x45dD...0608 is empty, verified value 0
TWAP of 0xB4e1...c9dc slot 0x0000...000a over 720 seconds: Q112 7561949179640622834754697
TWAP price: 1456378436300436851760 (scaled by 1e18)
storage market cca02508...d43ed7 resolved=true outcome=true
average market 25951e33...5f1e6c resolved=true outcome=true
--- PASS: TestLiveStateOracle

== settling the same markets in a gnodev node at http://127.0.0.1:26657
   headers_and_storage
      storage market 0324aaa7...78afb7c0 value 7420371570418134 outcome true
   average_from_proofs
      average market 35dc3e14...c55eadda price 1456378436300436851760 outcome true
   average_from_record
      average market fb29ea62...d535546e2 settled from the record, outcome false

== reading the settled state from the node
   markets: 3
   - Polygon pool liquidity above one at block 98853696
     status: resolved true
   - USDC/WETH average at or above 1400 USDC between the pair updates recorded at blocks 26606467 and 26606486
     status: resolved true
   - USDC/WETH average below 1400 USDC, same range as 35dc3e14...c55eadda
     status: resolved false
   VerifyHex -> ("7420371570418134" string) (true bool)
   node state checked: 3 resolved markets, opposite average outcomes, 1 recorded average
```

The Polygon slot 4 of a Uniswap V3 pool is the active liquidity, and the run proves
it twice: once inside the test and once inside the node, against the same header.
Slot 6 is empty, and the test proves that as well, which exercises the exclusion
path.

The script accepts environment overrides. `SKIP_NODE=1` stops after the test and
then needs only `gno`, `GAP_SECONDS` sets the wait between the two Ethereum
blocks, `ETH_RPC` and `POL_RPC` point at other nodes, and `NODE_RPC` sets the
address that the started node listens on.

### 4.6 Refresh the checked in fixtures

The test suite ships captures that were taken the same way, so `gno test ./...`
needs no network. They live in `p/gauge/mpt/proofs` and are produced with
`tools/fetch_eth_proof.py`.

```
python3 tools/fetch_eth_proof.py \
  --address 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc \
  --slot 0x8 --slot 0x9 --slot 0xa --blocks 2 --gap-seconds 60 --require-change \
  --gno-out /tmp/pair.gno --gno-package proofs --gno-var EthereumPair
```

`proofs.PolygonCTF` is produced the same way from the ConditionalTokens contract,
with one `--slot` per payout slot. Section 5 of `docs/STATE-ORACLE-SPEC.md` gives
the slot derivation. Only the `var` block of a generated file goes into
`proofs.gno`, because the package already declares `Snapshot`.

A refresh changes the block numbers and the values, so the expected values in
`p/gauge/mpt/mpt_test.gno`, `r/gauge/stateoracle/stateoracle_test.gno`, and
`r/gauge/resolver/payout_test.gno` must be updated in the same commit. The assertions state exact numbers on purpose: a
verifier that returns a plausible value has not been tested.

## 5. Repository layout

```
p/gauge/math        checked arithmetic, mulDiv, sqrt
p/gauge/ledger      ERC6909 style multi token ledger
p/gauge/amm         constant product pool engine
p/gauge/feehook     dynamic fee policy
p/gauge/router      merge solver and quote math
p/gauge/errors      failure codes shared by every realm
p/gauge/mpt         RLP, Merkle Patricia Trie, and Ethereum proof verification
p/gauge/mpt/proofs  replay data captured from live chains
r/gauge/shares      share ledger realm
r/gauge/amm         pool registry realm
r/gauge/pamm        collateralized market realm
r/gauge/pm          parimutuel market realm
r/gauge/router      market making router realm
r/gauge/orderbook   price level orderbook realm
r/gauge/pmrouter    escrowed peer to peer order realm
r/gauge/resolver    oracle realm, including storage proof and average markets
r/gauge/stateoracle cross chain header registry and verified slot reader
r/gauge/gaspm       metric market factory realm
tools               live proof fetcher and demo script
docs                design, porting, oracle, and demo notes
```

## 6. Test coverage

The suite follows the areas of the Foundry suite. Each area maps to the Gno test
file that covers it in [docs/PORTING.md](docs/PORTING.md#upstream-inventory).

1. Core `PAMM` and `PM` lifecycle, fees, refund mode, and early close.
2. `PMFeeHook` dynamic fee curves, skew protection, price impact limits, close
   window modes, and volatility.
3. The merge solver property suite, including all seven overflow guards.
4. Router vault accounting, order routing, and merge paths.
5. Time weighted prices, including the vault's price windows, the bound on a
   swap held for one block, the fill price after a real move and its floor at
   the block-open probability, quotes that match the buy in the next block, the
   rebalance that waits for the window to catch up and its boundary at 200 basis
   points, times past 2^32 seconds, and what the vault refuses without a window,
   unpaid multicast operations, and MsgCall arguments.
6. Resolver and metric factory behavior.
7. Regression cases for the Solidity bug fixes.
8. The price level orderbook: placement, partial and full fills, cancel and claim,
   proportional rewards, depleted levels, migration, views, and multi level sweeps.
9. The escrowed peer to peer layer: placement on both sides, fills, the all or
   nothing flag, exact escrow on the last fill, cancel and claim, discovery views,
   fill then swap, and the escrow guards.
10. The cross chain state oracle: RLP round trips and canonical form rejection, the
    hex prefix encoding, branch, extension, leaf, and inline node proofs, tampered
    node and root rejection, exclusion proofs, header attestation and quorum,
    storage proof settlement, and two block price averages.

The distribution of the 506 test functions is:

| Package | Test functions |
| --- | --- |
| `p/gauge/math` | 13 |
| `p/gauge/errors` | 3 |
| `p/gauge/ledger` | 10 |
| `p/gauge/amm` | 9 |
| `p/gauge/feehook` | 13 |
| `p/gauge/router` | 22 |
| `p/gauge/mpt` | 19 |
| `r/gauge/shares` | 7 |
| `r/gauge/amm` | 21 |
| `r/gauge/pamm` | 53 |
| `r/gauge/pm` | 17 |
| `r/gauge/router` | 133 |
| `r/gauge/orderbook` | 65 |
| `r/gauge/pmrouter` | 29 |
| `r/gauge/resolver` | 42 |
| `r/gauge/gaspm` | 32 |
| `r/gauge/stateoracle` | 18 |
| Total | 506 |

The demo package adds one test, `TestLiveStateOracle`, which runs against bytes
that were fetched from a public node minutes earlier. `r/gauge/amm` also runs one
file test, `foreign_realm_filetest.gno`, as a realm outside the deployment: it
changes every amount that the AMM hands out and checks that the stored pool does
not change.

## 7. Documentation

| Document | Content |
| --- | --- |
| [docs/STATE-ORACLE-SPEC.md](docs/STATE-ORACLE-SPEC.md) | Protocol specification of the header registry, the proof verifier, the average, the realm API, and the mirroring policy |
| [docs/DEMO.md](docs/DEMO.md) | How to run the live demonstration and a full recorded run with the numbers it printed |
| [docs/DESIGN.md](docs/DESIGN.md) | Design of the protocol: primitives, invariants, pricing, fee policy, and trust boundaries |
| [docs/PORTING.md](docs/PORTING.md) | Mapping from each Solidity contract and test file to Gno, and the behaviors that the port deliberately omits |
| [docs/VAULT-SPEC.md](docs/VAULT-SPEC.md) | Specification of the vault accounting: the product-sum method, its integer rules, and the required tests |
| [docs/CLEAN-ROOM.md](docs/CLEAN-ROOM.md) | Record of how the vault accounting was written and which sources each party saw |

## 8. Credit

The protocol design, the contract architecture, the fee model, and the test
expectations come from [z-fi/pm](https://github.com/z-fi/pm), which is released
under the MIT License and authored by z0r0z (Ross Campbell). The AMM core follows
[ZAMM](https://github.com/zammdefi/ZAMM), which is also released under the MIT
License. Every file that carries derived logic states this in its header. Gauge
changes the execution environment, the arithmetic library, the storage layout, and
the oracle model, and it adds Gno specific safety properties. It does not change
the economic design of the markets.

The vault accounting of `r/gauge/router` follows the product-sum method of the
paper "Scalable Reward Distribution with Compounding Stakes" (Liquity, 2020) and
the `StabilityPool.sol` of Liquity v1, which is released under the MIT License.
The parameters (a product that starts at 10^36, rescaling by 10^9, and a floor of
one share per side) are our design choices; Liquity v2 also uses them. The code
was written from [docs/VAULT-SPEC.md](docs/VAULT-SPEC.md) without reference to
the Liquity v2 source, and [docs/CLEAN-ROOM.md](docs/CLEAN-ROOM.md) records the
process.

The cross chain state oracle, the Merkle Patricia Trie verifier, and the average
layer are Gauge native and have no upstream counterpart, because the source
contracts read foreign state through `staticcall`.

## 9. License

AGPL-3.0-or-later. The upstream `z-fi/pm` and `ZAMM` repositories are MIT
licensed, and their notices are preserved in the credit section above and in the
header of every file that carries derived logic. See [LICENSE](LICENSE) for the
full text.
