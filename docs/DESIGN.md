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
6. Vault inventory. Each vault side holds only its own token, and its total D
   equals the router's balance of that token for the market until the market's
   vault is cleared. `FinalizeMarket` (and `RedeemVaultWinningShares`) claims the
   winning shares to the treasury and sets D and U to zero on both sides, while the
   losing shares, now worthless, stay in the router. The compounded
   deposits of a side add up to at most D, and the collateral that providers can
   claim (pending plus earned) never exceeds what the router holds for them.
   Every division rounds down, so what is left over belongs to nobody: shares
   stay in D and collateral stays in the side until `FinalizeMarket` sends both
   to the treasury. The section on vault accounting below explains the rules.
7. Unpaid multicast. `Multicall` takes no payment. Its `[]Op` argument cannot be
   passed by a MsgCall, and a `MsgRun` script's coins never leave its caller, so
   it accepts only operations that spend no collateral. The paid kinds of the
   source (`buy`, `split`, `bid`, `fillAsk`) abort as unknown operations. Paid
   operations compose as several MsgCalls in one transaction, which is atomic:
   a failing message reverts every message and the coins they sent.
8. Proof settlement. A storage market resolves on a value that the verifier
   derived from a header root. The realm stores the block and the value that the
   proof established, so a second settlement of the same market cannot use a
   different block or a different value.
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
11. MsgCall arguments. A paid entry point takes only arguments a MsgCall can
    pass: amounts, minimum outputs, limits and ceilings are `int64`, and market
    thresholds and bounds are decimal strings. It converts them to
    `uint256.Uint` at its boundary and aborts with a `VALIDATION` error on a
    negative amount or a malformed decimal, so the accounting stays in
    `uint256.Uint`. A user pays with one MsgCall whose send equals the amount:

    ```
    gnokey maketx call -pkgpath gno.land/r/gauge/router -func Buy \
      -args <marketId> -args true -args 250000 -args 440000 -args <address> \
      -send 250000ugnot -gas-fee 1000000ugnot -gas-wanted 100000000 \
      -broadcast -chainid dev -remote 127.0.0.1:26657 <key>
    ```

    `tools/node_rollback_check.sh` calls one paid entry point of every realm
    this way on a real node (docs/DEMO.md).
12. Pool clock and lifecycle. Every state change of a pool reads the block time
    and height inside `r/gauge/amm` and takes neither from its caller, so only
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

How value moves on one side:

1. A deposit adds q shares to the side total D and q * 10^36 to the provider's
   deposit d, which is kept in fine units of 10^-36 share. It records two
   snapshots: the running product P and the running sum S.
2. A sale takes Q shares and brings E collateral. Three things sell vault
   shares: a buyer filled from the vault, a seller whose order is merged against
   the opposite side with budget collateral, and a rebalance that merges pairs
   held by both sides. Every deposit on the side shrinks by the factor
   (D - Q) / D and earns E * d / D. The router records this once per sale: S
   grows by P * E / D and P is multiplied by (D - Q) / D.
3. A gain without a sale (the settled budget) only grows S, by
   P * E * 10^36 / owned, where owned = D * 10^36 - U is the inventory that
   deposits own (see below). All of E goes to the deposits, up to rounding. A
   side takes such a gain only when it has a deposit and owned is at least
   10^18 fine units (10^-18 share).
4. A provider's current deposit is d * P / P_t and its earned collateral is
   d * (S - S_t) / (P_t * 10^36), where P_t and S_t are its snapshots. A
   deposit or a withdrawal first settles: it moves the earned collateral not yet
   claimed to the provider's pending collateral, sets d to the current deposit
   in fine units, takes fresh snapshots and resets the claimed amount to zero.
   Settling loses less than one fine unit, so it never cuts a deposit to whole
   shares.
5. A withdrawal pays whole shares. One that pays every whole share removes the
   deposit, and its leftover fraction of a share becomes ownerless inventory.
6. A claim does not settle. It pays the pending collateral plus the earned
   collateral not yet claimed, and records the earned amount as claimed. The
   deposit, its snapshots and the side stay as they are, and a claim never
   removes a deposit.

Each side keeps U, its ownerless inventory in fine units: the fractions that
removed deposits left behind, rounded down at every sale with the side, and
the whole of D when the side empties. U is a lower bound of the inventory that
truly has no owner, so owned is at least the sum of the deposits and a budget
gain never pays out more than it brought. owned can exceed the deposits'
value: each settle and each sale rounds down by less than one fine unit, and
each sale rounds P down by at most 10^-27 of every deposit. With n settles and
sales and s sales since the side last reset, a budget gain therefore leaves
less than n * 10^-18 + s * 10^-27 of it unallocated, for the treasury, because
a side takes part only with owned of at least 10^-18 share. Because a claim changes nothing but
the collateral already earned, claim timing does not matter: a claim at any
moment leaves every provider's lifetime payout (shares plus collateral) and the
treasury's sweep exactly as they would have been.

Small numbers stay safe in three ways.

- P starts at 10^36. When a sale would push it below 10^27, P is multiplied by
  10^9 and a scale counter goes up. S keeps one entry per scale, so it gains one
  entry per rescale until the side resets. A deposit reads its earnings from
  its snapshot scale and the next eight scales, and a deposit more than eight
  scales old reads zero shares, because by then it holds less than one.
- While a side has a deposit, a sale never takes its last share, so D and P
  stay above zero. A withdrawal is never limited by this floor.
- When the last deposit of a side leaves, P, the scale, and S restart. Rounding
  dust stays in D, owned by nobody, and U becomes all of it.

At settlement the vault first merges the pairs both sides have for sale, then
splits the budget between the sides that have a deposit and own at least
10^-18 share. The part of a side that does not take part goes to the other
side, or stays for the treasury when neither takes part. The
split follows the value of each side's owned inventory, D * 10^36 - U times its
price p, measured before the merge. The merge and the split take p from the
window that ends at the close (see Pricing); without one, the merge is skipped
and the split uses 5000. Ownerless inventory counts
in neither part. `FundBudget` is allowed only while the market trades, so the
budget cannot grow after trading stops and settlement distributes it once.
After resolution providers withdraw their
shares and claim their collateral as before. `FinalizeMarket` runs only after
the last deposit has left. A deposit whose whole shares read zero, or one more
than eight scales old, still counts (`HasYesDeposit` and `HasNoDeposit` report
it): `FinalizeMarket` waits until its owner withdraws it. That withdrawal delivers no shares, settles the deposit's
collateral and removes the deposit from the side. `FinalizeMarket` then sends the winning shares the vault still holds,
the budget, and the collateral that no provider earned to the treasury, and
sets D and U of both sides to zero. Pending collateral stays claimable.

`RebalanceBootstrapVault` is permissionless. It merges the pairs both sides have
for sale and splits the merged collateral at the YES price p (VAULT-SPEC D2).
The split is only as good as p: if p is off by dP, then dP times the merged
collateral moves from one side's depositors to the other's. That is why p never
comes from the reserves at the moment of the call (see Pricing). Without a price
window the rebalance aborts, and it also aborts while p is more than 200 basis
points from the pool's block-open probability, which is the case from the block
after a real move for up to 2W, while the window still holds the old price. The
guard does not see a move earlier in the same block (see Known limits).

A deposit credited to another account is allowed only while that account has no
deposit and no pending collateral in the market's vault. Withdrawals and claims
wait for a cooldown after the last deposit, so a deposit by a third party could
otherwise delay them. Every account credited with a deposit must be a canonical
address (`errors.RequireAddress`, see Trust boundaries): only the owner of a
deposit can withdraw it, and `FinalizeMarket` waits for every deposit, so a
deposit for a spelling that no account acts from, such as a typo or an upper
case address, would keep the market from finalizing. The check cannot tell
whether anyone controls a canonical address, and a deposit for one that nobody
controls holds `FinalizeMarket` all the same (see Known limits).

## Pricing

The AMM holds a pool of YES and NO shares. Because one of each redeems for one
unit of collateral, the probability of YES is the NO reserve share of the pool:
`P(YES) = r_no / (r_yes + r_no)`. Every price in the system is derived from that
quantity, including the vault spread, the time weighted price, and the price
impact limit.

The vault quotes the same probability with a spread of 100 to 500 basis points
that widens as the pool moves away from even odds. Time weighted prices come from
the pool's accumulator of the YES probability. A read includes the elapsed time
at the last recorded reserves, even when the pool has not traded since the
previous checkpoint.

Only chain time feeds the accumulator. Each update of a pool adds the YES
probability since the previous update, with 10^18 precision, times the block
seconds in between and records the block time as the last update. A swap, a
deposit, and a withdrawal read that time inside `r/gauge/amm`, so a caller
cannot date a trade to move the time weighted price, and a second update in the
same block adds nothing. `amm.CumulativeAt` reads the block time as well. The
pool keeps full 64-bit seconds. ZAMM keeps them modulo 2^32, as Uniswap V2
does, and once the clock passes 2^32 seconds, in 2106, a wrapped last update
compared with the unwrapped close broke the accumulator at the close.

The first update of each block also records the YES probability before it, in
basis points: the block-open probability, the price at the end of the previous
block (`amm.BlockOpenYesBps`). No trade in the block changes it, so a caller
cannot move it within its own transaction. Moving it takes holding a price
across one block boundary, which costs the round trip's pool fees and what
arbitrage takes at the boundary: a push from 8037 to 5008 in a 1,000,000 pool
cost 1,736 when nobody traded in between, and about 207,000 when an arbitrageur
restored the pool first (see Known limits).

The probability lies between 0 and 1, so a price that holds for d seconds of a
window of L seconds moves the window's average by at most d / L, however far it
moves the pool. ZAMM accumulates the reserve ratio instead, as Uniswap V2 does,
and the ratio has no bound: with that accumulator, YES at 9999 for one block of
a 30 minute window moved the vault's price from 5000 to 9709, because a ratio
above 9,999 to 1 for five seconds outweighed 1 to 1 for the rest of the window.

### The vault's price

Every price the vault uses, p, comes from that accumulator over a window, never
from the reserves at the moment of the call (VAULT-SPEC D7). A caller can move
the reserves inside one transaction and restore them before it ends, so a price
read from the reserves is a price the caller chose. The accumulator at the
current time does not change within a block, so a swap that is undone in the
transaction that reads p moves nothing, and a swap that lasts adds its
probability only for the seconds it lasts: one block moves p by at most 28
basis points. This covers vault fills and their quotes, `mergeByMint`, the
rebalance, the settlement merge and the budget split.

- A window [t_a, t_b] qualifies when t_a is a checkpoint and W <= t_b - t_a <=
  2W, with W = `MinTwapInterval` = 1800 seconds. p is the average of the YES
  accumulator over it, converted to basis points and clamped to [1, 9999]. The
  newest qualifying checkpoint gives the window.
- A checkpoint is a block time and the accumulator at that time. The router
  records one at bootstrap and on every entry point that acts on a market's
  vault or pool, at most one per block, none after the close, and none while the
  pool has no liquidity, because its accumulator does not advance then.
  `UpdateTwap` lets anyone record one. No checkpoint stores a price.
- A market keeps at most four checkpoints. A new checkpoint replaces the newest
  one when the checkpoint before that is at most W older than the new one, and
  checkpoints more than 2W old are dropped. Replacing keeps consecutive
  checkpoints at most W apart whenever calls come at least every W seconds, so
  a window then exists at every time from W after the first checkpoint on.
  Keeping a new checkpoint only when the newest kept one is a quarter window
  older would not: a call dropped just under a quarter window after a kept
  checkpoint, followed by the next call W later, leaves almost 1.25W between
  kept checkpoints.
- Before the close t_b is the block time. With no qualifying window, in the
  first W seconds after bootstrap, after a gap of more than W without a
  checkpoint, and always for a pool that never had liquidity, the vault sells
  nothing and a buy goes to the AMM and the mint path, `mergeByMint` aborts, and
  `RebalanceBootstrapVault` aborts.
- At settlement t_b is the close. Swaps halt at the close, but liquidity can
  still be added and removed, and those updates move the stored accumulator
  past the close and change the reserves by rounding. The pool therefore keeps
  its accumulator at the close on the first update after it, and the router
  reads it with `amm.CumulativeAtClose`. Checkpoint attempts and liquidity
  after the close change nothing. With no checkpoint in [close - 2W, close - W]
  the settlement merge is skipped and the budget splits at 5000.
- `TwapPriceBps` returns p, or 0 while no window qualifies, and after the close
  it returns the settlement price. `MarketSummary.TwapBps` and
  `LiquidityBreakdown.EffectiveBps` follow it, and `Render` shows `none`.

A window lags a real move of the pool, so vault fills sell a
side at the higher of its p and its block-open probability, plus the spread,
and `mergeByMint` pays the providers the same price. A window that lags a move
in an earlier block cannot make the vault sell below the price at the start of
the block, and no trade within the block lowers or raises that floor. A floor at
the spot of the moment failed both ways. After a real move a caller pushed the
spot back to p, bought at p and swapped back in one transaction: in a 1,000,000
pool with 300,000 YES in the vault and a move to 8037, the round trip cost
1,736, the providers lost 94,320 and the caller netted 87,453. And a depositor
could raise the spot to raise the price for the buyers after it. The NO side's
prices are 10000 minus the YES prices.

The quote views, `QuoteBuy` and `QuoteBootstrapBuy`, floor the vault's price at
the pool's probability now instead. A query runs at the height of the last
committed block, and the buy it describes lands in a later block, which opens at
that probability when no other trade lands first. The quote then has the floor
that the buy pays; only p can still move with the block time in between. A
quote at the block-open probability of the queried block used the price before
that block's trades: after a lift to 8028, it reported 198,019 shares from the
vault for 100,000, and the buy in the next block got 121,966.

`RebalanceBootstrapVault` merges at p, and before the close it aborts unless p
is within `RebalanceToleranceBps`, 200, of the block-open YES probability. After
a real move p lags for up to 2W, and a merge at the lagging p moves collateral
between the sides for free: five seconds after a move to 8028, a caller who
deposited NO and rebalanced left a provider's 300,000 YES with 150,238, where
the same rebalance once p has caught up pays 240,838. Neither price changes
within a block, so no trade in the caller's transaction can satisfy the guard.
The guard does not see a move earlier in the same block, and a push held across
one block boundary passes it (see Known limits). The settlement merge and the
budget split use p alone, from the window that ends at the close. The market
summary reports the spot price as `PriceBps`.

A pool without liquidity has no accumulator, so a market seeded with nothing has
no price until its pool gets liquidity and a checkpoint is W old. A pool with
liquidity takes every sale through the swap and merge path except one too small
for the merge solver to swap anything, so `mergeByMint` serves only those: a
single share near even odds, and a few more of the likely side of a skewed pool
(about 19 at 95%).

### Known limits

The window bounds what a distortion that lasts d seconds does to p, and the
block-open floor and the rebalance guard stop a distortion that a caller makes
and undoes within its own transaction. They do not stop the cases below. The
review of the block-open floor measured them in a 1,000,000 pool with a
provider's 300,000 YES in the vault, after a real move of YES from 5000 to about
8030, with shares valued at the final spot.

- A move earlier in the same block is invisible. The block-open probability is
  the price before the block's first update, so in the block of a real move a
  vault fill still sells at the old price, and the guard compares p with the old
  price. A buyer who took the vault's YES right after the move gained about
  89,000: the vault sold 299,998 YES at 5050. A caller who minted pairs,
  deposited the NO and rebalanced in that block took about 91,000: the provider
  earned 149,998 instead of 240,838. Neither caller swaps or pays for a push.
  From the next block on, the fill pays the moved price and the rebalance
  aborts.
- A push held across one block boundary moves the block-open probability. A
  caller pushed YES from 8037 back to p at the end of one block, bought the
  vault's YES in the next block at that block's open and swapped back. It
  netted about 87,000, and the providers lost 94,320. Holding the push cost
  1,736 at the minimum fee when nobody traded in between, and 5,064 at the
  launch fee. When an arbitrageur restored the pool at the start of the next
  block, which leaves that block's open at the pushed price, holding the push
  cost about 207,000 and the caller lost about 118,000. The push pays only once
  the vault holds more than about 694,000 YES. A push to within 100 basis
  points of p passes the rebalance guard the same way: it cost 4,845 and netted
  about 85,000.
- The settlement merge and the budget split use p alone, from the window that
  ends at the close, so a real move in the last 2W before the close moves
  collateral between the sides, and anyone may deposit the side that gains
  before the close. After a move to 8029 in the block of the close, a caller who
  had deposited 300,000 NO before the close took about 91,000 at settlement,
  with no swap: the provider earned 149,998 instead of 240,838.
- The guard's tolerance is a free option for anyone who deposits and
  rebalances. At a gap of exactly 200 basis points the rebalance merged 299,999
  pairs at p 5095 while the block-open probability was 5295, and the YES side
  received 152,849 instead of 158,849: up to 2% of the merged collateral moves
  between the sides at no cost.
- The receiver check makes an address canonical, not controlled. A deposit of
  one share for a valid address that nobody controls, such as the address of 20
  zero bytes, can never be withdrawn. `FinalizeMarket` then waits forever, so
  the treasury never sweeps that market, and the deposit's part of the budget
  is never claimed. The other providers still withdraw and claim.
- A pool that is thin next to the vault's inventory can be held at a distorted
  price for a whole window when nobody arbitrages it: p and the block-open
  probability then both report the distorted price. The cost of holding the
  price is what arbitrage takes from the caller. In the review's example, a
  10,000 pool with 300,000 YES in the vault, a caller pushed YES to 100 basis
  points, kept it there for a window, and the vault sold 299,971 YES for
  10,378; the caller then bought its YES back and lost 272 YES on the round
  trip. Two remedies are open, and neither is chosen here: a minimum pool depth
  relative to the vault's inventory before the vault sells, or locking the seed
  liquidity so that the pool keeps its depth.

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
report cannot settle a market until its dispute window has passed. The resolver
and the state oracle store a key as its 32 bytes in 64 lower case hex digits,
whatever spelling the owner used, and refuse a string that is not 32 bytes of
hex.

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
The router requires the same of every account it credits with a vault deposit.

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

Start with `r/gauge/pamm` for the market lifecycle, then read `r/gauge/amm` for
the pool, then `r/gauge/router` for the market making layer. `docs/PORTING.md`
records how each piece maps to the Solidity original and which behaviors changed.
