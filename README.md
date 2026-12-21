<div align="center">
  <img src="https://github.com/gaze-protocol.png" width="200px" />
  <h1>Gaze</h1>
</div>

Gaze is a prediction market protocol written for Gno.land. It ports the nine
Solidity contracts of [z-fi/pm](https://github.com/z-fi/pm) by z0r0z (Ross
Campbell) and the [ZAMM](https://github.com/zammdefi/ZAMM) constant product AMM
that they depend on, and it adds a Gaze native layer that the source does not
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

## Mainnet deployment (`gnoland-1`)

Mainnet deployment link: [https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets)

Mainnet realm or package path: `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets`

Submitted on gnoland-1 at [block 2,359,046](https://rpc.gno.land/tx?hash=0x1a4db0faccc7efb73cc98d1e9cf331e83a3994a59858f709e663a991ef9b921b&prove=false). [All 19 mainnet packages and transaction receipts](docs/MAINNET.md)

### Final submission update · Dec 18

We merged [unified order execution](https://github.com/junhoyeo/gaze/pull/7). The new router compares prices across shared liquidity pools and individual limit orders, then can fill a single trade from both. Traders can also [place, replace, and cancel their own limit orders](https://github.com/junhoyeo/gazeprotocol-frontend/pull/31). The new [Gnoweb interface](https://github.com/junhoyeo/gaze/pull/6) adds market and portfolio views and lets users review transactions before signing with Adena.

## At a glance

| Item | Value |
| --- | --- |
| Upstream | z-fi/pm (MIT, nine contracts) and ZAMM (MIT) |
| Realms under `r/gaze` | 13 |
| Packages under `p/gaze` | 8, including `mpt`, `mpt/proofs`, `math`, and `errors` |
| Test suite | 733 test functions across 20 packages |
| Settlement paths | Ed25519 attested relayer reports with a dispute window, and permissionless storage proofs with no dispute window |
| License | AGPL-3.0-or-later |

## Deployment

For new Polygon mirrors, see [routed payout markets](docs/ROUTED-PAYOUTS.md).
The additional `payoutresolver` realm is tested locally and is not part of
the 18 submitted v3 packages.

For a fresh deployment, see [unified execution](docs/UNIFIED-EXECUTION.md)
for price priority across pooled levels and individual orders, and
[gnoweb markets](docs/GNOWEB-MARKETS.md) for the corresponding realm pages.
The public Onyx v2 contracts have not changed. Their market IDs and balances
stay on v2.

The [Gaze frontend repository](https://github.com/junhoyeo/gazeprotocol-frontend)
contains the source for the [Gaze website](https://gazeprotocol.org/), the
[research archive](https://gazeprotocol.org/blog/), and the Live and Practice
market apps.

[Watch the Onyx demo](https://youtu.be/DydMq5sIGRo) or
[open Live markets](https://gazeprotocol.org/app/live/markets/).
The [deployment manifest](https://github.com/junhoyeo/gazeprotocol-frontend/blob/main/public/deployments/onyx.json)
identifies the RPC endpoint, package paths and block anchor used by the browser.
The [Practice app](https://gazeprotocol.org/app/) uses a simulated balance.

### Onyx v2: the Live application

The [Gaze directory](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/home) and
[Live market](https://gazeprotocol.org/app/live/market/?id=a2caa5784cf30b4b3e9b1d7e388494c52b8e75466d57bc71ebbed657ef956d32)
read the same Onyx market. The browser can display its state without opening a
wallet. At block 1,886,101 the creator supplied 20 testnet GNOT to open the
market. Its ID is `a2caa5784cf30b4b3e9b1d7e388494c52b8e75466d57bc71ebbed657ef956d32`.
The demo shows an unsigned simulation of `BuyWithPolicy`: 1 GNOT for 1.945575 YES
at the observed reserves. An actual trade requires a signature and inclusion.

The [v2 router](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/router) exposes the
[Live interface](docs/LIVE-FRONTEND.md), including `FrontendVersionJSON` and
`BuyWithPolicy`. The nine trading and resolution realms use the `gaze/v2/`
prefix below the original deployer address. They reuse the seven libraries and
the unversioned [state oracle](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle). The `home` realm provides the
separate gnoweb directory; see its [source and path mapping](docs/ONYX-HOME-SOURCE.md).
The [gnoweb markets realm](docs/GNOWEB-MARKETS.md)
adds public portfolio and pooled position views and links to native action
forms. It is not part of the Onyx v2 deployment.

Read the current router without a key:

```sh
gnokey query vm/qrender \
  -data "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/router:" \
  -remote https://rpc.onyx.testnets.gno.land:443
```

### Original Onyx deployment

The table and CLI examples below refer to the original deployment from
[`d42c616`](https://github.com/junhoyeo/gaze/tree/d42c616781b53ed820e91345cacef09526325bc4).
Its package paths, balances and market IDs remain separate from v2. Its router
supports `Buy` but predates `BuyWithPolicy`. See the
[deployment comparison](docs/LIVE-ONYX-READINESS.md).

| Network | Chain ID | Router realm | Package status |
| --- | --- | --- | --- |
| Onyx testnet | `onyx-1` | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router`](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router) | [GPAS](https://gpas.onyx.testnets.gno.land/?path=gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router) |

Seventeen packages were published on Onyx, pure packages first and then realms, each
after the packages it imports:

- `gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/...`: `errors`, `mpt`, `math`, `feehook`, `ledger`, `amm`, `router`
- `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/...`: `stateoracle`, `shares`, `amm`, `pm`, `pamm`, `gaspm`, `orderbook`, `pmrouter`, `resolver`, `router`

`p/gaze/mpt/proofs` holds recorded proofs for the tests only and is not
published. A published package contains its production `.gno` files, its
`gnomod.toml` and, where it carries derived code, its `NOTICE.md`. The tests
stay in this repository. The original deployment used the v1.8.1 CLI.
The Live client identifies the running chain from the deployment manifest and RPC.

#### Original realm examples

Reading needs no key. Every realm renders its state on gnoweb, for example the
[router](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router), the
[collateralized markets](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm) and the
[state oracle](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle). The same view from the command
line:

```sh
gnokey query vm/qrender \
  -data "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router:" \
  -remote https://rpc.onyx.testnets.gno.land:443
```

Trading needs a funded key. `BootstrapMarket` creates a market, seeds its pool
with the coins it is sent and returns the YES and NO share ids. Its arguments
are the question, the resolver address, the close time in Unix seconds, whether
the resolver may close early, the pool fee tier id (the tests use `30`), the
seed amount in ugnot and the receiver of the liquidity tokens:

```sh
gnokey maketx call -pkgpath "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router" \
  -func BootstrapMarket -args "Will it rain in Seoul on 2027-01-01?" \
  -args <resolver g1 address> -args 1798815600 -args true -args 30 \
  -args 10000000 -args <your g1 address> -send 10000000ugnot \
  -gas-fee 100000ugnot -gas-wanted 100000000 \
  -chainid onyx-1 -remote https://rpc.onyx.testnets.gno.land:443 <key name>
```

`Buy` takes the market id, `true` for YES or `false` for NO, the collateral to
spend in ugnot, the least number of shares to accept and the receiver. Run it
first with `-simulate only` to see the shares it delivers without broadcasting.

```sh
gnokey maketx call -pkgpath "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router" \
  -func Buy -args <market id> -args true -args 1000000 -args 0 \
  -args <your g1 address> -send 1000000ugnot \
  -gas-fee 100000ugnot -gas-wanted 100000000 \
  -chainid onyx-1 -remote https://rpc.onyx.testnets.gno.land:443 <key name>
```

The original Onyx demo created a market with the same question: "Will Gaze be live on Gno.land mainnet by 2026-12-18 10:00 KST?"
(market id `1a0eb0a1dd2abf0b4c4dd97f561935981ac9e079b22907bb10c5596a89b486a0`). `BootstrapMarket` created it with a 20 GNOT seed
(transaction `q+15t25u5j5dzqcxRPq9V0LvTwgI7u1kWCLc7tq8eTc=`, height 1,884,536, 68,112,876 gas), and a
`Buy` of YES for 2 GNOT received 3.805776 YES shares through the AMM
(transaction `2v4siojoOW5B/U9vJZOp09pTXJZIIIjcsNFtHx8aGZU=`, height 1,884,541, 63,477,374 gas). The
[market realm](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm) and the [AMM](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm)
show the result. The deployer resolves it after it closes.

The [research archive](https://gazeprotocol.org/blog/) distinguishes these original
transactions from the [cost of the v2 deployment](https://gazeprotocol.org/blog/the-cost-of-publishing-on-onyx/).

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

Gaze keeps two economic primitives and one market making layer.

1. A collateralized market in `r/gaze/pamm` locks one collateral denom, mints one
   YES share and one NO share per unit of collateral, and lets a holder merge the
   pair back into collateral or claim the winning side after resolution. The pair
   is always redeemable at par, so share supply is fully backed at every moment.
2. A parimutuel market in `r/gaze/pm` collects a single pot of collateral, sells
   YES and NO at par, and pays the winning side pro rata. When one side is empty
   at resolution the pot refunds at par, and the resolver may take a fee of at
   most ten percent of the pot.
3. The market making layer makes those shares tradable. `r/gaze/router` runs a
   vault and routes trades, `r/gaze/amm` runs the constant product pools,
   `r/gaze/orderbook` runs ask and bid pools at fixed price levels, and
   `r/gaze/pmrouter` runs peer to peer orders with escrow.

The router keeps separate YES and NO inventories. A vault sale reduces each
provider's balance on that side by the same fraction. The product-sum method
from “Scalable Reward Distribution with Compounding Stakes” (Liquity, 2020)
lets the router calculate each claim from snapshots rather than visiting every
provider. An earnings claim does not change the deposit.

**What a buyer pays.** The vault needs a full 30 minutes of two-sided pool
history. It uses the highest probability observed for the outcome being bought,
including updates in the current block, plus half the spread, capped at par.
The whole-share invoice rounds up. Both reserves must have covered the entire
sellable quantity throughout the window. Otherwise the vault offers nothing
and the order can continue to the AMM or the mint path. The displayed time
average is not a guaranteed execution quote.

**What a provider earns.** Each provider keeps its own remaining outcome
shares. Neither an operator nor settlement may merge them with a different
provider's shares. Separately, `FundBudget` funds a trading-period incentive.
The split uses how many shares were supplied, for how long, and the average
probability over the market's life. A provider keeps the time already earned
when withdrawing. A claim does not reset the clock.

**What finalization does.** `FinalizeMarket` can finish a resolved market with
providers still on the books. It releases only amounts demonstrably unowned.
Providers can still withdraw their shares and claim their earnings. A later
call can collect new rounding dust, not the same funds twice.

**What stays after collection.** Only the owner's withdrawal or claim can
retire a vault position, and only after both sides have no deposit, pending
collateral or unresolved incentive share. `HasUnrealizedReward` distinguishes
an outstanding accounting step from a positive payment. The
[storage study](docs/STORAGE-LIFECYCLE.md) compares records and payouts
across growing market histories, including a 400-day simulated absence.

#### Known limits

A pool records local trades, not external information. The window cannot
identify a price that was wrong for its entire duration. One short-lived
high or low depth observation can also keep the vault expensive or unavailable
for up to 30 minutes plus one bucket (less than 150 extra seconds). The depth
check constrains an offer, not cumulative turnover after replenishment. A
withdrawal of liquidity can disable vault fills; it cannot disable LP exits.
Inactive positions stay reserved and may retain dust. There is no automatic
forfeiture. See [the vault specification](docs/VAULT-SPEC.md) for rounding,
reward eligibility, and storage changes.

### 1.2 The Gaze native extension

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
| Header registry | `r/gaze/stateoracle` | Which state root belongs to which block of which chain |
| Proof verifier | `p/gaze/mpt` | Which value does this root give to this account and slot |
| Market consumer | `r/gaze/resolver` | Did the verified value satisfy the condition of this market |

### 1.3 What is verified

The repository was verified at three levels, and each level has a command in
section 4.

1. `gno test ./...` compiles every package and realm and runs 733 test functions
   across 20 packages, including a replay of captures that real Ethereum and
   Polygon nodes served.
2. `gnodev local --no-web .` loads the workspace into a node, and `vm/qeval`
   reads the realm views through the RPC endpoint.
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
         +--> r/gaze/router      vault, trade routing, quotes
         +--> r/gaze/pamm        collateralized market entry
         +--> r/gaze/pm          parimutuel market entry
         +--> r/gaze/pmrouter    escrowed peer to peer orders
                    |
                    v
    r/gaze/orderbook    ask and bid pools at fixed price levels
    r/gaze/amm          constant product pools, fee policy record
    r/gaze/shares       ERC6909 share ledger


  settlement plane

    r/gaze/resolver -----> r/gaze/stateoracle -----> p/gaze/mpt
    condition, storage,          header registry,          RLP, hex prefix,
    and TWAP markets             verified slot cache,      trie walk,
         |                       TWAP records              eth_getProof
         |                            ^
         v                            | SubmitHeader (Ed25519)
    r/gaze/pamm                      |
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

### 2.2 Realms under `r/gaze`

The workspace includes thirteen realms. The trading and settlement realms
are separate from the market directories.

| Realm | Role | Principal entry points |
| --- | --- | --- |
| `r/gaze/shares` | ERC6909 style multi token ledger for YES and NO shares: balances, operators, allowances, per id supply, and mint and burn for a compile time list of realms, each id only by the realm that issued it | `Mint`, `Burn`, `Move`, `Approve`, `BalanceOf`, `TotalSupply`, `IssuerOf` |
| `r/gaze/amm` | Constant-product pools, liquidity, swaps, cumulative probability, rolling price and depth history | `OpenMarket`, `SyncMarket`, `AddLiquidity`, `SwapExactIn`, `CumulativeAt`, `CumulativeAtClose`, `VaultWindow` |
| `r/gaze/pamm` | Collateral custody and market lifecycle of the collateralized markets: per denom reserve, split, merge, claim, buy and sell helpers, fee policy configuration | `CreateMarket`, `Split`, `Merge`, `Claim`, `BuyYes`, `SellNo`, `Resolve`, `ReserveOf`, `FreeReserve` |
| `r/gaze/pm` | Parimutuel markets: one pot per market, pro rata payout, refund at par, resolver fee | `CreateMarket`, `BuyYes`, `SellYes`, `Resolve`, `Claim`, `Info` |
| `r/gaze/router` | Vault positions and incentives, order routing, quotes and portfolio views | `Buy`, `Sell`, `BuyWithSweep`, `QuoteBuy`, `GetUserFullPosition`, `TwapPriceBps`, `SettleRebalanceBudget`, `IsFinalized` |
| `r/gaze/orderbook` | Price level orderbook of `MasterRouter`: ask pools, bid pools, reward accumulators, sweeps, position migration, and the orderbook views | `MintAndPool`, `FillAsk`, `SellToBid`, `SweepAsks`, `SweepBids`, `GetOrderbook`, `AskPage`, `BidPage` |
| `r/gaze/pmrouter` | Escrowed peer to peer limit orders of `PMRouter`: make, fill, cancel, claim, discovery views, and the fill then swap entry | `MakeOrder`, `FillOrder`, `CancelOrder`, `ClaimProceeds`, `QuoteOrderFills`, `FillOrdersThenSwap`, `GetActiveOrdersPage`, `PruneExpiredOrders` |
| `r/gaze/payoutresolver` | New router markets bound to legacy Polygon payouts | `CreatePayoutMarket`, `ConditionOf`, `ResolvePayoutFromStateOracle` |
| `r/gaze/resolver` | Oracle realm: the condition types of `Resolver.sol` on signed reports with a dispute window, plus storage slot markets and TWAP markets settled from state proofs | `CreateNumericMarket`, `SubmitReport`, `Finalize`, `CreateStorageMarket`, `ResolveFromStateOracle`, `CreateTwapMarket`, `ResolveTwapFromStateOracle` |
| `r/gaze/gaspm` | Metric market factory of `GasPM.sol`: 32-sample rolling views and indexed history, statistics, market kinds, window variants, rewards, cooldown, and ownership | `Update`, `CreateMarket`, `CreateWindowMarket`, `AverageSince`, `InRange`, `SetObservationReward` |
| `r/gaze/stateoracle` | Cross chain header registry, verified slot cache, and TWAP records that settlement reads | `SubmitHeader`, `SubmitHeaderBundle`, `VerifyAndStoreSlot`, `VerifyAndComputeTwap`, `ReadSlot`, `TwapOf`, `HeaderOf` |
| `r/gaze/home` | Onyx v2 market directory | `Render` |
| `r/gaze/markets` | Market and portfolio pages, trade previews and Adena links | `Render` |

### 2.3 Packages under `p/gaze`

The repository holds eight packages. A `p/` package holds stateless logic that a
realm stores and calls, so it can be tested without a chain.

| Package | Role |
| --- | --- |
| `p/gaze/math` | Checked 256 bit arithmetic on top of `gno.land/p/onbloc/uint256/v0`: `Add`, `Sub`, `Mul`, `Div`, `MulDiv`, `MulDivUp`, basis point helpers, `Sqrt` by Newton iteration, absolute difference, decimal parsing, and formatting |
| `p/gaze/errors` | The failure vocabulary shared by every realm. Every first party abort reads `gaze: <CODE> <detail>`, and `CodeOf` extracts the code. `RequireAddress` is the one check of an address that a realm stores |
| `p/gaze/ledger` | The ERC6909 style multi token ledger data structure over AVL trees: balances, operators, allowances, and supply per id, plus `DeriveId`, the length prefixed hash behind every share id |
| `p/gaze/amm` | The constant product pool engine: pool state, LP shares, minimum liquidity, exact in and exact out swap math, price impact, and the accumulator of the YES probability |
| `p/gaze/feehook` | The dynamic fee policy that replaces `PMFeeHook.sol`: bootstrap decay on four curves, skew protection, asymmetric imbalance, volatility, the four close window modes, fee cap, and the price impact limit |
| `p/gaze/router` | Routing math: `MergeSwap` plans integer sales for both routers using the pool quote and the enabled impact ceiling. `CalcSwapAmountForMerge` supplies a starting estimate. Other helpers: `OptimalSplit`, `CollateralFromMerge`, `VaultQuote` |
| `p/gaze/mpt` | RLP decoding and encoding, the hex prefix path encoding, the branch, extension, leaf, and exclusion walk, and the Ethereum account and storage proof helpers that consume the answer of `eth_getProof` |
| `p/gaze/mpt/proofs` | Data only package of captures taken from live chains, so the verifier is tested against bytes that a real chain produced without a network connection |

### 2.4 Storage and arithmetic

Gno realms must not keep unbounded native maps, so every growable collection is an
`avl.Tree` keyed by a string. Market ids and pool ids stay keccak256 hashes
encoded as hex, which gives `O(log n)` reads. Each realm that mints shares hashes
its own package path and length prefixed fields, so the ids differ from those of
the Solidity helpers (section 2.5, Share ids). The composite keys are `id/owner`
for a share balance, `id` for supply, `owner/operator` for an operator,
`owner/operator/id` for an allowance, `marketId/user` for a vault position, and a
zero padded creation index for the market tables.

Native integer arithmetic wraps on overflow, so protocol amounts use
`uint256.Uint` internally. At the wallet boundary, individual trade, transfer
and liquidity operations take checked `int64` amounts. Metrics, thresholds
and allowances use decimal strings so they can span the full unsigned range
(section 2.5). Two behaviors deliberately match the source: the seven overflow guards
of the merge solver return zero, and the volatility fee clamps its variance at
zero before the square root.

### 2.5 Trust boundaries

The realms that may mint shares are a compile time list, and only the realm that
issued an id mints or burns it (Share ids below). A user realm may act only
on its own position, a deployment realm may act for a position it services, and
the share ledger and the pool realm check which case applies before they move
shares. Collateral custody stays with `r/gaze/pamm`, which tracks a reserve per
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
  inside `r/gaze/amm` and takes neither from its caller. Only chain time feeds
  the YES accumulator behind the router's time weighted price, the probability
  the pool records at the first update of each block (`BlockOpenYesBps`), the
  volatility history, and the close halt. The pool keeps full 64-bit seconds,
  where ZAMM keeps them modulo 2^32. `CumulativeAt` reads the block time too;
  the fee and quote views that take a `now` argument, such as `QuoteExactIn`,
  change nothing. Swaps stop at the close, but liquidity can still move after
  it, so the first update after the close keeps the accumulator at the close,
  and `CumulativeAtClose` supplies that value to the lifetime incentive
  calculation and the post-close TWAP view.
- `GetPool` returns a copy of the pool. A method of a package type runs with the
  storage of the realm that owns its receiver, so a caller that held the stored
  pool could change it through the pool methods.

The market realm bounds the pools of a market. `Resolve`, `CloseMarket`, and
every fee policy change of `r/gaze/pamm` update the pool of each fee tier of the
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
| `r/gaze/router` | `Buy`, `BuyWithSweep`, `FundBudget`, `MintAndSellOther`, `MintAndVault`, `ProvideLiquidity`, `BootstrapMarket` with a seed | direct user call | exactly the collateral argument, ugnot only |
| `r/gaze/orderbook` | `MintAndPool`, `FillAsk`, `CreateBidPool` | direct user call, or the router, pamm or orderbook realm | exactly the amount spent, ugnot only |
| `r/gaze/orderbook` | `SweepAsks` | direct user call, or the router, pamm or orderbook realm | exactly the `collateralIn` ceiling, ugnot only; the unused part is refunded to `refundTo`, the caller by default |
| `r/gaze/pmrouter` | `MakeOrder` (buy), `FillOrder` (buy side) | direct user call, or the router, pamm or pmrouter realm | exactly the amount spent, ugnot only |
| `r/gaze/pmrouter` | `FillOrdersThenSwap` (buy) | direct user call, or the router, pamm or pmrouter realm | exactly the `amount` budget, ugnot only; dust the AMM cannot use is refunded to the caller |
| `r/gaze/pamm` | `Split`, `BuyYes`, `BuyNo`, `SplitAndAddLiquidity`, `CreateMarketAndSeed` | direct user call, or the router, gaspm, pamm, orderbook, pmrouter or resolver realm after `Credit` | exactly the collateral argument, ugnot only; a deployment realm sends nothing |
| `r/gaze/pamm` | `Credit` | the router, gaspm, pamm, orderbook, pmrouter or resolver realm | none; the caller transferred the coins first and spends the credit on a mint in the same call |
| `r/gaze/pm` | `BuyYes`, `BuyNo` | direct user call | exactly the amount, ugnot only |
| `r/gaze/resolver` | `CreateNumericMarketAndSeed`, `CreateRatioMarketAndSeed`, `CreateNumericMarketSeedAndBuy`, `CreateRatioMarketSeedAndBuy` | direct user call | exactly the seed plus the buy, ugnot only |
| `r/gaze/gaspm` | `CreateMarketAndBuy`, `CreateRangeMarketAndBuy`, `CreateWindowMarketAndBuy`, `CreateWindowRangeMarketAndBuy` | direct user call | exactly the seed plus the buy, ugnot only |

An exact send leaves no excess stranded in the realm. An entry point that takes
a spending ceiling requires exactly the ceiling and refunds the unused part
before it returns. The resolver and gaspm
constructors need no payment when they spend nothing. `r/gaze/pm` also accepts
a buy only when its balance covers the pot of every market, including what
resolved markets still owe winners who have not claimed, and `r/gaze/pamm`
counts those winnings when it checks a mint. The owner of
`r/gaze/gaspm` withdraws the factory's reward reserve with `Withdraw`.

#### Paying by MsgCall

Individual trading, liquidity and settlement messages, paid or unpaid, take
arguments a MsgCall can pass. The VM
converts MsgCall arguments only into types whose base is a primitive (bool,
string, integers, floats) or a byte slice or array, so amounts, minimum outputs,
limits and ceilings are `int64`, and market thresholds and bounds (`threshold`,
`lower`, `upper`) are decimal strings such as `1500`. A negative amount or a
malformed decimal aborts with a `VALIDATION` error. The enum arguments (`Op` and
`Kind`) are integers. A buy of 250000ugnot that needs at least 440000 YES shares
is one MsgCall whose send equals the amount:

```
gnokey maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func Buy \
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
gnokey maketx call -broadcast=false -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func MintAndVault \
  -args <marketId> -args 100000 -args true -args <address> -send 100000ugnot \
  -gas-fee 1000000ugnot -gas-wanted 100000000 <key> > a.json
gnokey maketx call -broadcast=false -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func Buy \
  -args <marketId> -args true -args 250000 -args 440000 -args <address> -send 250000ugnot \
  -gas-fee 1000000ugnot -gas-wanted 100000000 <key> > b.json
# tx.json: a.json with b.json's msg entries appended to its msg array
gnokey sign -tx-path tx.json -chainid dev -account-number <n> -account-sequence <seq> <key>
gnokey broadcast tx.json
```

Read the account number and sequence from `gnokey query auth/accounts/<address>`
on the same node. Step 14 of the node check uses this workflow for a paid buy
followed by an unpaid sale. It verifies that the sale can spend the shares
just bought and that a sale above the balance rolls back the entire purchase.

Use native messages for unpaid calls, including `router.DepositToVault`,
`router.WithdrawFromVault` and `router.Sell`. Omit `-send` for these calls.
The [wallet guide](docs/WALLET-MESSAGES.md) maps former batch operations to
messages and lists the remaining structured interfaces. It also distinguishes
pooled withdrawals, where zero means all, from vault withdrawals, which
require a positive amount. `tools/node_rollback_check.sh` sends both paid and
unpaid messages to a local node. See [the check](docs/DEMO.md#node-rollback-check).

The report path of the resolver accepts values only from the Ed25519 keys that
its owner registered, and refuses to settle before the dispute window of the
market has passed. Like the state oracle, it stores each key as its 32 bytes in
64 lower case hex digits, whatever spelling the owner used, and refuses a string
that is not 32 bytes of hex. A market takes its condition in the call that opens
it, through a resolver constructor. No entry attaches a condition to a market
that already exists, so a market that names the resolver but was opened in
`r/gaze/pamm` directly never settles. A market that still has no report when
its expiry grace has passed since its close settles NO through
`ResolveExpiredFalse`. The grace is the market's dispute window, and at least one
hour (`MinExpiryGrace`). From that second the resolver refuses a first report, so
a market without a report has one outcome. A report that replaces an earlier one
is accepted until the market settles, and its dispute window starts again. The
proof path has a different boundary, and section 3 states it in one place.

#### Administrators

Six realms have an administrator. Each realm records it once, in `init`, as the
account that deployed the package. Deployment and init run in one transaction,
so `unsafe.OriginCaller()` in `init` is the deployer, and no later caller can
claim the role. Only the current holder hands the role to another account, and
the former holder then loses it. `r/gaze/shares`, `r/gaze/amm`,
`r/gaze/orderbook`, and `r/gaze/pm` have no administrator.

| Realm | Role | What the role does | Handover |
| --- | --- | --- | --- |
| `r/gaze/resolver` | owner | `RegisterRelayer`, `RevokeRelayer`, `SetRequireSignature` | `TransferOwnership` |
| `r/gaze/stateoracle` | owner | `RegisterRelayer`, `RevokeRelayer`, `SetRequireSignature`, `SetThreshold` | `TransferOwnership` |
| `r/gaze/gaspm` | owner | `AddReporter`, `RemoveReporter`, `SetReward`, `SetPublicCreation`, `SetObservationReward`, `Withdraw`, and market creation while public creation is off | `TransferOwnership` |
| `r/gaze/pamm` | fee admin | `SetDefaultFeeConfig`, `SetMarketFeeConfig`, `ClearMarketFeeConfig`, `AdjustBootstrapStart` | `SetFeeAdmin` |
| `r/gaze/router` | treasury | receives the value of a market that no liquidity provider owns | `SetTreasury` |
| `r/gaze/pmrouter` | admin | `Register`, which enables orders on a market and sets its fee tier | `SetAdmin` |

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
(`DepositToVault`, `MintAndVault`, `ProvideLiquidity`,
and the mint fallback of `Buy` or `BuyWithSweep`). This checks the spelling,
not whether a recipient still controls a key. Only the owner can withdraw,
but finalization does not depend on the owner acting.

Use canonical addresses for trade and liquidity destinations, payout and
refund accounts, and the owner of a new order. The router and both books
use the caller when an optional recipient is empty. The AMM and market
calls that require a receiver do not supply that default. A seeded
`BootstrapMarket` requires an LP recipient. [Wallet messages](docs/WALLET-MESSAGES.md)
lists the differences.

On a gnodev node the deployer is the gnodev deployer key, and
`tools/node_rollback_check.sh` checks that every realm names it.

#### Share ids

`r/gaze/pamm`, `r/gaze/pm`, and `r/gaze/amm` mint into the one ledger of
`r/gaze/shares`. Each derives its ids with `ledger.DeriveId`: the keccak256 hash
of its package path, a tag, and the fields, where each of them is written as its
length in bytes in decimal, a colon, and its bytes.

| Id | Hashed after the package path |
| --- | --- |
| pamm YES (`pamm.GetMarketId`) | `YES`, creator, description, resolver, collateral |
| pamm NO (`pamm.GetNoId`) | `NO`, YES id |
| pm YES (`pm.GetMarketId`) | `YES`, creator, description, resolver |
| pm NO (`pm.GetNoId`) | `NO`, YES id |
| pool (`amm.PoolIdOf`) | `POOL`, token0 id, token1 id, fee tier; the LP token id is the pool id with the prefix `lp:` |

The creator is the immediate caller. The router, gaspm and the resolver
forward that identity through `pamm.CreateMarketFor`. Creator metadata does
not authorize closing or resolving a market or setting its fees. Derivations
without a creator are obsolete; see [market identity](docs/MARKET-IDENTITY.md).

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
shares another realm issued: `r/gaze/amm` for pool inventory, `r/gaze/router`
for vaults, and `r/gaze/orderbook` and `r/gaze/pmrouter` for escrow.
`Transfer`, `TransferFrom`, `Approve`, and `SetOperator` act for the calling
account and have no such check.

### 2.6 Failure codes and events

Every first party abort goes through `p/gaze/errors` and reads
`gaze: <CODE> <detail>`. The codes are `VALIDATION`, `STATE`, `TIMING`,
`TRANSFER`, `LIQUIDITY`, `SLIPPAGE`, `UNAUTHORIZED`, `NOT_FOUND`, `OVERFLOW`,
`PRICE_IMPACT`, `WITHDRAWAL_TOO_SOON`, `HALTED`, and `PROOF`, where `PROOF`
belongs to the state oracle and separates a rejected proof from a malformed
request. A client branches on the code and a person still reads the detail.

Events follow one schema. The name is a CamelCase verb phrase, the first argument
names the subject, and every value is a string, so a client indexes the emitted
attributes without a decoder. A monitor can follow the vault through
`VaultDeposit`, `VaultWithdraw`, `VaultPositionClosed`, `BudgetFunded`, `BudgetFrozen`,
`ProceedsClaimed`, `MarketFinalized` and `FinalizeSwept`. Identify the emitting
realm as well as the event name. Selected events are listed in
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

A storage market names one **exact** proof block, `BlockNumber`, when it opens,
as an average market names its two blocks. Settlement reads that block and no
other: the proof entry verifies the proofs against the header of that block, and
the cache entry reads the value cached at that block. For example, a market on
block 1,000 refuses the values at block 999 and at block 1,200, even when both
headers are registered. The block number does not count confirmations, compare
the block with a canonical tip, or verify consensus finality.

A payout market is the one exception. Its `BlockNumberMin` is a lower bound,
because the source writes a payout once, at a block that nobody knows when the
mirror opens, so every block at which the payout is set holds the same answer
(section 3.5).

Relayers must apply the source chain's finality policy **before** attesting each
header, including both endpoints of a price average. The registry rejects a
different root for the same chain and height. There is no header replacement
procedure or proof challenge window. A market close time limits when settlement
can occur; it does not make an already registered root reversible.

### 3.2 Merkle Patricia Trie proof verification

A proof is the answer of `eth_getProof` for one account and one or more storage
slots, expressed as a list of hexadecimal nodes. `p/gaze/mpt` is a pure function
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
that produce it for as long as it is held. Gaze recommends a window of at least
thirty minutes. The realm does not enforce a minimum window. It records the window
in seconds next to the average, and a client should check it before trading.

The window is measured by the pair's own clock: it runs from the last update that
the pair recorded at or before block A to the last update at or before block B.
When the pair trades rarely, that interval can differ from the time between the
two blocks. In the recorded demo run the blocks were 228 seconds apart and the
average covered 720 seconds.

### 3.4 Settlement in the resolver

`r/gaze/resolver` binds a market to a slot or to a pair of blocks and settles the
market from a verified value.

| Function | Effect |
| --- | --- |
| `CreateStorageMarket(cur, description, chainId, contractAddr, storageSlot, blockNumber, op, threshold, upper, close, dispute, canClose)` | Opens a market bound to one storage slot at one nonzero block, with the comparison |
| `ResolveFromStateOracle(cur, marketId, accountProof, storageProof)` | Verifies the slot against the header of the market's block, caches the value, and settles the market |
| `ResolveFromVerifiedSlot(cur, marketId)` | Settles from the value cached for the slot at the market's block, so the second and later markets on one slot and block need no proof |
| `CreateTwapMarket(cur, description, chainId, contractAddr, cumulativeSlot, timestampSlot, blockA, blockB, decimals, op, threshold, upper, close, dispute, canClose)` | Opens a market bound to one average over two blocks |
| `ResolveTwapFromStateOracle(cur, marketId, accountProofA, cumulativeProofA, timestampProofA, accountProofB, cumulativeProofB, timestampProofB)` | Verifies both blocks, computes and records the average, and settles the market |
| `ResolveTwapFromVerifiedAverage(cur, marketId)` | Settles from the average that is already recorded for the same contract, slots, and blocks, with no proof |
| `CreatePayoutMarket(cur, description, chainId, contractAddr, conditionId, blockNumberMin, threshold, close, dispute, canClose)` | Opens a market on the payout that a ConditionalTokens contract records for one condition, with the lowest accepted block |
| `ResolvePayoutFromStateOracle(cur, marketId, blockNumber, accountProof, numeratorProof, denominatorProof)` | Verifies the YES numerator and the denominator at one registered block at or above the minimum and settles, refusing a condition with no reported payout |

Each proof argument is one string, the hex nodes of the `eth_getProof` answer
joined by commas, so a MsgCall settles a market directly.
[docs/PROOF-MESSAGES.md](docs/PROOF-MESSAGES.md) gives the form and the sizes.

The operator is the same set that the report path uses: `EQ`, `GT`, `LT`, `GTE`,
`LTE`, and `NEQ`. A condition with a non zero upper bound also requires the value
to stay at or below it, which expresses a range. A storage market and an average
market fix their blocks when they open, and their settlement entries take no
block: the proof entry verifies against the header of the market's block, and
the cache entry reads the value or the average recorded for exactly that block.
`StorageConditionOf`, `TwapConditionOf`, and `Render` show those blocks before and
after the settlement. A payout market takes the block from its caller, at or
above its minimum, and records the block that settled it. Once a market settles,
the realm keeps the value and refuses a second settlement. The proof path needs
no report and no dispute window, because the value is a cryptographic fact about
the root. A market with a proof binding refuses `SubmitReport` and
`ResolveExpiredFalse`, so neither a relayer report nor the close time can settle
it against the proof. A storage market stays unsettled after the close until
relayers register its exact header and someone proves the slot. A later header
cannot replace a missing one. If that header never arrives, a holder can still
merge a YES and NO pair, but there is no general refund for a single side.
The report path keeps its dispute window for conditions with no slot to prove.

The average record is keyed by the chain, the contract, the two slots, and the two
blocks. Every slot is keyed by its 32 byte word, so `0xa` and its zero padded form
name the same slot. Only `ResolveTwapFromVerifiedAverage` skips the proofs. The
proof entry `ResolveTwapFromStateOracle` verifies all six proofs on every call,
even when the average is already recorded. Measured in `gno test` with the
captured Ethereum pair:

| Settlement | Gas |
| --- | ---: |
| First market on a range, from six proofs | 446,411,637 |
| Second market on the range, from six proofs again | 442,036,161 |
| Third market on the range, from the recorded average | 8,472,578 |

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

The minimum is a lower bound on purpose, unlike the exact block of a storage
market. The oracle reports at a block that nobody knows when the mirror opens, so
an exact block chosen at creation could fall before the report and leave the
mirror unable to settle. The lower bound still gives one answer: `reportPayouts`
writes the numerators and their sum once, in one transaction, and refuses a second
report, so every block at which the denominator is set holds the same payout, and
every earlier block is refused. This relies on the bound contract being
ConditionalTokens. A contract that can rewrite those slots has no such guarantee.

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

`p/gaze/mpt/proofs` holds six captures taken from public nodes with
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
workspace, so the command resolves `gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/...` and
`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/...` from this repository and resolves
`gno.land/p/nt/avl/v0` and `gno.land/p/onbloc/uint256/v0` from the local
`GNOROOT` checkout. A full run reports twenty packages as `ok` and reports
`p/gaze/mpt/proofs` as having no test files. An excerpt of one run follows.

```
ok      ./p/gaze/errors        3.39s
ok      ./p/gaze/math          0.72s
ok      ./p/gaze/mpt           0.42s
ok      ./r/gaze/pamm          1.05s
ok      ./r/gaze/resolver      2.12s
ok      ./r/gaze/stateoracle   1.15s
ok      ./p/gaze/router        8.60s
```

One package can be run with its test names and gas:

```
gno test ./r/gaze/stateoracle -v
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

### Run the vault proof locally

With the same `GNOROOT`, `gno`, `gnokey` and `gnodev` on `PATH`, and Python 3:

```sh
NODE_PORT=36657 tools/check_vault.sh
```

The runner compares the checked-in fixture to the independent generator,
replays identical histories with extra claims, and runs a longer generated
fixture in an isolated copy. It also runs the regular suite and a local
`gnodev` transaction check. It needs no live Ethereum or Polygon service.
The simulated clock cases are realm tests. The node run does not advance the
clock to make a vault eligible early. See [vault accounting](docs/DESIGN.md#vault-accounting)
for the claim-timing argument and [D6 and D7](docs/VAULT-SPEC.md) for the
assumptions behind rewards and prices.

### Replay Polymarket trades on Polygon

The [vault study](docs/VAULT-ECONOMICS.md) uses 254 complete minutes of YES
execution prices from 17,167 matched taker orders on Polygon. The inputs are
volume-weighted trades, not bid/ask quotes. Gaze liquidity, buyers, inventory,
refills and repricing delays are modeled. Gaze is independent of Polymarket.
Run the tests and reproduce the tables offline with Python 3:

```sh
python3 tools/vault_economics_test.py
python3 tools/vault_economics.py run --check
```

### 4.4 Run a local node and query the realms

```
cd /path/to/gaze
gnodev local --no-web .
```

The node loads the workspace and serves the RPC endpoint on
`http://127.0.0.1:26657`. A realm renders through `vm/qeval`, where the data
parameter is the base64 form of the expression. The command below renders the
state oracle, and it was run against a local node for this README.

```
curl -s "http://127.0.0.1:26657/abci_query?path=%22vm/qeval%22&data=Z25vLmxhbmQvci9nMXY4a3J4NjVnY21uMDMyOWFyNWFzMjd2ZWg5ZmxqcWhyZjIwamtsL2dhemUvc3RhdGVvcmFjbGUuUmVuZGVyKCIiKQ=="
```

Example output from the original ten realms on an empty node:

| Realm | Render output on an empty node |
| --- | --- |
| `r/gaze/shares` | `# Gaze share ledger` with `ids with supply: 0` |
| `r/gaze/amm` | `# Gaze AMM` with `pools: 0` |
| `r/gaze/pamm` | `# Gaze collateralized markets` with `markets: 0` |
| `r/gaze/pm` | `# Gaze parimutuel markets` with `markets: 0` |
| `r/gaze/router` | `# Gaze router` with `bootstrapped markets: 0` |
| `r/gaze/orderbook` | `# Gaze orderbook` with `markets with levels: 0` |
| `r/gaze/pmrouter` | `# Gaze limit orders` with `markets: 0` |
| `r/gaze/resolver` | `# Gaze resolver` with `markets: 0`, `relayers: 0`, and the storage and average market sections |
| `r/gaze/gaspm` | `# Gaze metric markets` with the observation statistics, `public creation: true`, and `markets: 0` |
| `r/gaze/stateoracle` | `# Gaze state oracle` with `headers: 0`, `verified slots: 0`, `averages: 0`, `relayers: 0`, `signatures required: true`, `threshold: 1`, the `owner:` that deployed it, and the header, slot, and average sections |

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
   the node to verify one live slot through `r/gaze/stateoracle.VerifyHex`, and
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
needs no network. They live in `p/gaze/mpt/proofs` and are produced with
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
`p/gaze/mpt/mpt_test.gno`, `r/gaze/stateoracle/stateoracle_test.gno`, and
`r/gaze/resolver/payout_test.gno` must be updated in the same commit. The assertions state exact numbers on purpose: a
verifier that returns a plausible value has not been tested.

## 5. Repository layout

```
p/gaze/math        checked arithmetic, mulDiv, sqrt
p/gaze/ledger      ERC6909 style multi token ledger
p/gaze/amm         constant product pool engine
p/gaze/feehook     dynamic fee policy
p/gaze/router      merge solver and quote math
p/gaze/errors      failure codes shared by every realm
p/gaze/mpt         RLP, Merkle Patricia Trie, and Ethereum proof verification
p/gaze/mpt/proofs  replay data captured from live chains
r/gaze/shares      share ledger realm
r/gaze/amm         pool registry realm
r/gaze/pamm        collateralized market realm
r/gaze/pm          parimutuel market realm
r/gaze/router      market making router realm
r/gaze/orderbook   price level orderbook realm
r/gaze/pmrouter    escrowed peer to peer order realm
r/gaze/resolver    oracle realm, including storage proof and average markets
r/gaze/stateoracle cross chain header registry and verified slot reader
r/gaze/gaspm       metric market factory realm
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
4. Vault conservation, claim timing, time-weighted budget allocation, late
   withdrawals, nonblocking finalization and order routing.
5. Bounded pool history, two-sided pricing and depth, quote and execution
   agreement, full-second timestamps beyond 2^32, direct unpaid operations
   and MsgCall arguments.
6. Resolver and metric factory behavior.
7. Regression cases for the Solidity bug fixes.
8. The price level orderbook: placement, partial and full fills, cancel and claim,
   dormant payouts, refill cycles, migration, cumulative invoices, cursor pages
   and sweeps of at most 16 levels.
9. The escrowed peer to peer layer: placement on both sides, fills, the all or
   nothing flag, exact escrow on the last fill, cancel and claim, discovery views,
   price and time priority, bounded routes, expiry pruning and the escrow guards.
10. The cross chain state oracle: RLP round trips and canonical form rejection, the
    hex prefix encoding, branch, extension, leaf, and inline node proofs, tampered
    node and root rejection, exclusion proofs, header attestation and quorum,
    storage proof settlement, and two block price averages.

The distribution of the 733 test functions is:

| Package | Test functions |
| --- | --- |
| `p/gaze/math` | 13 |
| `p/gaze/errors` | 4 |
| `p/gaze/ledger` | 10 |
| `p/gaze/amm` | 19 |
| `p/gaze/feehook` | 13 |
| `p/gaze/router` | 26 |
| `p/gaze/mpt` | 19 |
| `r/gaze/shares` | 9 |
| `r/gaze/amm` | 30 |
| `r/gaze/pamm` | 62 |
| `r/gaze/pm` | 22 |
| `r/gaze/router` | 201 |
| `r/gaze/orderbook` | 120 |
| `r/gaze/pmrouter` | 49 |
| `r/gaze/resolver` | 51 |
| `r/gaze/gaspm` | 36 |
| `r/gaze/stateoracle` | 22 |
| `r/gaze/payoutresolver` | 7 |
| `r/gaze/home` | 3 |
| `r/gaze/markets` | 17 |
| Total | 733 |

The demo package adds one test, `TestLiveStateOracle`, which runs against bytes
that were fetched from a public node minutes earlier. `r/gaze/amm` also runs one
file test, `foreign_realm_filetest.gno`, as a realm outside the deployment: it
changes every amount that the AMM hands out and checks that the stored pool does
not change.

## 7. Documentation

[Live frontend integration](docs/LIVE-FRONTEND.md) defines the explicit no-mint
trade policy, Buy + vault, coherent quotes, executed route receipts and bounded
browser views for issue #19. It also provides pinned local-node tooling,
independent balance verification and the remaining wallet/testnet acceptance
gates.

| Document | Content |
| --- | --- |
| [docs/STATE-ORACLE-SPEC.md](docs/STATE-ORACLE-SPEC.md) | Protocol specification of the header registry, the proof verifier, the average, the realm API, and the mirroring policy |
| [docs/DEMO.md](docs/DEMO.md) | How to run the live demonstration and a full recorded run with the numbers it printed |
| [docs/LIVE-NATIVE-LIFECYCLE.md](docs/LIVE-NATIVE-LIFECYCLE.md) | Verified two-account native maker, recipient, vault and settlement scenarios |
| [docs/LIVE-ACCOUNTING.md](docs/LIVE-ACCOUNTING.md) | Exact proceeds/rewards attribution, complete maker pagination, bounded history events and real elapsed-time acceptance |
| [docs/LIVE-ONYX-READINESS.md](docs/LIVE-ONYX-READINESS.md) | Read-only Onyx runtime, RPC/CORS and deployment preflight |
| [docs/WALLET-MESSAGES.md](docs/WALLET-MESSAGES.md) | Direct calls, integer arguments, atomic transactions and the remaining typed interfaces |
| [docs/MARKET-IDENTITY.md](docs/MARKET-IDENTITY.md) | Creator-derived ids, factory forwarding and authority |
| [docs/PROOF-MESSAGES.md](docs/PROOF-MESSAGES.md) | Passing ordered proof nodes as message arguments |
| [docs/DESIGN.md](docs/DESIGN.md) | Design of the protocol: primitives, invariants, pricing, fee policy, and trust boundaries |
| [docs/PORTING.md](docs/PORTING.md) | Mapping from each Solidity contract and test file to Gno, and the behaviors that the port deliberately omits |
| [docs/ORDERBOOK-INVOICES.md](docs/ORDERBOOK-INVOICES.md) | Pooled asks and bids, cumulative rounding and how to quote the next executable lot |
| [docs/VAULT-SPEC.md](docs/VAULT-SPEC.md) | Specification of the vault accounting: the product-sum method, its integer rules, and the required tests |
| [docs/STORAGE-LIFECYCLE.md](docs/STORAGE-LIFECYCLE.md) | Collected and dormant positions, retained scale history and a two-revision balance comparison |
| [docs/VAULT-ECONOMICS.md](docs/VAULT-ECONOMICS.md) | D7 replay on Polymarket trades from Polygon, with pricing, depth, refill and lag comparisons |
| [docs/CLEAN-ROOM.md](docs/CLEAN-ROOM.md) | Record of how the vault accounting was written and which sources each party saw |
| [docs/POOLED-EXECUTION.md](docs/POOLED-EXECUTION.md) | Level bounds of the orderbook sweeps and reads, the cursor and truncation contract, and the agreement of the book quotes with the sweeps |
| [docs/PMROUTER-EXECUTION.md](docs/PMROUTER-EXECUTION.md) | Escrowed orders: the price and time index, cumulative fills, routing limits, views and expiry |

## 8. Credit

The protocol design, the contract architecture, the fee model, and the test
expectations come from [z-fi/pm](https://github.com/z-fi/pm), which is released
under the MIT License (Copyright (c) 2026 zOrg) and authored by z0r0z (Ross
Campbell). The AMM core follows [ZAMM](https://github.com/zammdefi/ZAMM), which is
also released under the MIT License (Copyright (c) 2025 z0r0z). Every file that
carries derived logic names its source in its header, and the MIT notices are in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and in the `NOTICE.md` of each
package that carries derived code. Gaze
changes the execution environment, the arithmetic library, the storage layout, and
the oracle model, and it adds Gno specific safety properties. It does not change
the economic design of the markets.

The vault accounting of `r/gaze/router` follows the product-sum method of the
paper "Scalable Reward Distribution with Compounding Stakes" (Liquity, 2020) and
the `StabilityPool.sol` of Liquity v1, which is released under the MIT License.
The parameters (a product that starts at 10^36, rescaling by 10^9, and a floor of
one share per side) are our design choices; Liquity v2 also uses them. The code
was written from [docs/VAULT-SPEC.md](docs/VAULT-SPEC.md) without reference to
the Liquity v2 source, and [docs/CLEAN-ROOM.md](docs/CLEAN-ROOM.md) records the
process.

The cross chain state oracle, the Merkle Patricia Trie verifier, and the average
layer are Gaze native and have no upstream counterpart, because the source
contracts read foreign state through `staticcall`.

## Release history

This public copy preserves the development history without redistributing a
previous third-party market dataset or the results generated from it. Some
revision IDs in historical records refer to the original source repository.
The linked `d42c616` revision describes the original Onyx package trees.
The v2 deployment rewrites the nine versioned realm paths and their imports.
The current [vault replay](docs/VAULT-ECONOMICS.md) uses public Polygon events.

## 9. License

AGPL-3.0-or-later. The upstream `z-fi/pm` and `ZAMM` repositories are MIT
licensed. Their copyright and permission notices are reproduced in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and in the `NOTICE.md` of every
package that carries derived code, so each published package includes them. See
[LICENSE](LICENSE) for the full text of the AGPL.
