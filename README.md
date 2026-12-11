# Gauge

Gauge is a prediction market protocol written for Gno.land and derived from the
z-fi/pm contracts by z0r0z (Ross Campbell). The repository ports the nine
Solidity contracts, the ZAMM constant product AMM that they depend on, and a Gno
test suite that exercises the same behavior the Foundry suite covers. The few
behaviors that the port deliberately does not reproduce, such as ERC20 collateral,
are listed with their reasons in `docs/PORTING.md`.

Beyond the port, the repository adds one Gauge native layer: a cross chain state
oracle. A relayer commits the state root of a foreign block once, and any caller
can then prove a single storage slot of that block with a Merkle Patricia Trie
proof that the realm checks itself. Markets settle from those proofs, including
markets on a two block price average. The protocol is specified in
`docs/STATE-ORACLE-SPEC.md` and demonstrated live in `docs/DEMO.md`.

The project was built for the Gnome Tavern Hackathon. The repository is licensed
under AGPL-3.0-or-later.

## Credit

The protocol design, the contract architecture, the fee model, and the test
expectations come from [z-fi/pm](https://github.com/z-fi/pm), which is released
under the MIT License and authored by z0r0z (Ross Campbell). The AMM core follows
[ZAMM](https://github.com/zammdefi/ZAMM). Every file that carries derived logic
states this in its header. Gauge changes the execution environment, the
arithmetic library, the storage layout, and the oracle model, and it adds Gno
specific safety properties. It does not change the economic design of the
markets.

## What the port contains

The Solidity sources map onto Gno realms and packages as follows.

| Solidity contract | Gno location | Responsibility |
| --- | --- | --- |
| `PAMM.sol` | `r/gauge/pamm` | Collateral custody, split, merge, claim, market lifecycle, buy and sell helpers |
| `PM.sol` | `r/gauge/pm` | Parimutuel markets with a single pot and a resolver fee |
| `ZAMM` core | `r/gauge/amm` and `p/gauge/amm` | Singleton pools, LP tokens, swaps, and time weighted prices |
| `PMFeeHook.sol` | `p/gauge/feehook` | Bootstrap decay, skew, asymmetric fee, price impact limit, volatility fee, close window modes |
| `PMHookRouter.sol` | `r/gauge/router` | Vault market making, order routing, merge solver, multicast |
| `PMRouter.sol` escrowed orders | `r/gauge/pmrouter` | Peer to peer limit orders with escrow, proportional fills, cancel, and claims |
| `PMRouter.sol` order views | `r/gauge/pmrouter` | Order lookup, depth by price level, and the discovery views |
| `PMHookQuoter.sol` | `p/gauge/router` and `r/gauge/router` | Pure quote and split math, and the quotes and portfolio views that need vault state |
| `MasterRouter.sol` | `r/gauge/router` | Typed multicast with cumulative collateral accounting and refund |
| `MasterRouter.sol` pooled orderbook | `r/gauge/orderbook` | Ask and bid pools at fixed price levels, accumulator accounting, and the orderbook views |
| `Resolver.sol` | `r/gauge/resolver` | Conditional markets with signed reports and a dispute window |
| Gauge extension | `p/gauge/mpt` | RLP, Merkle Patricia Trie, and Ethereum account and storage proofs |
| Gauge extension | `r/gauge/stateoracle` | Header registry, verified slots, and two block price averages |
| Gauge extension | `r/gauge/resolver` | Storage proof markets and price average markets |
| `GasPM.sol` | `r/gauge/gaspm` | Metric markets with window statistics, rewards, and ownership |
| `GasPM` metrics | `r/gauge/gaspm` | Reporter fed series that replaces the EVM base fee |
| ERC6909 shares | `r/gauge/shares` and `p/gauge/ledger` | Share ledger, operators, allowances, per id supply |

`p/gauge/math` provides checked 256 bit arithmetic, `mulDiv`, and integer square
roots on top of `gno.land/p/onbloc/uint256/v0`. `p/gauge/errors` fixes the
failure vocabulary: every abort carries a code, and `CodeOf` extracts it.
`p/gauge/mpt` verifies Ethereum Merkle Patricia Trie proofs, and
`p/gauge/mpt/proofs` holds replay data that was captured from live chains so that
the verifier is tested against bytes a real chain produced.

## Design decisions for Gno

Gno differs from the EVM in ways that change the shape of a port. The full
reasoning is in `docs/PORTING.md`, and the summary follows.

1. State lives in AVL trees. Gno realms must not keep unbounded native maps, so
   every growable collection is an `avl.Tree` keyed by a string. Market ids and
   pool ids are keccak256 hashes encoded as hex, which preserves the identity
   scheme of the Solidity contracts while giving `O(log n)` storage reads.
2. Arithmetic is explicit. Gno integers are 64 bit and wrap on overflow, so all
   amounts are `uint256.Uint` values and every operation that Solidity checks is
   checked here. The seven overflow guards of the merge solver return zero
   instead of reverting.
3. Collateral is a native denom with an internal reserve ledger. A realm cannot
   call `transferFrom` on an ERC20 contract, so collateral is `ugnot` (or any
   realm issued denom) and the market realm tracks a reserve that must cover
   every outstanding obligation before shares are minted.
4. The AMM hook becomes a policy object. The EVM hook contract is replaced by
   the fee policy in `p/gauge/feehook`, which the pool realm evaluates. The
   market realm pushes close and resolution state into the pool registry, so no
   realm callback is needed and no cycle appears between realms.
5. Transient storage becomes call local state. EIP-1153 caches in the hook are
   not needed because the policy runs inside the pool call with its own values.
   The reentrancy guard of the Solidity routers is unnecessary in Gno, because
   a realm call cannot reenter itself in the middle of a message.
6. The oracle reads reports and proofs instead of foreign state. `Resolver.sol`
   performs `staticcall` against arbitrary contracts. A Gno realm cannot do that,
   so a market either evaluates a value that a registered relayer signs with
   ed25519 after a dispute window, or binds to a storage slot of a foreign chain
   and settles from a Merkle Patricia Trie proof that `p/gauge/mpt` checks against
   a header in `r/gauge/stateoracle`. The proof path needs no relayer at
   settlement time and no dispute window.
7. The base fee series is reported. `GasPM.sol` reads `block.basefee`, which Gno
   does not expose. The factory keeps the same statistics (current value,
   average, maximum, minimum, spread, windowed average since creation) over a
   reporter fed ring buffer of 32 observations.

## Repository layout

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
r/gauge/orderbook   price level orderbook realm
r/gauge/amm         pool registry realm
r/gauge/pamm        collateralized market realm
r/gauge/pm          parimutuel market realm
r/gauge/router      market making router realm
r/gauge/pmrouter    escrowed peer to peer order realm
r/gauge/resolver    oracle realm, including storage proof and average markets
r/gauge/stateoracle cross chain header registry and verified slot reader
r/gauge/gaspm       metric market factory realm
docs                design and porting notes
```

## Building and testing

Gauge is a Gno workspace. Local testing requires the `gno` tool and a checkout of
`gnolang/gno` for the standard library and the packages that Gauge imports.

```
export GNOROOT=/path/to/gnolang/gno
gno test ./...
```

Every package has its own `gnomod.toml`, and `gnowork.toml` at the root marks the
workspace, so `gno test ./...` resolves `gno.land/p/gauge/...` and
`gno.land/r/gauge/...` from this repository and resolves
`gno.land/p/nt/avl/v0` and `gno.land/p/onbloc/uint256/v0` from the chain or from
the local `GNOROOT` checkout.

To explore the realms locally, build `gnodev` from the same checkout and run it
from the repository root:

```
cd contribs/gnodev && go build -o gnodev .
cd /path/to/gauge && gnodev local .
```

The realms render their state at `/r/gauge/shares`, `/r/gauge/amm`,
`/r/gauge/pamm`, `/r/gauge/pm`, `/r/gauge/router`, `/r/gauge/orderbook`,
`/r/gauge/pmrouter`, `/r/gauge/resolver`, `/r/gauge/gaspm`, and
`/r/gauge/stateoracle`. All ten realms were deployed into a local `gnodev` node and
rendered through the RPC endpoint as part of the verification of this repository.

## Test coverage

The test suite is organized by the nine areas of the Foundry suite.

1. Core `PAMM` and `PM` lifecycle, fees, refund mode, and early close
2. `PMFeeHook` dynamic fee curves, skew protection, price impact limits, close
   window modes, and volatility
3. The merge solver property suite, including all seven overflow guards
4. Router vault accounting, order routing, and merge paths
5. Time weighted prices and multicast refund accounting
6. Resolver and metric factory behavior
7. Regression cases for the Solidity bug fixes
8. The price level orderbook: ask and bid placement, partial and full fills,
   cancel and claim accounting, proportional rewards, depleted levels, position
   migration, the orderbook views, and the multi level sweeps that the router
   runs before it reaches the vault and the AMM
9. The escrowed peer to peer layer: order placement on both sides, partial and
   full fills, the all or nothing flag, exact escrow on the last fill, cancel and
   claim, the discovery views, the entry that fills the book before it swaps, and
   the guards of the collateral escrow
10. The cross chain state oracle: RLP round trips and canonical form rejection,
    the hex prefix path encoding, branch, extension, leaf, and inline node proofs,
    tampered node and root rejection, exclusion proofs, header attestation and
    quorum, storage proof settlement, and two block price averages. The suite
    replays proofs captured from Ethereum and Polygon at named blocks.

The test suite holds 316 test functions across seventeen packages. See
`docs/PORTING.md` for the mapping from each Foundry file to the Gno test
that covers it, and for the list of behaviors that the port deliberately does
not reproduce.

## Live demonstration

`docs/DEMO.md` walks through the demo that fetches a fresh proof from a public
node and runs the settlement path against it:

```
export GNOROOT=/path/to/gnolang/gno
tools/demo_state_oracle.sh
```

The script fetches an Ethereum pair capture across two blocks and a Polygon pool
capture, writes them into a throwaway package under `live/`, runs the
attestation, verification, average, and settlement path with `gno test`, and then
asks a running `gnodev` node for the realm views and for one verification through
`vm/qeval`.

## License

AGPL-3.0-or-later. The upstream `z-fi/pm` repository is MIT licensed, and its
notice is preserved in the credit section above and in the header of every file
that carries derived logic.
