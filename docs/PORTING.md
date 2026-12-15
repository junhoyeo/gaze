# Porting notes

This document records how the Solidity contracts map onto Gno, which behaviors
are reproduced exactly, which are adapted, and which are omitted. It is written
for a reviewer who knows the upstream repository.

## Upstream inventory

The upstream `z-fi/pm` repository contains nine contracts under `src/` with 15,732
lines of Solidity, an AMM dependency at `lib/ZAMM`, and about 70 test files under
`test/`. The tests are the specification for this port, and the following table
records where each area landed.

| Foundry test area | Gno test location |
| --- | --- |
| `PAMM.t.sol` lifecycle, split, merge, claim, fees | `r/gaze/pamm/pamm_test.gno`, `r/gaze/pamm/ammops_test.gno` |
| `PM.t.sol` parimutuel, refund mode, early close | `r/gaze/pm/pm_test.gno` |
| `PMFeeHook.t.sol`, `PMFeeHookReentrancy.t.sol` | `p/gaze/feehook/feehook_test.gno`, `p/gaze/amm/pool_test.gno` |
| `CalcSwapAmountFuzz.t.sol` nineteen property and guard tests | `p/gaze/router/mergemath_test.gno` |
| `PMHookRouterSellPath.t.sol` | `r/gaze/router/router_test.gno` |
| `VaultShareAccountingInvariants.t.sol`, `PMHookRouterInvariants.t.sol` | `r/gaze/router/invariants_test.gno` |
| `PMHookRouterSpotTWAPConsistency.t.sol`, `PMHookRouterMulticallETH.t.sol` | `r/gaze/router/price_test.gno`, `r/gaze/router/router_test.gno` |
| `Resolver.t.sol` | `r/gaze/resolver/resolver_test.gno` |
| `GasPM.t.sol` | `r/gaze/gaspm/gaspm_test.gno` |
| `BugFixVerification.t.sol`, `TestMergeFix.t.sol`, `TestVaultMaskBug.t.sol`, `VerifyGetNoId.t.sol` | `r/gaze/pamm/regression_test.gno` |
| ERC6909 behavior of `PAMM.sol` and `PM.sol` | `p/gaze/ledger/ledger_test.gno` |
| `MasterRouterBidPools.t.sol`, `MasterRouterComprehensive.t.sol`, `MasterRouterLifecycle.t.sol`, `MasterRouterSecurityFixes.t.sol`, `MasterRouterWithdrawalFix.t.sol`, `MasterRouterPMHookIntegration.t.sol` | `r/gaze/orderbook/ask_test.gno`, `bid_test.gno`, `book_test.gno`, `sweep_test.gno`, `security_test.gno`, `r/gaze/router/sweep_test.gno` |
| `PMRouter.t.sol` peer to peer limit orders | `r/gaze/pmrouter/pmrouter_test.gno` |
| `PMHookQuoter.t.sol` quotes | `r/gaze/router/liquidity_test.gno` |
| `GasPM` condition and window variants | `r/gaze/gaspm/metrics_test.gno` |
| `Resolver` constructors and previews | `r/gaze/resolver/create_test.gno` |

## Arithmetic

Solidity 0.8 reverts on overflow. Gno integers are 64 bit and wrap. Every amount
in the port is therefore a `uint256.Uint` from
`gno.land/p/onbloc/uint256/v0`, and the helpers in `p/gaze/math` perform
checked addition, subtraction, and multiplication that panic where Solidity
reverts. `MulDiv` and `MulDivUp` use a full 512-bit intermediate when needed:
the rounded quotient must fit in a uint256, not the intermediate product.

Two deliberate exceptions exist, both taken from the source.

1. `CalcSwapAmountForMerge` has seven overflow guards. Each guard returns zero
   in the source, and each returns zero here. The ported property suite verifies
   that no input reverts and that the result never exceeds the shares supplied.
2. The volatility fee uses an algebraic variance that can wrap in an unchecked
   block in the source. The port clamps the variance at zero before the square
   root, which gives the same fee for every input that does not wrap.

`math.Sqrt` implements Newton iteration with an initial guess of
`2^ceil(bitLen/2)`, which is always at or above the true root. The first
version of this port used `bitLen/2` and silently returned the initial guess for
values just below a power of four. The unit tests for the pool and the merge
solver caught it, and the corrected version is what remains.

## Storage

Solidity mappings become `avl.Tree` instances. Keys are encoded as strings with
fixed separators so that range iteration is possible. The composite keys are:

- share balances: `id/owner`
- share supply: `id`
- operators: `owner/operator`
- allowances: `owner/operator/id`
- vault positions: `marketId/user`
- market index: zero padded creation index

Market ids remain keccak256 hashes, encoded as hex, but they are not the values
of the Solidity helpers. `PM.sol` and `PAMM.sol` hash `"PMARKET:YES"` and the
fields packed back to back, and the NO id hashes `"PMARKET:NO"` and the YES id.
In the port, pm, pamm, and the AMM mint into the one ledger of `r/gaze/shares`,
and the packed encoding let their ids meet: the pm market with the description
of a pamm market followed by its resolver, and the resolver string `"ugnot"`,
had that pamm market's YES and NO ids, so pm sold at par from its own pot the
shares that pamm paid out. Inside pamm, a market whose description ended with an
address shared its ids with a market that moved that address into the resolver
and the old resolver into the collateral.

`ledger.DeriveId(domain, fields...)` therefore hashes the domain and every field,
each written as its length in bytes in decimal, a colon, and its bytes, so a list
of fields has one encoding. Each realm passes its package path as the domain:

- `pamm.GetMarketId`: `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm`, `YES`, creator, description, resolver,
  collateral; `pamm.GetNoId`: `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm`, `NO`, YES id
- `pm.GetMarketId`: `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm`, `YES`, creator, description, resolver;
  `pm.GetNoId`: `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pm`, `NO`, YES id
- `amm.PoolIdOf`: `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm`, `POOL`, token0 id, token1 id, fee tier,
  which replaces the ids and fee tier joined by `|`; the LP token id is still the
  pool id with the prefix `lp:`

The NO id still derives from the YES id, as in the source, and the tags keep the
two sides apart. `crypto/keccak256` in Gno computes the EVM variant of the hash.

## Realm boundaries

A Gno realm cannot reach into the storage of another realm, so three pieces that live
inside the Solidity contracts were split out.

1. The ERC6909 ledger that `PAMM` inherits and that `ZAMM` deposits into becomes
   `r/gaze/shares`. A compile time list of deployment realms are the only
   callers of `Mint`, `Burn`, and `Move`. Several of them mint into the ledger,
   so it records the first realm that mints an id as the issuer of that id
   (`IssuerOf`). Only the issuer mints or burns the id afterwards, and only the
   issuer or a custodian moves it: the AMM, the router, the orderbook, and
   pmrouter hold shares that pamm issued.
2. Pool inventory lives with `r/gaze/amm`, because the pool realm must hold the
   shares it quotes against. `amm.GetPool` returns a copy of a pool. A method of
   a package type runs with the storage of the realm that owns its receiver, so
   a realm that returned the stored pool would let any caller change it through
   the pool methods.
3. Collateral custody stays with `r/gaze/pamm`, which tracks a reserve per
   denom. A mint is accepted only when the reserve covers everything the realm
   owes in the denom plus the new one: the collateral that unresolved markets
   lock and the winnings that resolved markets still owe. Payouts decrement the
   reserve, and the reserve must also cover the transfer, so a payout cannot
   leave the realm short. The five entry points that mint (`Split`, `BuyYes`,
   `BuyNo`, `SplitAndAddLiquidity` and `CreateMarketAndSeed`) replace
   `msg.value` with a payment taken in the same call. A direct user call
   (`IsUserCall` and `runtime.AssertOriginCall`) whose send equals the
   collateral exactly, in `ugnot` only, raises the reserve by that amount. A
   trusted deployment realm transfers the coins and credits them with `Credit`
   just before its mint. Every other caller aborts. The port first let users
   raise the reserve with a separate `Deposit`, and a deposit that no mint spent
   in the same call was reserve that anyone could split and merge out; the
   backing check also skipped resolved markets, so anyone could split their
   unclaimed winnings. `Deposit` is removed, the check counts every market, and
   `FreeReserve`, the reserve minus everything owed, is zero after every
   message.
4. `r/gaze/pm` holds its pots on its own account. `BuyYes` and `BuyNo` replace
   `msg.value` with the same check as the pamm mints: a direct user call whose
   send equals the amount exactly. A buy also needs the realm balance to cover
   every pot, including what resolved markets still owe winners who have not
   claimed.

Each entry point takes the acting account explicitly where an operation is
serviced on behalf of a holder, because `PreviousRealm` identifies the calling
realm rather than the user. `r/gaze/amm` therefore takes a payer address and
checks that a user realm may only act for itself while a deployment realm may
act for a position it services.

A Solidity view returns a struct to its caller as a copy, so the caller cannot
write the contract's storage through it. A Gno function that returns a pointer to
a stored record hands out the record itself, and a caller in another realm can
change it with a method of a `p/` package type such as `SetUint64` of
`uint256.Uint`. So `pm.GetMarket`, `resolver.GetMarket`,
`resolver.StorageConditionOf`, `resolver.TwapConditionOf`,
`resolver.PayoutConditionOf`, and `gaspm.Info` return a copy of the record with
every `uint256.Uint` cloned, and `pmrouter.GetMarketOrPanic` returns
`pamm.MarketInfo`, the copy that the market realm makes. The entry points change
their records through unexported accessors.

## Administration

A Solidity constructor runs in the deployment transaction and can name an owner.
A Gno realm has no constructor arguments, but its `init` also runs in the
deployment transaction, so each realm that has an administrator records
`unsafe.OriginCaller()` there as the account that deployed it. The port reads the
origin caller nowhere else. During `init` it can name nobody but the deployer.
An earlier version let the first caller of an `Init` function, of `InitTreasury`,
or of a fee setting claim the role, which anyone could do before the deployer
did. Those paths are removed.

| Realm | Role | Handover |
| --- | --- | --- |
| `r/gaze/resolver` | owner of the relayers and the signature requirement | `TransferOwnership` |
| `r/gaze/stateoracle` | owner of the relayers, the signature requirement, and the quorum | `TransferOwnership` |
| `r/gaze/gaspm` | owner of the reporters, the rewards, the creation rule, and the reserve | `TransferOwnership` |
| `r/gaze/pamm` | fee administrator of the market pools | `SetFeeAdmin` |
| `r/gaze/router` | treasury, which receives the value no liquidity provider owns | `SetTreasury` |
| `r/gaze/pmrouter` | administrator that registers a market and its fee tier | `SetAdmin` |

Only the current holder hands a role over, and the former holder then loses it.
A handover to an address that no account can act from would lock the role, so
`TransferOwnership`, `SetFeeAdmin`, `SetAdmin`, and `SetTreasury` require a
canonical address, as the next paragraph describes.
The source router sends ownerless value to a constant DAO address; here the
treasury starts as the deployer. `pmrouter.Register` sets the fee tier that the
orders of a market trade against, so only the administrator calls it. The
[creator](MARKET-IDENTITY.md) is recorded for identity, not authorization.
Only the router, gaspm and resolver can name another creator when opening a
market for their caller through `pamm.CreateMarketFor`.

A MsgCall passes an address argument as a string that the VM does not check,
and `address.IsValid` accepts more than one spelling of an address: it decodes
bech32, which also reads an all upper case string and a bech32m checksum. The
realms compare a stored address with the address of a call, which the chain
always writes in lower case with the bech32 checksum, so a role, a resolver, a
relayer or reporter stored in another spelling could never act. The role
handovers, both `RegisterRelayer` functions, `AddReporter`, `pm.CreateMarket`
and `pamm.CreateMarket` therefore call `errors.RequireAddress`, which requires
`IsValid` and that the string equal the bech32 encoding of the bytes it decodes
to. The check decodes and encodes in Gno and costs about 5.6 million gas per
call. `SetTreasury` first refused only the empty address, so a typo or the upper
case spelling of the treasury locked the role. The router applies the same
check to every account it credits with a vault deposit, in `depositHeld`, where
`DepositToVault`, `MintAndVault`, `ProvideLiquidity` and
the mint fallback of `Buy` or `BuyWithSweep` all end. Only the deposit owner
can withdraw it.
An explicit wallet destination is checked before it receives coins, shares
or a position. Where the receiver defaults to the caller, `ReceiverOrCaller`
keeps the default. It accepts the runtime caller directly and applies
`RequireAddress` to a different destination. `SweepAsks` handles `to` and
`refundTo` separately. Each order venue checks destinations at its entry,
not once per fill. The router can check a recipient that the book also checks
when the router forwards a sweep. A deposit for another account also goes
through the deposit helper's check.

An inactive receiver retains its rights after finalization. The canonical
address check guarantees the spelling, not that somebody still has the key.

## The hook

`PMFeeHook.sol` is an `IZAMMHook` that ZAMM calls before and after every swap. It
uses EIP-1153 transient storage for a reentrancy guard, for reserve caching, and
for the meta and flag caches.

Gno realms cannot call back into each other, and transient storage has no
equivalent that matters here, so the policy is a value:

- `p/gaze/feehook` holds the configuration, the close window logic, the four
  decay curves, the four skew curves, the asymmetric fee, the volatility fee, and
  the pipeline that combines them.
- `r/gaze/amm` stores a `Hook` record with the policy, the market id, the open
  time, the market state, and the volatility history.
- `r/gaze/pamm` registers the policy with `amm.OpenMarket` and pushes close and
  resolution changes into the pool with `amm.SyncMarket`. Only `pamm` and `amm`
  may call either, so no other caller can open, halt, or reopen a pool.

A market has one pool per fee tier, and `pamm` walks the tiers of the market in
`Resolve`, `CloseMarket`, and every fee policy change, so it bounds them. A
market keeps at most `MaxFeeTiers`, eight, tiers. Each tier adds about 290,000
gas to `Resolve`, so eight keep it near 2.4 million gas, far below the block gas
limit, while the router, the order layer, and the create helpers each open one
tier per market. Only the deployment realms call `EnsurePool` and
`RegisterFeeId`, or add a tier through another entry point of `pamm`.
`CreateMarketAndSeed` gives a new market the tier it seeds, and any other user
call opens only the pool of a tier the market has, or of the default tier 30
while it has none. The registry stores the tiers of a market as one comma
separated string, so a fee id must be non empty and free of commas. The port
first accepted any caller and any string, and about 20,000 tiers put `Resolve`
above the block gas limit, so the market could never resolve. With the cap
alone, a user could still fill the eight tiers of another creator's market with
seeds of 1,001 ugnot, after which the creator's tier and pmrouter's
`EnsurePool` were refused.

The reentrancy guard disappears because a Gno realm call cannot reenter the same
message. The pool enforces the active price impact limit on the swap. Both
routers plan sales with `amm.PriceImpactCeilingBps` and the same integer
`MergeSwap` calculation. For a given sale size, it maximizes the number of
pairs the seller can merge within the limit, choosing the smallest swap on a
tie. Shares it does not use stay with the seller. The router also checks the
active limit when it quotes the AMM part of a buy: a configured value is not
a ceiling when the policy has its impact flag off.

An EVM contract reads `block.timestamp` and `block.number` itself, so no caller
can supply them. The port keeps that property: every state changing entry point
of `r/gaze/amm` reads the block time and height inside the realm and takes
neither from its caller, so only chain time feeds the YES accumulator, the
probability recorded at the first update of each block, the volatility history,
and the close halt. `CumulativeAt` reads the block time as well: under a 32-bit
clock a time before the last update wrapped to a value the pool never recorded.
The `TwapBps` view, which took both ends of its period from the caller, is
removed, since nothing used it; the router averages two accumulator readings
itself. The fee and quote views, such as `QuoteExactIn` and `CurrentFeeBps`,
keep a `now` argument because they change nothing and price a moment the caller
chooses. ZAMM keeps its times modulo 2^32, as Uniswap V2 does. The port keeps
full int64 seconds, because a wrapped last update compared with the unwrapped
market close broke the accumulator at the close after 2106.

## Routers

`PMHookRouter.sol` and `MasterRouter.sol` use `msg.value` accumulation and
transient guards for several operations in one transaction. Gno transactions
already contain a list of messages, each with its own send. A wallet submits
individual `MsgCall` messages in one atomic transaction. The former
`router.Multicall` and its `[]Op` argument have been removed. For example,
`router.Sell` spends the caller's shares and `router.WithdrawFromVault`
withdraws the caller's own deposit. A failure in any message reverts all the
messages and their sends. The [wallet guide](WALLET-MESSAGES.md) records the
individual calls and their zero-amount rules.

A MsgCall converts its arguments only into types whose base is a primitive
(bool, string, integers, floats) or a byte slice or array. Individual trade
amounts, minimum outputs, limits and ceilings are `int64`. Market thresholds,
report values and allowances are decimal strings parsed by `math.ParseDecimal`.
Each entry point converts its amounts to `uint256.Uint` at its
boundary, so the accounting is unchanged. A negative amount and a malformed
decimal abort with a `VALIDATION` error. When the router pays the orderbook as a
deployment realm, it converts the amount back to `int64` with an overflow check.
A user pays a buy of 250000ugnot with at least 440000 YES shares out like this:

```
gnokey maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func Buy \
  -args <marketId> -args true -args 250000 -args 440000 -args <address> \
  -send 250000ugnot -gas-fee 1000000ugnot -gas-wanted 100000000 \
  -broadcast -chainid dev -remote 127.0.0.1:26657 <key>
```

README section 2.5 shows how to put several such calls in one transaction.

The single-call entry points that spend collateral (`Buy`, `BuyWithSweep`,
`FundBudget`, `MintAndSellOther`, `MintAndVault`, `ProvideLiquidity`, and
`BootstrapMarket` with a seed) accept it only from a direct user call whose send
equals the collateral argument exactly. Solidity's `msg.value` cannot be forged,
but Gno's `OriginSend` reports the message's coins to every realm in the call,
so without this check a caller could spend collateral the router holds for
others, such as budgets and unclaimed proceeds. `runtime.AssertOriginCall` counts
call frames, so each entry point calls it in its own body, as the last step
before it returns; the message is atomic, so a failure there reverts the call.

The vault accounting differs from the source router. The earlier port kept
the source's model: units that were a pro rata claim on a deposit basket, a
proceeds index per unit, and baskets that closed when they sold out and could
hold both tokens after a rebalance. Repeated sell-outs and refills made the units
grow by about the refill over the remainder each time, until a whole sale added
nothing to the proceeds index, and the rounding rules depended on who left last.
The port now uses the product-sum method of "Scalable Reward Distribution with
Compounding Stakes" (Liquity, 2020), which Liquity v1 (MIT) also uses, as
specified in `docs/VAULT-SPEC.md` and explained in `docs/DESIGN.md`. The changes:

- Each vault side holds only its own token. A provider's units on a side are its
  compounded deposit, in whole shares. The side records deposits in fine units
  of 10^-36 share, so settling, which every deposit and withdrawal does first,
  never cuts a deposit to whole shares. `PreviewVaultWithdrawal` returns
  that side's token and zero of the other, and a withdrawal pays at most the
  deposit's whole shares. A withdrawal of every whole share removes the deposit,
  and its leftover fraction joins the side's ownerless inventory U.
- `ClaimProceeds` does not settle. It pays pending collateral plus the earned
  collateral not yet claimed, records that amount as claimed, and leaves the
  deposits and the side as they are, so a claim at any moment leaves every
  lifetime payout exactly as it would have been. `HasYesDeposit` and `HasNoDeposit` report a deposit whose whole shares
  read zero.
- Sales alone reduce other providers' inventory. A separate time integral
  keeps prior liquidity eligible for the budget after a provider withdraws.
  Withheld fractions and the collateral they earn are accounted for separately.
- `RebalanceBootstrapVault` has been removed. Settlement does not merge
  opposite inventories. `SettleRebalanceBudget` returns the newly allocated
  incentive and zero merged pairs. Neither the router nor a caller chooses a
  trading price for converting another provider's tokens at close.
- Funding stops at close. The number of shares supplied and how long they
  were supplied determine each provider's score. The market-lifetime price
  weights the two sides. Section D6 of [the vault spec](VAULT-SPEC.md) defines
  eligibility, time accounting, rounding and the unseeded case.
- A vault sale uses a conservative price high and a minimum of both reserves
  over a rolling window. The time-weighted view is informational. The storage
  and execution cost of the window do not depend on the number of swaps.
- `FinalizeMarket` no longer waits for the last deposit. `IsFinalized` can be
  true while a holder can still withdraw, claim sale proceeds or collect an
  earned incentive. Only proven dust or unallocated funding can be swept.
  `RedeemVaultWinningShares` never redeems a holder's share for the treasury.
- After both sides are fully collected the owner's claim or withdrawal emits
  `VaultPositionClosed` and removes the position. The event retains the
  scores. Neither finalization nor inactivity removes any claim. See the
  [record lifetime and comparison](STORAGE-LIFECYCLE.md).
- A deposit credited to another account (`DepositToVault` with a receiver,
  `MintAndVault`, `ProvideLiquidity`, the mint fallback of `Buy` or
  `BuyWithSweep`) is allowed only if the receiver has no existing position or
  outstanding earnings. Otherwise a third party could restart the
  cooldown that the receiver's withdrawals and claims wait for. Every receiver
  of a deposit must be a canonical address.

`pamm.ClaimAmount` redeems only the specified number of the caller's winning
shares. `pamm.Claim` redeems the caller's whole winning balance.

**Deployment:** the vault's time indices, position records, finalization flag,
pool price and depth history, and metric observation index differ from the
previous storage layout. A new deployment starts empty. An existing populated
realm needs a separate migration before upgrading. A prior 32-sample buffer
alone cannot reconstruct older observations.

Three routing paths exist, in the same order as the source.

1. The vault offers the bought side at its recent high plus half the spread,
   capped at par, with the invoice rounded up. It needs 30 minutes of history
   and both reserves must have covered the offer throughout that window.
   Otherwise the order goes to the next venue.
2. The AMM fills the remainder through the market realm buy helper, which splits
   collateral and swaps the opposite leg.
3. The mint path splits collateral, delivers the wanted side to the buyer, and
   deposits the opposite side into the vault on behalf of the buyer.

The sell path uses the AMM solver, merges the seller's balanced pairs and
returns leftovers. It no longer draws on the incentive budget for an order
with no viable swap. `mergeByMint` was removed.

## The orderbook

The native transaction replaces the batch in `MasterRouter.sol` as
described above. The price level orderbook is a realm of
its own, `r/gaze/orderbook`, because a Gno realm that holds inventory and
collateral should own the accounting of both, and because the router can then
treat the book as one venue beside the vault and the AMM.

The economic model is the one in the source contract.

1. An ask pool sells one side of a market at a fixed price level. It holds the
   shares and pays what it earns to its liquidity providers.
2. A bid pool buys one side at a fixed price level. It holds the collateral and
   hands the acquired shares to its liquidity providers.
3. A fill takes from every provider of a level in proportion to the inventory
   it still holds and pays it in the same proportion, so a provider that joins
   late earns only from later fills. The source issues liquidity units priced at
   the ratio of units to inventory; the port keeps the proportions but not the
   units, as described in "Level accounting" below.
4. A pooled ask charges `ceil(total shares * price / 10000)` per cycle. A
   bid pays `floor(total shares * price / 10000)` per cycle. Each fill moves
   the change in that invoice, not a freshly rounded amount. An order with
   zero consideration cannot execute. The [invoice rules](ORDERBOOK-INVOICES.md)
   give the inverse quantities, credit bounds and examples. `QuoteFillAsk`
   returns the direct send. `QuoteAskLevel` and `QuoteBidLevel` return shares
   and collateral for the part that can execute in a sweep.
5. Cancelling a position returns its whole units of unfilled inventory and pays
   its pending payout in the same call. A fill that takes all of a level's
   inventory ends the level's cycle, and the next deposit starts a new cycle at
   once; the providers of the ended cycle keep their payout and claim it at any
   time. `ExitDepletedAskPool` and `ExitDepletedBidPool` close a position that
   has no whole unit left to withdraw and pay its payout.
6. `MigrateAskPosition` and `MigrateBidPosition` move a position between levels
   without sending the inventory out of the realm.

Four pieces are adapted to Gno.

1. The price bitmap of the source contract becomes an ordered index per market
   and side, keyed by the zero padded price. Both structures answer the same
   question, which levels are active, and the tree also gives the level order
   that a sweep needs. A level leaves the index when its inventory reaches zero
   or a prior ask credit covers the entire remaining lot. That inventory still
   belongs to its providers. A fresh deposit can make the ask executable again.
2. The source contract holds the collateral of a message with `msg.value` and
   accounts for it with transient storage. A Gno realm holds coins on its own
   account, so the book verifies that a message delivered what it spends: a
   direct user call (`IsUserCall` and `runtime.AssertOriginCall`) must carry
   exactly the collateral it spends in the origin send, in ugnot only, and a
   deployment realm must have transferred it in before the call. `SweepAsks`
   takes a ceiling: a user sends exactly `collateralIn`, and the part the levels
   do not consume is refunded to `refundTo`, the caller by default. A `MsgRun` script cannot pay the book, because its
   coins stay with its caller even though `OriginSend` reports them. The running obligation of each market
   is kept beside the pools and must never exceed the balance of the realm.
3. The router reaches the book through `SweepAsks` and `SweepBids`, which walk the
   levels in price order, at most `MaxSweepLevels` of them (see
   [POOLED-EXECUTION.md](POOLED-EXECUTION.md)), and report the shares, the
   collateral, and the number of levels that were touched. A buy sends its
   collateral to the book and receives the unspent part back, then routes the
   remainder through the vault, the AMM, and the mint path. A sell moves the
   position into the router, the book takes only the shares it consumes, and the
   remainder stays for the other venues.
4. A MsgCall passes only primitive arguments, so every entry point of the book
   that changes state takes its amounts as `int64` and converts them with
   `math.Amount` before anything moves. This includes the entry points that
   take no payment: `DepositShares`, `WithdrawFromPool`, `MigrateAskPosition`,
   `SellToBid`, `WithdrawFromBidPool`, `MigrateBidPosition`, and `SweepBids`.
   A negative amount aborts with a `VALIDATION` error. Zero keeps its meaning:
   a withdrawal or a migration of zero takes every whole unit, and a minimum of
   zero sets no limit. When the router sells through `SweepBids`, it converts
   its checked amount back with `math.ToInt64`.

The views of the source contract map as follows.

| Solidity | Gno |
| --- | --- |
| `getPoolDepths` | `orderbook.AskDepths` |
| `getBidPoolDepths` | `orderbook.BidDepths` |
| `getOrderbook` | `orderbook.DepthsAt`, `orderbook.GetOrderbook`, with `orderbook.AskPage` and `orderbook.BidPage` for the levels past one read |
| `getPoolInfo` | `orderbook.AskInfo` |
| `getBidPoolInfo` | `orderbook.BidInfo` |
| `getBestAsk` | `orderbook.BestAsk` |
| `getBestBid` | `orderbook.BestBid` |
| `getSpread` | `orderbook.GetSpread` |
| `getUserPosition` | `orderbook.AskPositionOf` |
| `getBidPosition` | `orderbook.BidPositionOf` |

### Level accounting

The source contract prices a deposit at the ratio of liquidity units to
inventory. Units issued against a shrinking inventory grow without bound after
repeated partial fills, and a level that a fill emptied cannot price a deposit
at all, so the source keeps it closed until every provider has exited. The port
keeps the proportions of every fill and replaces the units with its own
accounting in `r/gaze/orderbook/cycle.gno`.

- A level runs in cycles. A cycle ends when the level's inventory reaches zero,
  and the next deposit starts a new one at once. A position of an ended cycle
  is dormant: it holds no inventory, and its payout reads from a record of the
  cycle, which is dropped once every dormant position has settled.
- Fills change only the inventory D and the cycle's payout E. A deposit or a
  withdrawal folds the fills since the previous one into a product P, the part
  of a deposit that the fills left, and a sum S, the payout per unit of deposit
  weighted by P. A position records its deposit d in fine units of 10^-18 with
  the P and S of its snapshot. Read after folding the open segment the way the
  next deposit or withdrawal would, it holds d*P/P_d and has earned
  d*(S-S_d)/P_d. P starts at 10^45 and is multiplied by 10^9 when it falls
  below 10^36, with S kept per scale, so precision does not decay; a position
  reads at most six scales past its own, and every operation does a bounded
  amount of work.
- Every value that stands for a provider's share rounds up: a fold rounds P
  and S up, and a position's inventory and gain round up to a fine unit each
  time they are read or recorded. Only the whole units withdrawn or paid round
  down, and a view shows what the action does. Each rounding adds less than
  one fine unit to a position. The relative error in P from a single fold is
  at most 10^-36. Extra inventory recorded at a snapshot can earn payout at
  the level's rate (below 2*10^4 shares per coin for a bid at 1 bp). Reads stop
  six scales past a snapshot; for deposits below 2^63 units and payouts below
  2*10^4 per unit the part left out is below one fine unit, and rounding the
  gain up absorbs it. So while no cap binds, a provider never reads or
  receives less than its exact share in whole units, and it reads more only
  when that share lies within the upward margin below a whole unit. A
  withdrawal takes at most the level's inventory, and a payment at most the
  payout the level holds unpaid.
- Claims take no snapshot and fold nothing, so while no cap binds the time of
  a claim does not change a payout. Payouts are paid in whole units, and the fraction stays
  with the position.
- A position that withdraws every whole unit leaves its fraction of a unit in
  the level. When the last position leaves a cycle, the inventory still in the
  level and the payout no position was credited become reserved: the realm
  keeps them and counts them in its custody checks, no position can take them,
  and the level starts a new cycle. The uncredited payout of an ended cycle is
  reserved the same way once its last dormant position has settled.
- Limits. When the exact result is just below a whole unit, rounding up can
  credit that unit. This does not necessarily exhaust the level. If a cap
  binds, however, a later provider can receive less. Beyond six scales the
  position no longer earns or holds inventory: its remaining share would be
  below 10^-17 fine units for a deposit below 2^63 units. A withdrawal of
  every whole unit gives up the inventory fraction. A payout fraction pays
  only once later payouts complete it. At most seven sums contribute to a
  gain. Its preview also reads the current scale when that is outside the
  range. A rescale does not scan earlier records or write empty sums.
- The views keep their shapes. The second value of `AskInfo` and `BidInfo` and
  the first value of `AskPositionOf` and `BidPositionOf` are liquidity units:
  the inventory or deposit measured from the cycle start, or from the most
  recent rescaling if there has been one. A fill alone does not rebase those
  units. The fourth value of the position views is the payout already paid
  to the position.

## The escrowed order layer

`PMRouter.sol` is the peer to peer layer of the source. A maker posts an order
that escrows one side of a market at a fixed ratio of shares to collateral: a buy
order escrows collateral and asks for shares, and a sell order escrows shares and
asks for collateral. A taker fills the order, in full or in part when the order
allows it, and the maker collects what the fills produced.

The port lives in `r/gaze/pmrouter`, for the same reason the orderbook has its
own realm: the realm that holds an escrow must own the accounting of that escrow,
and the router can then treat peer orders as one more venue beside the book, the
vault, and the AMM.

The entry points follow the source:

- `MakeOrder` escrows one side and returns the order id. The id is the hash of
  the order terms and a per maker counter, so two identical orders can both
  exist, which is the only difference from the source hash.
- `FillOrder` fills against the escrow. A buy order is filled by a taker that
  sells shares into it, and a sell order is filled by a taker that buys shares
  from it. A zero amount fills everything that is left, and an order without the
  partial flag refuses anything short of its full size.
- `CancelOrder` returns the rest of the escrow and keeps the proceeds claimable.
- `ClaimProceeds` pays what the fills produced, so a fill credits the maker and
  the maker collects, which replaces the immediate transfer of the source and
  keeps a fill from sending coins to an address that cannot receive them.
- `SwapShares` swaps one side of a market for the other through the AMM, and
  `FillOrdersThenSwap` fills the opposite book first and sends the remainder to
  the AMM, which is the `fillOrdersThenSwap` entry of the source.

The collateral of a buy order or of a taker's buy comes with the message, under
the same rule as the orderbook: a direct user call carries exactly the amount
spent, in ugnot only, or a listed deployment realm has transferred it in. The
buy side of `FillOrdersThenSwap` takes `amount` as a ceiling: a user sends
exactly that budget, and dust the AMM cannot use is refunded to the caller. A
`MsgRun` script cannot pay. The AMM leg of a buy is internal; no entry point spends the layer's
collateral without that check.

For a resting order with `S` shares and `C` collateral, let `q` be all shares
filled to date. A buy order pays `floor(q * C / S)` in total. A sell order
collects `ceil(q * C / S)` in total. Each fill moves only the increase in
that total. Claims do not reset it. A partial fill cannot pay zero or leave
an unpriced remainder. At `q = S` the full price is exactly `C`.

The live index sorts by exact price and then placement time. The route reads
at most 100 entries and fills at most 50 orders. `limit` sets a smaller fill
cap. `limitPriceBps` is an inclusive ceiling on resting asks or a floor on
resting bids. Here zero means no price limit. **In a pooled sweep, zero
skips the book.** `QuoteOrderFills` reports the amounts and why the book
walk stopped. Unread orders can beat the AMM price. `minOut` applies to the
combined result, not each venue. After a book fill, unused buy dust returns
to the payer and unsellable shares stay with the seller.

`GetActiveOrdersPage` continues a live read by cursor. `GetListedOrderCount`
includes expired orders until a route, a cancellation or `PruneExpiredOrders`
removes them. Removal from the index does not refund an order. Its maker
cancels to reclaim the escrow. `GetOrderbook` aggregates a bounded number
of the best orders on either side. See [PMROUTER-EXECUTION.md](PMROUTER-EXECUTION.md)
for history pages, price rounding, bounds and cursor semantics.

One piece is adapted. The source hands the escrow to the ZAMM order book and
lets ZAMM move it during a fill. A Gno realm cannot hand custody of its coins or
its share balance to the internal book of another realm, so the realm holds the escrow
itself, reproduces the ratio arithmetic of the fill, and moves the two sides with
the share ledger and the banker.

## Router liquidity and quotes

`PMHookRouter.sol` can split collateral, seed the vault, and seed the AMM in one
message. The port keeps that shape:

- `ProvideLiquidity` splits the collateral, deposits the two vault amounts for
  the recipient, adds the rest to the AMM under the two minimums, and returns
  whatever the AMM cannot pair.
- `MintAndVault` splits, hands the kept side to the recipient, and deposits the
  opposite side as a vault position of the recipient.
- `MintAndSellOther` splits, hands the kept side to the recipient, and sells the
  opposite side into the order book above a price floor, with the remainder sold
  through the AMM if there is an executable route.
- `WithdrawFromVaultWithDeadline` and `DepositToVaultWithDeadline` add the
  deadline the source checks, and the withdrawal cooldown is enforced: six hours
  after a normal deposit and twenty four hours when the deposit landed within
  twelve hours of its scheduled close, for a withdrawal and for a claim alike.
  A subsequent early close does not change the cooldown.
  `WithdrawCooldownRemaining` reports the seconds that are left.

The quote layer answers what a trade would do without executing it:
`QuoteBootstrapBuy` walks the vault, the AMM, and the mint gate in the order that
`Buy` uses and reports the shares of each venue and the source label,
`QuoteSellWithBootstrap` prices a sale, and `QuoteBuyWithSweep` and
`QuoteSellWithSweep` quote the book part of a sweep from the levels the sweep
walks, using the current invoice at each level. `QuoteBuy` and `QuoteBootstrapBuy` use the same rate and depth gate as a
vault fill on the same pool state. `GetMarketSummary`,
`GetLiquidityBreakdown`, `GetUserFullPosition`, `GetUserActivePositions`,
`GetUserPositionsBatch`, and `GetUserAllLimitOrders` are the portfolio and market
views that `PMHookQuoter.sol` serves. The last one reads the per user position
index that the orderbook keeps.

A bid or ask fill that needs collateral has its own paid message
(`orderbook.CreateBidPool`, `orderbook.FillAsk`). A paid mint goes through
`router.MintAndVault` or `orderbook.MintAndPool`. A holder who already owns
shares can list them with `orderbook.DepositShares` or sell them into a bid
with `orderbook.SellToBid` without sending coins.

## Oracle

`Resolver.sol` reads arbitrary state with `staticcall` and supports scalar,
ratio, boolean, and balance conditions. The port keeps the condition types and
the comparison operators, and changes the input.

- The owner of the resolver registers the ed25519 key of each relayer and can
  revoke it. The key may carry a 0x prefix, upper case digits or no leading
  zero; the resolver stores its 32 bytes as 64 lower case hex digits, as the
  state oracle does, and refuses a string that is not 32 bytes of hex. It first
  stored the key as written and checked only its length.
- A report carries the value, the optional second value for a ratio, and a
  signature when signatures are required.
- A report enters a dispute window that the market chooses. `Finalize` refuses
  before the window closes.
- Only a positive report on a market that explicitly allows early close may
  settle before the deadline. A negative report waits until close. Both paths
  must also satisfy the dispute period. `Preview` uses the same readiness check.
- Boolean reports normalize zero to 0 and any nonzero observation to 1, then
  compare that value with the configured Boolean threshold.
- `IsResolved` and `OutcomeOf` let other realms and clients query the result
  without reading the market realm.

The constructors of the source are present: `CreateNumericMarket`,
`CreateRatioMarket`, `CreateNumericMarketAndSeed`, `CreateRatioMarketAndSeed`,
`CreateNumericMarketSeedAndBuy`, and `CreateRatioMarketSeedAndBuy`. The source
pays the seed and the buy with `msg.value`. Here the constructors spend coins
the resolver realm holds, so a constructor that spends anything accepts only a
direct user call (`IsUserCall` and `runtime.AssertOriginCall`) whose send equals
the seed plus the buy exactly, in `ugnot` only. No deployment realm calls them.
Every market takes its condition in the call that opens it. The source resolver
can also attach a condition to a market that was created elsewhere. The port
first did the same with `RegisterConditionForExistingMarket` and
`RegisterRatioConditionForExistingMarket`, and any caller could then choose the
condition of an open market that named this realm as its resolver. Both are
removed. A market that names this realm but was opened in `r/gaze/pamm` directly
has no condition and never settles.

The port adds a second settlement path that the source does not have. A market can
bind to one storage slot of a foreign contract at one block, and any caller can
settle it by presenting the Merkle Patricia Trie proof of that slot at that block,
once a relayer registered the state root of the block. `p/gaze/mpt` verifies the
proof and `r/gaze/stateoracle` holds the roots, so the settlement needs no report
and no dispute window. A second form of the same path settles on a two block price
average of a Uniswap V2 pair.
A price that is moved by `ΔP` for `Δt` seconds of a window of `W` seconds moves
that average by `ΔP × Δt / W`, so a longer window dilutes a short distortion but
does not bound it. `docs/STATE-ORACLE-SPEC.md` specifies the header layer, the
proof format, the average, and the mirroring policy.

Three views close the loop for a client. `Preview` reports whether a report
exists, whether the condition holds, the reported value, and whether the market is
ready to settle. `BuildDescription` renders a condition as a sentence.
`ResolveExpiredFalse` settles NO a market that received no report, which the
source resolver does when a market ends without its condition becoming
observable. The port first allowed it at the close, so any caller could settle a
market NO before a relayer had time to report the value at the close. It now
waits for the close plus an expiry grace: the dispute window of the market, and
at least `MinExpiryGrace`, one hour. `SubmitReport` refuses a first report from
the same second, so a market without a report has one outcome at every time. A
report that replaces an earlier one is still accepted until the market settles,
and its dispute window starts again. The check compares the time since the close
with the grace, so a close or a dispute window near the largest int64 cannot
overflow it.

## Metric markets

`GasPM.sol` builds markets on `block.basefee` and exposes averages, extremes, and
spreads over a window. Gno does not expose a base fee, so reporters supply at
most one observation per block. The rolling views expose up to 32 samples.
A shared index stores each observation and aggregates of aligned intervals of
2, 4, 8, ... samples. Storage grows with observation count (fewer than two index
records per sample), independent of the number of markets. A range query reads
logarithmically many aggregates.
Market kinds are `GTE`, `LTE`, `RangeMarket`, `SpreadMarket`, `AverageMarket`,
`Peak`, `Trough`, `VolatilityMarket`, `StabilityMarket`, `SpotMarket`,
`BreakoutMarket`, and `ComparisonMarket`. A comparison market measures its move
from the value that was recorded when it opened.

Plain markets use the latest requested number of samples, including earlier
history. A window variant such as `CreateWindowPeakMarket` counts every sample
recorded after the creation transaction. The 32-sample rolling cap does not
truncate that interval. Both paths exclude observations at or after the scheduled
close, even when settlement is delayed. Early settlement freezes the observations
used by that market.

Threshold, peak, trough, spread, volatility and breakout markets may close
early on a positive hit. A negative result waits until close. Spot, comparison,
range, average and stability conditions always wait until close. A market with
no qualifying samples settles false at its deadline.

The create and buy helpers of the source are present as well:
`CreateMarketAndBuy`, `CreateRangeMarketAndBuy`, `CreateWindowMarketAndBuy`, and
`CreateWindowRangeMarketAndBuy` take a seed amount, seed the pool, and buy one
side in the same message. The factory's balance also holds the owner's reward
reserve, so a helper that spends anything accepts only a direct user call
(`IsUserCall` and `runtime.AssertOriginCall`) whose send equals the seed plus the
buy exactly, in `ugnot` only. No deployment realm calls them. Only the owner
moves the reserve out, with `Withdraw`.

The queries that the source exposes for the samples of a market are
`AverageSince`, `MaxSince`, `MinSince`, `SpreadSince`, `InRangeSince`,
`OutOfRangeSince`, `HigherThanStart`, `InRange`, and `OutOfRange`. `GetMarkets`
and `GetMarketInfos` page through the factory, and `AverageSinceHeight` keeps the
height based average.

Ownership, the creation reward with its cooldown, public creation, withdrawal,
and batch creation are preserved. The owner is the account that deployed the
factory, and only the owner adds and removes reporters, with `AddReporter` and
`RemoveReporter`. The batch entry point replaces the `multicall` of the Solidity
factory. It creates the markets for its caller, so the creation rule and the
reward cooldown apply as they do to single creations, and a batch earns at most
one reward. The port first created them as the factory itself, which paid the
reward to the factory, restarted the cooldown, and refused the owner while public
creation was off. `SetObservationReward` adds the per observation reward that the
source factory pays a reporter, which no creation path covers.

## Failure codes and events

The Solidity contracts revert with a four byte selector, so a client can tell an
expired deadline from a missing signature without parsing a string. A Gno realm
aborts with a panic message, and the port keeps the same information in a fixed
shape:

```
gaze: <CODE> <detail>
```

Every first party panic in the repository goes through `p/gaze/errors`. The codes
are `VALIDATION`, `STATE`, `TIMING`, `TRANSFER`, `LIQUIDITY`, `SLIPPAGE`,
`UNAUTHORIZED`, `NOT_FOUND`, `OVERFLOW`, `PRICE_IMPACT`, `WITHDRAWAL_TOO_SOON`,
and `HALTED`. `errors.CodeOf` extracts the code, so a client branches on the code
and a person still reads the detail. The arithmetic helpers report `OVERFLOW`,
the guards that the market policy raises report `HALTED`, and a swap past its
engine limit reports `PRICE_IMPACT`, which is the selector of the source hook.

The following selection of events uses string attributes. Use the emitting
realm as well as the event name, since several realms emit `ProceedsClaimed`.

| Event | Emitted by | Attributes |
| --- | --- | --- |
| `Created` | `pamm` | `marketId`, `noId`, `creator`, `resolver`, `collateral`, `close` |
| `Created` | `pm` | `marketId`, `noId`, `creator`, `resolver` |
| `Closed` | `pamm` | `marketId`, `closedAt`, `by` |
| `Resolved` | `pamm` | `marketId`, `outcome` |
| `Split` | `pamm` | `to`, `marketId`, `shares`, `used` |
| `Merged` | `pamm` | `to`, `marketId`, `merged`, `collateralOut` |
| `Bought` | `pamm` | `to`, `id`, `amount` |
| `Bought`, `Sold` | `pm` | `to`, `id`, `amount` |
| `TreasurySet` | `router` | `treasury` |
| `MintAndVault` | `router` | `marketId`, `user`, `keepYes`, `shares`, `vaultShares` (direct mint); `marketId`, `user`, `isYes`, `shares` (buy fallback) |
| `MintAndSellOther` | `router` | `marketId`, `user`, `keepYes`, `collateralIn`, `collateralRecovered` |
| `BudgetFunded` | `router` | `marketId`, `amount` |
| `VaultWinningSharesRedeemed` | `router` | `marketId`, `outcome`, `shares`, `payout` |
| `ProceedsClaimed` | `router` | `marketId`, `user`, `amount` |
| `VaultDeposit` | `router` | `marketId`, `user`, `isYes`, `shares` |
| `VaultWithdraw` | `router` | `marketId`, `user`, `isYes`, `vaultShares`, `shares` |
| `VaultPositionClosed` | `router` | `marketId`, `user`, `yesScore`, `noScore` (final scores in 10^-36 share-seconds, no payout) |
| `BudgetFrozen` | `router` | `marketId`, `priceBps`, `yesPot`, `noPot`, `unallocated` |
| `BudgetSettled` | `router` | `marketId`, `distributed`, `sharesMerged` (always zero) |
| `MarketFinalized` | `router` | `marketId`, `toDAO` (one terminal transition) |
| `FinalizeSwept` | `router` | `marketId`, `redeemed`, `unallocatedBudget`, `saleDust`, `rewardResidual` |
| `LiquidityProvided` | `router` | `marketId`, `user`, `yesVault`, `noVault`, `ammLiquidity` |
| `OrderPlaced` | `pmrouter` | `orderHash`, `marketId`, `owner`, `isYes`, `isBuy`, `shares`, `collateral`, `deadline`, `partialFill` |
| `OrderFilled` | `pmrouter` | `orderHash`, `taker`, `shares`, `collateral`, `to` |
| `OrderCancelled` | `pmrouter` | `orderHash`, `owner` |
| `ProceedsClaimed` | `pmrouter` | `orderHash`, `to`, `shares`, `collateral` |
| `OrdersRouted` | `pmrouter` | `marketId`, `isYes`, `isBuy`, `fills`, `scanned`, `stop` |
| `OrdersPruned` | `pmrouter` | `marketId`, `isYes`, `isBuy`, `count` |
| `AskFilled`, `BidFilled` | `orderbook` | `marketId`, `priceBps`, `shares`, `collateral`; direct fills also emit `user` |
| `ProceedsClaimed` | `orderbook` | `user`, `marketId`, `priceBps`, `collateral` |
| `Updated` | `gaspm` | `value` |
| `StorageMarketResolved` | `resolver` | `marketId`, `blockNumber`, `value`, `outcome` |
| `TwapMarketResolved` | `resolver` | `marketId`, `average`, `price`, `seconds`, `outcome` |

## Behaviors that are not reproduced

1. ERC20 collateral. `PAMM.sol` accepts any ERC20 through `transferFrom`. The
   port accepts native denoms and realm issued denoms. A GRC20 adapter would
   require the token realm to expose a transfer entry point that this repository
   does not own.
2. Permit and permitDAI. EIP-2612 and DAI style permits have no Gno equivalent.
   The share ledger keeps `Approve` and `SetOperator`, and a user authorizes a
   realm once.
3. The WSTETH and ZSTETH hooks of `PM.sol`. Parimutuel markets hold `ugnot` and
   do not wrap it.
4. The Foundry fuzzers. Gno has no native fuzzer, so the property tests drive a
   deterministic generator over hundreds of iterations per property. The
   properties and the input ranges match the Solidity suite.
5. The gas snapshot. Gas is not comparable between the two virtual machines, and
   the repository does not publish one.
6. The `staticcall` oracle reads. A Gno realm cannot execute a foreign contract,
   so the resolver evaluates signed reports for the condition types of the source,
   which the Oracle section describes. The proof path that the port adds reads
   foreign state without executing it, but it settles on a storage slot or a price
   average rather than on an arbitrary function call, so it extends the source
   instead of reproducing it.
7. ERC6909 display metadata. `name`, `symbol`, `tokenURI`, and `supportsInterface`
   have no consumer in a realm, so the share ledger does not implement them. A
   client reads the description from the market realm and the supply from the
   ledger.
8. `ZAMM` `coin`, `lockup`, `unlock`, and the swap callback. The first three serve
   the vesting product that the AMM also powers and have no market meaning here.
   The callback path is replaced by a recipient parameter on every swap entry
   point, which reaches the same result without a foreign call.
9. Transient storage. Gno has no equivalent, and the accounting that depended on
   it is call local in each realm, which is what the hook and router sections
   describe.

## End to end verification

Two levels of verification were run.

1. `gno test ./...` compiles every package and realm and runs 662 test functions
   across seventeen packages. The suite exercises crossing realm calls, the banker,
   blocked realm panics, and state persistence, which is the same execution
   engine a live chain uses.
2. A local `gnodev` node loaded the workspace and served `vm/qeval` for
   `Render("")` on all ten realms, and for a live verification through
   `r/gaze/stateoracle.VerifyHex` with a proof that was fetched minutes earlier.
   `tools/demo_state_oracle.sh` also sends `gnokey maketx run` transactions to
   the node that submit headers and settle a storage market and two average
   markets from live proofs, and the market realm of the node then lists the
   three resolved markets. The packages therefore deploy, execute, and keep
   state in a node, not only in the test harness.

The commands are:

```
cd contribs/gnodev && go build -o gnodev .
cd /path/to/gaze && gnodev local --no-web .
```

followed by an `abci_query` call to `vm/qeval` with data
`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm.Render("")`. `tools/demo_state_oracle.sh` runs the whole
path, including the node queries, and `docs/DEMO.md` records its output.

## Test notes

`gno test` keeps realm storage between test functions in one package while it
resets bank balances. Every test therefore clears the market registry of its own
package first and funds its own coins in the same function. The negative tests
use the test builtin `revive`, because a panic that crosses a realm boundary is
transaction fatal and cannot be caught by `defer` and `recover`.

Every test function starts at the same block time and height, and
`testing.SkipHeights` advances five seconds per block. A test that needs times
past 2^32 seconds sets the block time with `testing.SetContext`. Vault tests
advance simulated time to establish a price history and seed both reserves
when a vault trade is expected. The real node check does not shorten a clock
or use production test hooks.

A test function always runs with the storage of its own package.
`testing.SetRealm` changes only the caller that later crossing calls see, and
only for the function that calls it, so a helper that sets the realm and
returns has no effect on its caller. A check that must run in another realm is
a file test with its own package path, such as
`r/gaze/amm/foreign_realm_filetest.gno`.

`gno test` runs the `init` of every package without a signer
(`gnovm/pkg/test` loads packages with an empty origin caller). Each realm with an
administrator has an `admin_test.gno` whose `init` calls
`testing.SetOriginCaller(alice())`. gno runs init functions in file name order,
so the realm's own `init` then records alice as the deployer. An imported package
keeps the empty signer, and only the state oracle needs an administrator from
another package's tests. Its `init` therefore gives the role to the realm's own
address when there is no signer, which never happens on chain, and the resolver
tests and the live demo act as that address.
