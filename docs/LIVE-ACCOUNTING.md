# Exact vault accounting and ownership events

This integration adds current receivable attribution, bounded maker pagination, and emitted ownership information. It keeps the existing combined vault payout and product/sum, share-time, reward, cooldown, and rounding calculations. It does not reconstruct previously unclassified credits or store transaction history inside a realm.

## Current vault receivables

`router.FrontendPositionJSON(marketId, account)` now includes:

| Field | Meaning |
| --- | --- |
| `accountingComplete` | Whether both sides' pending collateral has known attribution. |
| `accountingReason` | `null` when complete; otherwise `legacy_pending_collateral_not_attributed`. |
| `saleProceedsRaw` | Unpaid proceeds from selling deposited outcome inventory, as a canonical decimal string. |
| `rewardsRaw` | Unpaid funded incentive rewards, including the exact reward preview from the close onward. |
| `claimableRaw` | The existing combined payout amount. Cooldown can still prevent payment. |

For complete accounting:

```text
claimableRaw = saleProceedsRaw + rewardsRaw
```

Sale proceeds are part of the depositor's position, not all investment yield. These fields report current unpaid amounts. They are not lifetime income, trading cost basis, or historical profit.

`router.FrontendVaultAccountingJSON(marketId, account)` returns schema version `1`, the same total fields, and `yes` / `no` objects. Each side has `accountingComplete`, `claimableRaw`, `saleProceedsRaw`, and `rewardsRaw`. Side totals reconcile with the combined amount. The response also includes `cooldownRemaining`, `unlockAt`, `observedHeight`, `observedAt`, and `timeBasis: "query-context"`.

A valid PAMM market without a router vault returns exact zero receivables and cooldown. An invalid market id is rejected.

### How attribution works

The existing `sideStake.pending` remains the authoritative combined payment. A separate `pendingRewards` component records each credit from the funded incentive pot when that credit enters `pending`. Moving accrued sale gains into pending does not change the reward component. A withdrawal can realize a reward without paying it; the pending reward remains separately visible until the combined claim pays it.

For each side:

```text
sale proceeds = pending - pending rewards + unpaid sale gain
rewards       = pending rewards + unrealized funded reward
```

A successful `ClaimProceeds` drains both sides and clears their pending attribution together. Repeating a claim cannot display or pay a previously paid reward again. Reads do not settle deposits, advance scores, freeze a budget, or change a balance.

If nonempty legacy pending collateral lacks an attribution field, the affected side is explicitly incomplete. The total remains exact, while its sale/reward categories are `null`. If either side is incomplete, the combined categories are also `null`; the other side can still expose its known categories. The ordinary combined claim remains available after cooldown. Once that unknown amount is paid, later credits can be attributed exactly. No historical classification is guessed.

## Historical state limitation of the pinned runtime

On Gno revision `9956370d367859acac54491ab8b6a57022ed8662`, an RPC query height does **not** establish historical VM object state. The application mounts a versioned/authenticated main store and a separate unversioned base store. VM object loads read the latter's current bytes, even when the query selects an older main-store version. The query context also uses the latest block header. A native history run exposed this directly: a query bound to an earlier verified block returned a vault clock from a later mutation.

The relevant pinned source is `gno.land/pkg/gnoland/app.go` (`NewApp` store mounts), `tm2/pkg/store/dbadapter/store.go` (`LoadVersion`, `Commit`, and `LastCommitID`), `gnovm/pkg/gnolang/store.go` (`defaultStore.loadObjectSafe` and `SetObject`), `gno.land/pkg/sdk/vm/keeper.go` (`newGnoTransactionStore` and `withQueryEvalMachine`), and `tm2/pkg/sdk/baseapp.go` (`handleQueryCustom`). This finding is specific to the tested revision; another deployed runtime requires its own verification.

History consumers therefore replay **committed successful execution events from the deployment's start**, preserving their block, transaction and emitting-realm identities. They reconstruct shares, pooled maker ownership, vault product/sum accounting and committed prices from the bounded events below. They reconcile the replay against **current** public views. An old-height `vm/qeval_json` response must never be used as an old financial snapshot on this runtime. Missing event coverage is reported as incomplete; no current balance is backdated.

`router.FrontendVaultAccountingAtJSON(marketId, account, blockTime)` remains a bounded explicit-observer-time view over the state actually supplied by the runtime. It returns the same schema with `timeBasis: "explicit-block-time"` and checks that the time is neither later than the query context nor earlier than the stored vault accounting clock. It does not restore earlier storage, and supplying a verified old block time does not make a current object historical. Its guard deliberately rejects incompatible state/time combinations. Before a compatible observer time reaches the close, unrealized incentives are zero; the existing close accumulator and share-time rules determine rewards after close. Consumers must not treat `observedHeight` as a proof of state history.

## Complete maker pagination

`router.FrontendBookPositionsJSON(account, after, count)` returns:

```json
{
  "schemaVersion": 1,
  "account": "<account>",
  "positions": [],
  "nextCursor": null,
  "hasMore": false,
  "observedHeight": "<query context height>",
  "observedAt": "<query context Unix time>"
}
```

`count` is between `1` and `100`. Start with an empty cursor; when `hasMore` is true, pass `nextCursor` unchanged. Stop when `hasMore` is false. The owning realm also exposes `orderbook.PositionsPageOf` as a typed view.

Each position retains the existing frontend shape: `marketId`, `isYes`, `isBid`, `priceBps`, `poolId`, `unitsRaw`, `remainingRaw`, and `claimableRaw`. For an ask, remaining is outcome shares and claimable is collateral. For a bid, remaining is collateral and claimable is acquired outcome shares. Depleted positions can retain payouts from an earlier pool cycle.

The page visits at most `count + 1` index records, including stale records, so a sparse page can contain fewer than `count` positions while still providing another cursor. Fetch all pages from current state, record the observed height range, and refresh if state changes during pagination. On the pinned runtime, fixing an RPC height cannot make multiple calls an immutable realm-state snapshot. The old inline `FrontendPositionJSON.book` remains bounded by the first hundred global records and signals `bookTruncated`; it cannot establish a complete portfolio when truncated.

## Trusted execution events

Consumers authenticate the emitting realm from the deployment manifest. Event names alone are insufficient. Events are emitted on successful state changes and are reverted with a failed transaction.

| Emitting realm | Events | Added attribution |
| --- | --- | --- |
| `shares` | `ShareMint`, `ShareBurn`, `ShareTransfer` | `version="1"`, `tokenId`, exact decimal `amount`, `operator`, `operatorPath`, and applicable `from` / `to`. Zero amounts and no-op transfers emit nothing. |
| `pamm` | `Split`, `Merged`, `Bought`, `Claimed` | `schemaVersion="1"`, `caller`, and `recipient`; existing economic fields remain. `Claimed` also includes `isYes`, `tokenId`, `grossRaw`, and `feeRaw`. |
| `orderbook` | Deposit, fill, claim, withdraw, exit, and migration events | `schemaVersion="1"`, `caller`, `recipient`, `isYes`, `isBid`, and stable `poolId`. Migration adds `newPoolId`. Existing `PositionMigrated.from` and `.to` still mean old/new prices. |
| `router` | `VaultDeposit` | Source `caller`, `recipient`, and `source="wallet"` or `"mint"`, in addition to selected side and exact deposited shares. |
| `router` | `VaultWithdraw` | Owner `caller`, actual `recipient`, side, requested amount, and actual returned shares. |
| `router` | `MintAndVault`, `LiquidityProvided`, `MintAndSellOther` | Payer `caller` and actual `recipient`, alongside existing actual amounts. |
| `router` | `ProceedsClaimed` | Owner, recipient, actual total, completeness, and exact aggregate/per-side sale and reward amounts. |

The combined router claim includes `saleProceedsRaw`, `rewardsRaw`, `yesSaleProceedsRaw`, `noSaleProceedsRaw`, `yesRewardsRaw`, and `noRewardsRaw` when attribution is complete. Legacy unknown claims include their exact total and reason, without invented category amounts.

Central share movements identify supply and custody changes. A move into a protocol realm is not automatically a transfer of beneficial ownership; use `operatorPath` and the enclosing action's owner/recipient information. In particular, mint-funded `VaultDeposit` is part of the enclosing mint transaction, not a second gift. Native bank events remain the source of actual coin movement. Indexing requires complete successful transaction results and the bounded accounting checkpoints below; these events do not backfill events absent from older deployments.

## Bounded bookkeeping checkpoints

The following events have `version="1"`. They emit a fixed number of scalar values, at most two changed scale entries and at most two directly affected maker owners. They never iterate holders or append transaction history to on-chain state. An external index retains earlier scale/cycle entries as needed. All numeric values inside JSON attributes are canonical decimal strings; flags inside JSON are booleans.

| Event | Trusted realm | Replay data |
| --- | --- | --- |
| `VaultAccountingSnapshot` | router | `marketId`, `poolId`, `feeId`, plus `budget`, `yes`, and `no` JSON attributes. |
| `VaultPositionSnapshot` | router | `marketId`, `owner`, `exists`, `lastDeposit`, `cooldown`, and both raw stake JSON objects (or `null` after the position is removed). |
| `BookAccountingSnapshot` | orderbook | `poolId`, `marketId`, `isYes`, `isBid`, `priceBps`, and `level` / `live` accounting JSON. |
| `BookCycleSnapshot` | orderbook | `poolId`, `cycle`, and a `state` JSON delta when a segment folds or a cycle ends. |
| `BookPositionSnapshot` | orderbook | `poolId`, market/side/kind, `owner`, and the raw `state` JSON of each directly affected existing position. |
| `PoolSnapshot` | amm | Committed reserves, market orientation, YES spot/probability and accumulator inputs after registration, lifecycle updates, liquidity changes, or swaps. |

Vault `budget` contains `amount`, `start`, `last`, `priced`, `baseline`, `frozen`, `priceBps`, and `allocated`. Each side contains `total`, `product`, `scale`, `collateral`, `deposits`, `unowned`, `ownedTime`, `awarded`, `pot`, `credited`, `released`, `participants`, `resetIndices`, `indices`, and `award`. An index entry is `{scale,sum,time}`. The award is `{pot,exposure,dt}` from the actual award read at that checkpoint. A stake contains `amount`, `product`, `sum`, `time`, `scale`, `pending`, nullable `pendingRewards`, `claimed`, `score`, and `realized`.

Merge emitted vault indices into the saved side's index map. When `resetIndices` is true, clear that map first: the last recorded deposit left and the side restarted its product/sum/time indices. A sale emits both the current scale and the pre-sale scale if it rescaled, so a passive holder's old sale gain is retained. Clock synchronization emits the current time index before ownership changes; the completed mutation then emits the final global and directly affected owner state. A removed owner is explicitly emitted as `exists=false`.

Book `level` contains `inventory`, `earned`, `claimed`, `cycle`, `remainder`, `providers`, `credited`, `reservedInventory`, and `reservedPayout`. Cycle `live` / `state` contains `scale`, `product`, `segmentDepth`, `segmentEarned`, `earned`, and `indices:[{scale,sum}]`. Merge cycle indices by pool and cycle; retain an ended cycle while a known dormant owner still references it. A fold emits its specifically changed old scale in addition to the new current scale. A filled cycle emits its final state before the next cycle replaces it. The position state is `amount`, `product`, `sum`, `scale`, `cycle`, `taken`, `accrued`, and `paid`. A zero-whole-unit claim can still settle accounting; it emits checkpoints even when no economic payout event is needed.

`PoolSnapshot` includes `poolId`, `marketId`, `id0`, `id1`, `feeId`, `yesIsToken0`, `active`, `liquid`, `reserve0`, `reserve1`, `supply`, `spotYesBps`, `yesProbability`, `probabilityScale`, `yesCumulative`, `lastTime`, `cumulativeAtClose`, `close`, `resolved`, `observedAt`, and `observedHeight`. `probabilityScale` is `1000000000000000000`. Empty liquidity has `liquid=false` and must not produce a chart price. The accumulator and last stored probability let a reader extend idle time to the close without querying earlier realm storage; a checkpoint after close also supplies the exact close accumulator. The vault's `poolId` selects its registered price lane. Readers preserve the current frontend contract: without that explicit router lane, the mark remains unavailable; the first observed AMM pool alone does not establish the market's canonical fee registry. Fee identifiers are optional display metadata: a legacy identifier longer than the native 4,096-byte attribute limit is omitted with `feeIdOmitted="true"`, rather than making that pool unusable. The exact pool hash remains present.

The event payload tests cover changed-scale retention, side resets, dormant cycle payouts, YES orientation, idle-time close accumulation, and the native 4,096-byte per-attribute limit with maximal uint256 values. Native replay must additionally reconcile the reconstructed current positions and collateral with the public APIs before coverage is accepted.

## Real elapsed-time acceptance

After starting the pinned persistent node and running `seed.py`, run:

```sh
python tools/live-devnet/mature_vault.py --rpc http://127.0.0.1:26657
```

This initializes an isolated market and a second disposable account, deposits both outcomes, funds incentives, and confirms that early withdrawal and claim fail on chain. It writes `checkpoint.json` and raw RPC/CLI evidence, then exits with status **3** while a time gate remains. Run the same command later to resume, or add `--watch` to poll at intervals no longer than 60 seconds.

After at least 1,800 seconds of both wall time and block time, it executes buys against qualified YES and NO vault inventory and reconciles the actual route receipts. It closes the market and verifies that funded rewards remain distinct from sale proceeds. After the real withdrawal cooldown, it withdraws both sides, pays the combined claim to the distinct recipient, verifies the event's per-side categories and exact recipient coin increase, and independently queries both final outcome balances with `gnokey`.

Use a separate output directory with `--cooldown late` for the 24-hour rule:

```sh
python tools/live-devnet/mature_vault.py --cooldown late \
  --output build/live/mature-vault-late --watch
```

The runner validates the deployment anchor and source digest on every resume. One runner can hold a checkpoint at a time. It records action intent before signing and stores the transaction hash before verification. Included signed fees are decoded from hash-bound transaction bytes; native storage charges and refunds are saved separately. A timeout without a recoverable hash remains unknown and is never automatically resubmitted. Inspect the saved log and chain state before resolving an ambiguous submission. It does not accelerate clocks, skip heights, or claim that a pending run passed.

The production test runner defaults to one fresh process per package to release VM caches between modules. `GNO_TEST_JOBS` can select `1` through `16` concurrent package processes; CI may explicitly raise concurrency. The default Go GC target is `768MiB` per process unless `GOMEMLIMIT` is already set. The normal protocol suite and the deterministic elapsed-time runner prove different things: simulated test time covers invariants, while only a completed real-time checkpoint proves the elapsed-node scenarios.

## Recorded final-source validation

The evidence file `docs/evidence/2026-12-14-vault-accounting.json` binds the protocol results to production source digest `d6c02366e5b4bd00e0e24ebb25871b64b34927b6e54edc9025b124be21fd80f7` and Gno revision `9956370d367859acac54491ab8b6a57022ed8662`. All 17 protocol packages and four pinned dependency packages pass in fresh processes. The no-test proof-data module is reported separately. Thirteen Python verifier/elapsed-run guard tests pass. The event golden preserves all 20 previous economic/share events and adds 14 bounded checkpoints.

A fresh native deployment of the same source then indexed 43 transactions across three markets and three disposable accounts. Five reconstructed positions matched current wallet, maker, vault and collateral reads. One closed fixture independently exposed 1,000,000 raw funded rewards, split as 200,000 on YES and 800,000 on NO, with zero sale proceeds for that position; the categories were not inferred from a total. The index covered through height 90, and reconciliation checked through height 92 with no intervening transactions. The full frontend-side report is `docs/evidence/native-history-2026-12-14.json` in `junhoyeo/gazeprotocol-frontend`; the protocol evidence retains source binding and the reconciled amounts.

The same native run directly reproduced the historical-query limitation: a height-3 query returned current reserves and a height-92 context, while the committed height-3 pool event preserved the original balanced reserves. This supports using event-derived history and current reconciliation on the tested runtime. The read-only deployment preflight passed its eleven representative local checks, including real native simulation and RPC/history CORS. It does not establish browser-wallet acceptance or Onyx deployment.

The timed-vault runner also initialized on this final source, verified both deposits and the exact six-hour unlock, and observed included early withdrawal and claim transactions failing on the on-chain cooldown. Its retained checkpoint is `complete=false`, phase `history-window`; qualified sales and elapsed six-hour/twenty-four-hour withdrawal/claim acceptance remain incomplete. No clock manipulation or simulated wait is counted as that acceptance.
