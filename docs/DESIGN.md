# Design

Gauge keeps two economic primitives and one market making layer.

1. A collateralized market emits one YES share and one NO share per unit of
   collateral. The pair is always redeemable for the collateral, so share supply
   is fully backed at every moment.
2. A parimutuel market pools collateral and pays the winning side pro rata. When
   one side is empty at resolution the pool refunds at par.
3. A vault and an AMM make those shares tradable before resolution, and a solver
   divides a sell order between the two venues so that the seller keeps the
   better execution.

## Realms and packages

`p/gauge/math` and `p/gauge/ledger` are pure libraries. Every other `p/` package
holds stateless logic that a realm stores and calls. `r/gauge/shares` owns the
share ledger. `r/gauge/amm` owns pools and pool inventory. `r/gauge/pamm` owns
collateral and market lifecycle. `r/gauge/pm` owns parimutuel pots.
`r/gauge/router` owns vaults, positions, and the budget. `r/gauge/orderbook`
owns the price level orderbook, its inventory, and the collateral behind its bid
pools. `r/gauge/pmrouter` owns escrowed peer to peer orders, the collateral and
the shares they hold, and the proceeds they have not paid out.
`r/gauge/resolver` and `r/gauge/gaspm` own oracle and metric state.
`r/gauge/stateoracle` owns the cross chain header registry, the verified slot
cache, and the price averages that settlement reads, and `p/gauge/mpt` is the
pure verifier that it calls.

The dependency direction is acyclic:

```
shares <- amm <- pamm <- router
                 pamm <- resolver
                 pamm <- gaspm
                 pamm <- pmrouter
pmrouter -> amm
pm -> shares
mpt <- stateoracle <- resolver
```

`pamm` calls `amm` to swap and add liquidity. `amm` never calls `pamm`, and it
learns about market state through `SyncMarket` calls that `pamm` makes when a
market closes or resolves. This is the substitute for the EVM hook callback and
it keeps the realm graph acyclic, which Gno requires.

## Invariants

The protocol maintains the following invariants. The tests assert them directly
where a single call can observe them.

1. Collateral backing. For every unresolved market, the sum of locked collateral
   never exceeds the collateral the market realm accounts for. A mint is rejected
   before any share is created if the reserve cannot cover it.
2. Share conservation. A transferred balance moves between two accounts without
   changing total supply. Only the market realms and the escrow realm may mint or
   burn.
3. Pair redemption. A merge burns equal amounts of YES and NO and returns exactly
   that amount of collateral, so a holder can always exit at par.
4. Pot conservation. In a parimutuel market the pot equals the sum of open
   positions until resolution, and the resolver fee is taken from the pot before
   the payout per share is computed.
5. Pool constant product. A swap never decreases the product of the reserves,
   because the fee is retained in the pool.
6. Vault inventory. The two deposit baskets together account for all YES and
   NO inventory. A rebalance credits the output to the baskets that supplied
   the input. Fills convert inventory to collateral for the same providers.
   Units redeem pro rata, including both sides when a basket is mixed.
7. Envelope accounting. A multicast can never spend more collateral than the
   message carried, and the unused remainder returns to the caller.
8. Proof settlement. A storage market resolves on a value that the verifier
   derived from a header root. The realm stores the block and the value that the
   proof established, so a second settlement of the same market cannot use a
   different block or a different value.
9. Orderbook backing. The collateral a market owes to its bid pools and its
   unclaimed ask proceeds never exceeds the balance of the orderbook realm, and
   the shares it holds equal the ask inventory it offers plus the shares its bid
   pools acquired and did not hand out. A message must deliver the collateral it
   spends: a user call carries it, and a deployment realm transfers it in first.

## Pricing

The AMM holds a pool of YES and NO shares. Because one of each redeems for one
unit of collateral, the probability of YES is the NO reserve share of the pool:
`P(YES) = r_no / (r_yes + r_no)`. Every price in the system is derived from that
quantity, including the vault spread, the time weighted price, and the price
impact limit.

The vault quotes the same probability with a spread of 100 to 500 basis points
that widens as the pool moves away from even odds. Time weighted prices come from
the pool accumulator for the YES token in the pool's actual token order. A
read includes the elapsed time at the last recorded reserves, even when the
pool has not traded since the previous checkpoint.

## Fee policy

The fee is the sum of a base fee and up to four components, capped by a ceiling.

1. Bootstrap: a launch fee that decays from the maximum to the minimum over a
   configured window along a linear, cubic, square root, or ease in curve.
2. Skew: a penalty that grows as the pool probability moves away from even odds,
   along a linear, quadratic, cubic, or quartic curve.
3. Asymmetric: a linear imbalance component that scales with the same deviation.
4. Volatility: a penalty that applies when recent probability samples disagree.

Inside the close window the policy switches to one of four modes: halt, a fixed
fee, the minimum fee, or the normal dynamic fee.

## Trust boundaries

The realms that may mint shares are a compile time list. A user realm may only
act on its own position, while a deployment realm may act for a position it
services, and the pool realm checks which case applies before it moves shares.
The resolver accepts reports only from registered keys, and a report cannot settle
a market until its dispute window has passed.

The cross chain state oracle has a different boundary and it is worth stating in
one place. A header enters the registry with the attestation of the relayer set,
which the owner of the registry controls and which can require a quorum. Below the
header, everything is arithmetic: the account proof, the storage proof, and the
price average are checked against the root, so the settlement of a storage market
depends on the root and on nothing else. The trust therefore sits in the header
layer alone, and that layer is the one that a light client or a zero knowledge
verifier can replace without touching a market. Section 2 of
`docs/STATE-ORACLE-SPEC.md` states the upgrade path and section 5 states the depth
policy for a mirrored real money market.

## Reading the code

Start with `r/gauge/pamm` for the market lifecycle, then read `r/gauge/amm` for
the pool, then `r/gauge/router` for the market making layer. `docs/PORTING.md`
records how each piece maps to the Solidity original and which behaviors changed.
