# Design

Gaze keeps two economic primitives and one market making layer.

1. A collateralized market emits one YES share and one NO share per unit of
   collateral. The pair is always redeemable for the collateral, so share supply
   is fully backed at every moment.
2. A parimutuel market pools collateral and pays the winning side pro rata. When
   one side is empty at resolution the pool refunds at par.
3. Buyers can receive shares from the vault, the AMM or a mint. To turn one
   outcome into collateral, the AMM sell route swaps part of the seller's
   inventory and merges only pairs the seller supplied.

## Realms and packages

`p/gaze/math` and `p/gaze/ledger` are pure libraries. Every other `p/` package
holds stateless logic that a realm stores and calls. `r/gaze/shares` owns the
share ledger. `r/gaze/amm` owns pools and pool inventory. `r/gaze/pamm` owns
collateral and market lifecycle. `r/gaze/pm` owns parimutuel pots.
`r/gaze/router` owns vaults, positions, and the budget. `r/gaze/orderbook`
owns the price level orderbook, its inventory, and the collateral behind its bid
pools. `r/gaze/pmrouter` owns escrowed peer to peer orders, the collateral and
the shares they hold, and the proceeds they have not paid out.
`r/gaze/resolver` and `r/gaze/gaspm` own oracle and metric state.
`r/gaze/stateoracle` owns the cross chain header registry, the verified slot
cache, and the price averages that settlement reads, and `p/gaze/mpt` is the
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
it keeps the realm graph acyclic, which Gno requires. Only `pamm` and `amm` may
call `OpenMarket` and `SyncMarket`, so only the market realm opens the market of
a pool, and no other caller can halt a pool or reopen a resolved one.

## Invariants

The protocol maintains the following invariants. The tests assert them directly
where a single call can observe them.

1. Collateral backing. The reserve the market realm accounts for covers
   everything it owes: the collateral that unresolved markets lock and the
   winnings that resolved markets still owe the holders who have not claimed. A
   mint is rejected before any share is created if the reserve cannot cover it
   on top of what is owed. The reserve grows only with paid coins, in the call
   that spends them: a mint paid by a direct user call that sends exactly the
   collateral raises the reserve by that amount, and a listed deployment realm
   transfers the coins and calls `Credit` just before its mint. No collateral
   waits in the reserve between calls, so `FreeReserve`, the reserve minus
   everything owed, is zero after every message. There is no separate
   `Deposit`, whose unspent deposits anyone could split and merge out.
2. Share conservation. A transferred balance moves between two accounts without
   changing total supply. Only the realm that issued an id mints or burns it. pm,
   pamm, and the AMM derive their ids under their own package paths, and the
   share ledger records the first realm that minted each id and refuses a mint or
   burn of it by any other realm, so no realm creates or destroys the shares
   that another realm pays out.
3. Pair redemption. A merge burns equal amounts of YES and NO and returns exactly
   that amount of collateral, so a holder can always exit at par.
4. Pot conservation. In a parimutuel market the pot equals the sum of open
   positions until resolution, and the resolver fee is taken from the pot before
   the payout per share is computed. After resolution the pot is what the market
   still owes. A buy must be paid by a direct user call that sends exactly the
   amount, and the realm balance must cover every pot, resolved or not, plus the
   buy.
5. Pool constant product. A swap never decreases the product of the reserves,
   because the fee is retained in the pool.
6. Vault inventory. Providers retain their outcome tokens until sale or
   withdrawal. Compounded deposits sum to at most the tracked owned inventory.
   Treasury redemption is limited to whole, ownerless winning shares. A
   finalized vault may still owe tokens, sale proceeds and budget rewards.
   None of those obligations belongs to another market.
7. Transaction composition. A wallet puts paid and unpaid `MsgCall` messages
   into one transaction. The calling account supplies the shares or position
   for each operation. Each paid message carries its own send. A failure
   rolls back all the messages and the coins they sent. There is no router
   batch entry point.
8. Proof settlement. A storage market resolves on a value that the verifier
   derived from a header root. The market names one block when it opens, and
   both of its settlement entries, from a proof or from the slot cache, read
   that block and no other, so the binding, the view and the settled value
   always name the same height. A payout market instead accepts any block at or
   above its minimum, because the source writes a payout once and every block
   at which the payout is set holds the same answer. The realm stores the value
   that settled a market and refuses a second settlement.
9. Orderbook backing. The collateral a market owes to its bid pools and its
   unclaimed ask proceeds never exceeds the balance of the orderbook realm, and
   the shares it holds equal the ask inventory it offers plus the shares its bid
   pools acquired and did not hand out. A message must deliver the collateral it
   spends: a direct user call carries exactly that amount, and a deployment
   realm transfers it in first. `SweepAsks` takes exactly its ceiling and refunds
   the unused part. A `MsgRun` script cannot pay, and the router applies the
   same rule.
10. Payment. Every realm that spends collateral for its caller, or credits a
    balance the caller can later withdraw, first checks that the coins reached it
    in this call: a direct user call (`IsUserCall` and `runtime.AssertOriginCall`)
    whose send carries exactly the amount spent, in ugnot only, or a listed
    deployment realm that transferred them in. An entry point that takes a
    spending ceiling requires exactly the ceiling and refunds the unused part
    before it returns, so no excess stays in the realm. This covers the router,
    the orderbook, pmrouter, the five pamm entry points that mint (`Split`,
    `BuyYes`, `BuyNo`, `SplitAndAddLiquidity` and `CreateMarketAndSeed`), pm
    buys, and the seeding constructors of the resolver and gaspm. README
    section 2.5 lists each entry point, its payers, and the send it requires.
11. MsgCall arguments. Individual trading, deposit and withdrawal operations
    take `int64` amounts and limits. Metrics, reports, thresholds and allowances
    take decimal strings. Each operation converts amounts at its boundary and
    aborts with a `VALIDATION` error on a
    negative amount or a malformed decimal, so the accounting stays in
    `uint256.Uint`. A user pays with one MsgCall whose send equals the amount:

    ```
    gnokey maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func Buy \
      -args <marketId> -args true -args 250000 -args 440000 -args <address> \
      -send 250000ugnot -gas-fee 1000000ugnot -gas-wanted 100000000 \
      -broadcast -chainid dev -remote 127.0.0.1:26657 <key>
    ```

    See the [wallet guide](WALLET-MESSAGES.md) for the remaining typed calls.
    `tools/node_rollback_check.sh` calls one paid entry point of every realm
    this way on a real node (docs/DEMO.md).
12. Pool clock and lifecycle. Every state change of a pool reads the block time
    and height inside `r/gaze/amm` and takes neither from its caller, so only
    chain time feeds the YES accumulator, the probability recorded at the first
    update of each block, the volatility history, and the close halt. The pool
    keeps full 64-bit seconds. Only `pamm` and `amm` may open the market of a
    pool, change its close or resolution, or change its fee policy. The pool
    views return copies, so no caller can change a pool through a value it
    received.
13. Bounded fee tiers. A market keeps at most `MaxFeeTiers`, eight, fee tiers,
    and only the deployment realms and `pamm`'s `CreateMarketAndSeed` add one,
    each a non empty id without a comma. A user call of `pamm` uses only a tier
    the market has, or the default tier 30 while it has none, so nobody can fill
    the tiers of another creator's market. `Resolve`, `CloseMarket`, and a fee
    policy change update the pool of every tier in one message, so their gas
    stays bounded and every market can settle.

## Vault accounting

The vault of a market has a YES side and a NO side. A side is a pool of one
token. Providers deposit shares of that token, and the vault sells them to
buyers. The method is the product-sum method of "Scalable Reward Distribution
with Compounding Stakes" (Liquity, 2020), also used by Liquity v1 (MIT), and
`docs/VAULT-SPEC.md` gives the exact integer rules.

### Who can take what

A vault sale changes only one inventory. For a sale of Q out of D shares,
every depositor keeps the fraction `(D-Q)/D` of their previous stake. A running
product P records those fractions. A per-scale sum S records the collateral
per unit of initial stake. The snapshot lets one account settle in a bounded
number of scale reads. Stake units are 10^-36 of a share, and withdrawals are
in whole shares. U tracks the fractions left behind by completed withdrawals.
It shrinks with sales and becomes `D * 10^36` on an empty side.

A claim pays pending earnings plus the increase since the last claim. It never
replaces the stake or its snapshots. At a stake change the same unpaid amount
moves to pending, and the new snapshot starts with nothing claimed. These
payments telescope: inserting a claim between two changes to a particular
position cannot change its final sale proceeds. Quoting and claiming do not
trigger a trade in another account's inventory.

### Budget: time supplied rather than a closing balance

`FundBudget` deposits collateral for providers while the market trades. It
cannot fund a seller's exit. The reward math has a separate time index T,
measured in product times seconds. Before the deposited supply or its product
changes, the side accrues `P * dt` to T and `owned * dt` to its total exposure
L. The stake's score follows the same scale adjustment as S, with T in place
of the sale index. A stake change preserves the score already earned, even
when the last whole share leaves. Each change touches a bounded amount of
state rather than all accounts.

For example, if two providers each supply 100 shares of the same side, one
for 90 seconds and the other for 10, they earn 9,000 and 1,000 share-seconds.
With no sales and no other side participating, a 30,000 ugnot pot pays them
27,000 and 3,000 ugnot, respectively. It makes no difference which asks for
payment first. Adding shares at the close cannot earn the preceding seconds.

At the actual close the two sides split the funded budget using each side's
average owned inventory times the market's lifetime average probability for
that side. An unseeded market uses equal probability weights rather than
extrapolating the first available price back to bootstrap. A side needs an
average owned inventory of at least 10^-18 share. With one qualifying side it
receives the full budget. With none the budget is unallocated. Each entitled
provider's award is the floor of its share of that side's pot. The sum cannot
exceed the pot because scores are nonnegative, sum to at most L and share the
same frozen denominator. The market cannot collect new funding after close.

### Finalization and late exits

`SettleRebalanceBudget` keeps its two return values. The first reports newly
allocated budget; the second is always zero. Settlement never transfers inventory
between sides. The public rebalance entry point is gone. If an account acts first after
close, the router accounts for the trading interval up to close before changing
its inventory. The withdrawal and claim cooldown is selected when the deposit
lands. A later early close cannot lengthen that cooldown.

After resolution, `FinalizeMarket` can mark the market final even if no
provider has exited. A sweep of q ownerless winning shares reduces D by q and
U by `q * 10^36`, leaving `D * 10^36 - U` identical. The other side's shares
are not redeemed as winning shares. A sweep cannot move accrued provider
rewards or unpaid sale proceeds to the treasury. A repeat call can sweep new
dust as it becomes available. `IsFinalized` is the terminal status, not a
statement that every provider has claimed.

The router checks the canonical address of a deposit receiver, and a third
party cannot top up someone else's position. A holder can still collect a
historical reward after leaving. A dormant owner can leave a liability on the
books, but does not hold up other owners or the market's finalization.

## Pricing

The AMM holds a pool of YES and NO shares. Because one of each redeems for one
unit of collateral, the probability of YES is the NO reserve share of the pool:
`P(YES) = r_no / (r_yes + r_no)`. The pool uses this probability for the
impact limit, and the vault uses it for its price history and
the lifetime incentive weights.

The vault applies half of a spread of 100 to 500 basis points that widens
away from even odds. Time averages come from the cumulative YES probability,
including idle time at the last nonzero reserves.

Only chain time feeds the accumulator. Each update of a pool adds the YES
probability since the previous update, with 10^18 precision, times the block
seconds in between and records the block time as the last update. A swap, a
deposit, and a withdrawal read that time inside `r/gaze/amm`, so a caller
cannot date a trade to move the time weighted price, and a second update in the
same block adds nothing. `amm.CumulativeAt` reads the block time as well. The
pool keeps full 64-bit seconds. ZAMM keeps them modulo 2^32, as Uniswap V2
does, and once the clock passes 2^32 seconds, in 2106, a wrapped last update
compared with the unwrapped close broke the accumulator at the close.

The probability lies between 0 and 1, so a price that holds for d seconds of a
window of L seconds moves the window's average by at most d / L, however far it
moves the pool, before basis-point rounding. For example, 1,795 seconds at
50% and five seconds at 100% average 50.138888…%, or 5,013 bps after flooring.
An average of reserve ratios does not have that property.

### How to read a position

`ExposureOf` returns the lifetime owned share-time of both sides. `ScoreOf`
returns the holder's share-time, including periods before a withdrawal. Both
are measured in 10^-36 share-seconds. These views include elapsed time to the
earlier of now and close, without writing state.

`IncentiveState` reports the **stored** allocation. It remains unfrozen until
settlement, an exit, a claim, redemption or finalization processes the close.
In contrast, `RewardOf` previews the earned reward as soon as trading stops,
even before a transaction freezes it. `PositionOf` and `GetUserFullPosition`
include it once, so do not add the reward again. A cooldown can delay payment
without changing that amount. `IsFinalized` can be true while a holder still
has a recorded deposit.

### When the router removes a position

`HasUnrealizedReward(marketId, user)` is false while trading. After the close
it reports whether either stake still needs to account for its incentive,
even if its share of the budget rounds to zero and the budget has not yet
been frozen. Check it for the provider's known markets. `GetUserActivePositions`
reports economic balances and can omit a zero-paying claim. Neither view
changes the cooldown, realizes a reward or writes the budget.

Only a successful withdrawal or claim by the owner can remove a position.
Both stakes must have no deposit (even a fraction), no pending collateral
and no participation left to realize. In particular, a pre-close exit may
still earn a later budget payment. Age and finalization never authorize
removal. The router emits `VaultPositionClosed` with both final scores and
then treats the position as absent. `ScoreOf` reads zero from then on.
Side totals are unchanged. There is no second score map or provider scan.

The [storage measurement](STORAGE-LIFECYCLE.md) compares the same histories
with and without removal. It counts entries and occupied slots, not bytes,
storage fees or the cost of a migration.

### The vault's price

There are three different questions behind a price query:

| Question | Observation |
| --- | --- |
| What was the average probability recently? | `TwapPriceBps`, two cumulative readings, zero if no window qualifies |
| What is the minimum rate for a vault sale now? | The recent high for the side sold plus half the spread, capped at par |
| How is the incentive split between sides? | The cumulative probability over the trading lifetime, weighted by average owned inventory |

For a sale the pool retains extrema for 12 complete 150-second intervals and
the current interval. The first interval may extend the lookback by less than
150 seconds. Retaining the pre-change and post-change state in an interval
means an update in the current block is reflected immediately. Extrema do
not require a caller to take a checkpoint. No update is needed just because
the clock advanced: the current reserves also apply while the pool is idle.

A YES offer uses the highest YES probability, rounded up to basis points.
A NO offer uses 10,000 minus the lowest YES probability, rounded down before
taking the complement. In either case the minimum whole-unit invoice for q
shares at b basis points is `ceil(q * b / 10000)`. The quantity must be
within the amount affordable, so the invoice cannot exceed the buyer's budget.
Quotes and purchases use the same rule with the same pool state. An actual
trade may see different state. Buyers still supply a minimum output.

The vault also requires 1,800 seconds of two-sided history. The least balance
of either reserve over that history must cover all `D - 1` shares offered on
the side being sold. A reduction in liquidity is reflected immediately. The
router can continue through the AMM or the mint path if the vault cannot fill.
A small sell with no viable route is not funded by the LP incentive pot.

### Known limits

- The high over a window is a conservative offer, not an external fair value.
  A brief high can raise the cost of buying from the vault for the rest of
  the window. Neither quotes nor fills guarantee an outcome outside this pool.
- Sustained depth is a condition on a single inventory offering. It does not
  lock the seed LP or bound total turnover when providers replenish shares.
  A market with no continuous price history may have no vault sales.
- Incentives pay for capital over time, including time before a budget top-up.
  This is not an equal reward per wallet. An unusually large short-lived deposit
  still earns in proportion to the time and size it actually supplied.
- Rounding and incomplete claims can leave a residual balance. An address that
  no longer has a signer keeps its entitlement; no timeout transfers that right.
  Storage for positions, prior scales and unpaid entitlements can remain after
  finalization. The fixed bounds on per-call work do not cap lifetime storage.

### Pricing and turnover in the replay

The [historical replay](VAULT-ECONOMICS.md) uses two one-hour samples of
Polymarket YES trades on Polygon. The latest completed minute's volume-weighted
price serves as a mark. With a five-minute delay, 10.1 percent of router-first
D7 vault fills in the volatile hour fell below the mark. A trailing high cannot
reflect an external price the pool has not seen.

With five-minute refills, thin liquidity and the stress order flow, peak
30-minute sales on one side reached 4.73 times the depth. An experimental
rolling cap kept this ratio at or below one but lowered the vault's share
of requested collateral from 98.5 to 49.4 percent in the volatile hour.
The model does not establish actual Gaze demand or change the whole-offer rule.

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
The resolver accepts reports only from the keys that its owner registered, and a
report cannot settle a market until its dispute window has passed. A market takes
its condition in the call that opens it, and no caller can attach a condition to
a market afterwards. A market without a report settles NO only after its expiry
grace has passed since its close. The grace is the dispute window, and at least
one hour. From that second the resolver refuses a first report, so a report and
the expiry never compete for one market. The resolver and the state oracle store
a key as its 32 bytes in 64 lower case hex digits, whatever spelling the owner
used, and refuse a string that is not 32 bytes of hex.

Every realm that mints into the share ledger derives its ids in its own domain.
`ledger.DeriveId` hashes the package path of the realm, a tag, and the fields of
the id, each written with its length, so a list of fields has one encoding and
the ids of two realms can only meet through a keccak256 collision. The Solidity
helpers pack the fields back to back, and in one ledger that let a pm market take
the ids of a pamm market. The ledger also records the first realm that mints an
id as its issuer: only the issuer mints or burns that id, and only the issuer or
a custodian (the AMM, the router, the orderbook, and pmrouter, which hold shares
that pamm issued) moves it. The derivation keeps the realms apart, and the
issuer record still stops one realm from creating or destroying another realm's
shares if two derivations ever overlap.

Six realms have an administrator, and each realm records it once, in `init`, as
the account that deployed the package. `init` runs in the deployment
transaction, so `unsafe.OriginCaller()` names the deployer there. That is the only
place where a realm reads the origin caller, and no later caller can claim a
role. The resolver and the state oracle each have an owner that manages the
relayers and the signature requirement, and the state oracle owner also sets the
quorum. The metric factory has an owner that adds and removes reporters and sets
the rewards and the creation rule. The collateralized market realm has a fee administrator
that sets the fee policies. The router has a treasury that receives the value no
liquidity provider owns. The escrowed order layer has an administrator that
registers a market and its fee tier. A role moves only when its holder hands it
over, with `TransferOwnership` for the three owners, `SetFeeAdmin`,
`SetTreasury`, or `SetAdmin`, and the former holder then loses it. README section
2.5 lists the functions that each role controls. A MsgCall passes an address
argument as a string that nothing checks, so every handover, every registration
of a relayer or a reporter, and the resolver of a market in the two market
realms require a canonical address (`errors.RequireAddress`): valid bech32 in
lower case with the bech32 checksum, which is how the chain writes the address
of a call. `address.IsValid` alone also accepts the upper case spelling of an
address and a bech32m checksum, and a role stored in either could never act.
The same rule covers wallet destinations for shares, orders, proceeds,
refunds and liquidity. The AMM and pamm rely on the caller checks in the
deployment realms for forwarded recipients. A user calling a venue directly
must supply a canonical address where the venue requires a recipient. The
router also checks every account credited with a vault deposit, including
when it is not the payer.

An exported function must not hand another realm a pointer into the storage of
its realm. A caller in another realm cannot assign to a field of a stored record,
but it can run a method of a `p/` package type on a pointer it receives, such as
`SetUint64` of `uint256.Uint`, and the write persists in the storage of the realm
that returned the pointer. A view therefore returns a copy: it copies the record,
clones every `uint256.Uint`, and copies slices. The entry points of a realm change
their records through unexported accessors such as `getMarket`.

The cross chain state oracle has a different boundary and it is worth stating in
one place. A header enters the registry with the attestation of the relayer set,
which the owner of the registry controls and which can require a quorum of
distinct keys, compared as their bytes. Below the header, everything is
arithmetic: the account proof, the storage proof, and the price average are
checked against the root, so the settlement of a storage market depends on the
root and on nothing else. The trust therefore sits in the header layer alone, and
that layer is the one that a light client or a zero knowledge verifier can
replace without touching a market. Section 2 of `docs/STATE-ORACLE-SPEC.md`
states the upgrade path and section 5 states the depth policy for a mirrored
real money market.

## Reading the code

Start with `r/gaze/pamm` for the market lifecycle, then read `r/gaze/amm` for
the pool, then `r/gaze/router` for the market making layer. `docs/PORTING.md`
records how each piece maps to the Solidity original and which behaviors changed.
