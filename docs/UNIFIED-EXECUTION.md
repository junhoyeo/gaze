# Unified execution and the v3 rollout

**Source and local rehearsal only.** This change does not upgrade Onyx v2, move
assets, publish packages, or authorize a public transaction. The proposed
`v3` namespace is not a statement that those paths are available. See
[Onyx readiness](LIVE-ONYX-READINESS.md) for the earlier deployment evidence.

## What a trade does

`router.QuoteBuyUnifiedJSON` and `router.QuoteSellUnifiedJSON` price the
`BuyUnified` and `SellUnified` entry points. Use the same side, account,
recipient, amount, book limit, deadline and (for a buy) mint policy throughout.
Choose a minimum for the **whole** trade before signing. The legacy policy and
sweep functions retain their pooled-only book behavior.

* The book limit is a ceiling for asks or floor for bids, in basis points.
  Use 1–9,999 to sweep. Values outside this range skip both books. It does not
  constrain subsequent venues. The router compares posted collateral/share
  ratios, not rounded display prices or the effective price of a tiny invoice.
  Cheapest asks or highest bids go first. The pooled level wins an exact tie;
  individual orders at the same price use FIFO. Skip expired orders, dust and
  all-or-nothing orders that do not fit.
* The router considers at most 16 pooled levels and 32 individual listings
  (including expired entries), with at most eight fills combined. Each exact
  receipt must fit Gno's 4,096-byte attribute limit. The local manifest caps
  unified storage deposits at 40,000,000 ugnot, a ceiling for simulation,
  not a fee or a public deployment budget. Each book is price-sorted, so
  every unseen listing is priced no better than the last one the walk read,
  live or expired. When a scan ends with listings left, the walk stops and
  marks `bookTruncated` only if that last-read price could precede the other
  book's head **and** is within your limit, or if the eight-fill bound stops
  it while the next head is still within your limit. It then sends the
  remainder to the normal policy, not to a worse known book head. Expired or
  out-of-limit listings alone never hide a pooled level. This is not a
  guarantee of the best price across all venues. Review the quote again after
  pruning or splitting a large trade.
* Buys use vault inventory, then a usable AMM swap, then direct mint only
  when `allowVaultMint` **and** the protocol mint gate permit it. Otherwise
  unused collateral goes to the payer, not the share recipient. A direct mint
  can create a vault position. Sales use the AMM swap/merge solver after the
  bids; there is no sale-side vault or mint. An unavailable sale remainder or
  failed aggregate minimum aborts the trade. Set a finite deadline.
* `routes` separates `book` (pooled) from `orders` (individual). `bookFills`
  preserves actual selection order, nominal `priceCollateralRaw/priceSharesRaw`,
  integer `collateralRaw` and `sharesRaw`, and the order hash (empty for a
  pooled level). Sum invoices, not displayed ratios. Only a successful included
  transaction's router `TradeReceipt` establishes execution. Verify chain,
  transaction hash, emitting realm, account, recipient, market, side, amounts,
  minimum, policy, refunds and residual assets; reload positions. A quote or a
  broadcast acknowledgment is not a receipt.

## Makers and custody

Use the **same deployment's** `pmrouter`. `MakeOrder` on a bid escrows the
exact attached `ugnot`; an ask escrows shares of the selected outcome. Set
`to` to the intended owner: that account controls cancellation, replacement
and claims. A future order deadline is capped at market close. It stops being
fillable after that deadline or when trading closes. Check `IsOrderActive`;
raw `Active` alone is not enough.

`ReplaceOrder` requires an active order and its owner. Its final argument,
`expectedEscrow`, binds the observed remaining ugnot on a bid or raw shares
on an ask. If a fill changes escrow, refresh and review a new order rather
than spending a different amount. Supply the full new
size and collateral, not an increment. It preserves market, outcome and side,
loses FIFO priority and gets a new hash. For a bid send only the positive
difference over **remaining** escrow. For an ask the share difference moves
instead. Excess escrow is returned. Re-read after concurrent fills. Earlier
proceeds stay under the old hash. `CancelOrder` returns remaining escrow,
including after expiry; `ClaimProceeds` separately pays acquired shares or
collateral. `PruneExpiredOrders` removes index entries only, in pages of at
most 100. It neither refunds nor claims. `FrontendOrdersJSON` pages account
history newest first (optional market ID, limit 1–100); keep closed rows
with proceeds. `FrontendDepthJSON` is indicative, not a routing plan. Pooled
positions remain separate. See [gnoweb markets](GNOWEB-MARKETS.md).

The trusted paths in `shares` are part of the custody boundary. `Move` from
an authorized custodian does not require an ERC-style allowance. Do **not**
request blanket operator approvals or grant an adapter access to v2 assets.
A new router path is not the old router: v2 `shares`, `orderbook`, `pamm`
and `pmrouter` bind privileged operations to their own paths. Neither a
matching user, an operator approval nor a forwarded origin makes a different
realm the previous caller. Use direct wallet calls for funded entries; never
attach extra coins to a zero-payment action. A direct wallet call to an ask
`MakeOrder`, `CancelOrder` or `ClaimProceeds` that carries coins aborts, so
nothing is stranded in `pmrouter`. This restricts coins, not callers: a realm
that owns an order can still cancel and claim it. The router pays each venue
its invoice on buys and supplies held shares on sales. The venue routing methods
check the previous realm against `shares.RouterPath`. Do not invoke them from
wallets. The gnoweb presentation realm should never hold trade funds.

## Registration and existing markets

| Market | Safe action |
| --- | --- |
| Existing Onyx v2 | Keep the v2 manifest, wallet paths, settlement and exit interfaces. Do not call a v3 registration method with a v2 ID. Registration in an old individual book cannot add unified execution to a deployed v2 router. |
| New v3 router market | Use `router.BootstrapMarket` with an explicit valid pool fee ID. Both seeded and unseeded creation call `pmrouter.RegisterFromRouter` in the same transaction. Only the canonical router can perform this first registration. A failure rolls back the bootstrap. |
| Already bootstrapped in the **same** compatible deployment | Check `router.IsBootstrapped`, `pamm.TradingOpen`, the exact YES/NO IDs, resolver, close and pool. Read `pmrouter.IsRegistered` **before** relying on `FeeIdOf`: absence can return the default `"30"`. If registered and fees agree, do nothing. If absent, only the verified `pmrouter.Admin()` may directly call `Register(marketId, router.FeeIdOf(marketId))` with no funds, after separate approval. Re-read registration and both fees. Stop on mismatch: admin registration can overwrite a tier. |
| PAMM-only market | Registration does not initialize router vaults, budgets, or checkpoints. Do not advertise it as a unified market. |

Do not scan history or bulk-register by default. Review one exact market at
a time. To offer the same question on v3, independently verify the new
resolver and settlement conditions, create a new market and seed it with new
funds. Even identical textual IDs refer to separate state. Key balances,
orders, receipts, caches and links by chain **and** deployment. Users manage
v2 escrow, claims, vault positions and shares on v2. There is no bridge or
implicit transfer of remaining collateral, approvals, LP shares or orders.

## Rehearse locally

From the protocol root, with Python 3.11+ and the pinned toolchain built by
`bash tools/live-devnet/build.sh`:

```sh
python3 -m unittest discover -s tools/live-devnet -p 'test_stage_unified.py' -v
python3 tools/live-devnet/stage_unified.py build/unified-v3
```

Use a **new** directory each time. Staging produces seven libraries and eleven
realms under the existing deployer's `/gaze/v3/` module paths, including a
fresh state oracle and the markets presentation realm. It rewrites module
paths, imports, path constants and gnoweb roots together. It omits test files
and the `mpt/proofs` replay fixtures. The printed dependency order assumes the
external `nt/avl/v0` and `onbloc/uint256/v0` packages are already available.
This source digest covers production `.gno` bytes and relative paths, not
compiler binaries, package metadata, external dependencies, roles or state.

In another shell, start a disposable local node **from the staged workspace**
so that the workspace loader cannot substitute unversioned packages:

```sh
repo="$PWD"
export GNOROOT="$(python3 -c 'import json; print(json.load(open("build/live/toolchain.json"))["source"])')"
export GNOHOME="$(mktemp -d)"
cd build/unified-v3
"$repo/build/live/bin/gnodev" local --no-web --no-watch -unsafe-api=false \
  -empty-blocks -chain-id gaze-local -node-rpc-listener 127.0.0.1:26659 "$PWD"
```

From the protocol root, with the **same revision**, verify the node:

```sh
python3 tools/live-devnet/stage_unified.py build/unified-check --check-port 26659
```

This stages a fresh copy, checks `gaze-local`, `FrontendVersionJSON`, required
`vm/qfuncs` names and every staged package's served `.gno` set and bytes, and
saves read evidence under `build/unified-check/evidence/`. After a local
bootstrap, repeat with another output directory and `--market <64-hex-YES-ID>`
to also require an open, bootstrapped market with matching registration and
fee. Without `--market` **no market is verified**. These are latest-state
reads, not an atomic snapshot or a public readiness certificate. Stop the
node when finished. This tool does not use keys, deploy, sign or broadcast.
The regular native lifecycle uses the unversioned local workspace, not v3.

## Public release gates and rollback

1. Obtain explicit approval for the chain, package owner, reviewed source
   revision, namespace, custodial code, role recipients, deployment fees,
   storage deposits and separate liquidity budget. No approval is implied by
   staging. Confirm `onyx-1`, synced height and block hash independently. Check
   every proposed path under `gno.land/{p,r}/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/`
   for ownership, availability and publication requirements. Stop on a
   collision, unknown response, unauthorized signer or incompatible runtime.
2. Run protocol, native lifecycle, frontend and staged-package checks on the
   exact revision. Verify external dependencies, target runtime compatibility,
   per-package size and gas/storage costs. Rehearse signed mixed fills, stale
   minimum rollback, both maker sides, replacement, cancellation, expiry,
   claims, refunds, vault and settlement exits with disposable local accounts.
   Include bounded worst cases, not just an empty-book trade.
3. Only after approval, publish in dependency order. Verify inclusion and
   served files before dependents. Confirm the deployer-derived roles:
   `pmrouter.Admin`, `router.Treasury`, `pamm.FeeAdmin`, and `Owner` on
   `resolver`, `gaspm`, `stateoracle`. Separately authorize and verify any
   transfers. A new oracle has no inherited relayers, quorum or headers:
   validate the exact trust policy and settlement path before opening a
   dependent market. Do not copy a v2 resolver address blindly.
4. Repeat source, signature and market checks against the actual public node.
   Require `gauge-live-v1`, schema 1, correct chain, `ugnot`, six decimals,
   `unifiedExecution: true` and `pmrouterPath` equal to the reviewed manifest's
   `realms.pmrouter`. Check callable signatures, quotes, simulations, measured
   gas budgets and approved canary receipts before publishing a new, separately
   anchored frontend manifest. Keep a v2 entry point. Missing capabilities,
   mismatched paths, stale evidence or an absent receipt are not success;
   never retry a signed action on a different deployment.
5. If a gate fails, stop publication and new funding. Restore the previous
   frontend manifest and links, keep v3 recovery interfaces available for
   existing positions, and reconcile exact hashes before any retry. Preserve
   evidence, continue required resolution and withdrawals, and notify makers
   to cancel and claim on the original deployment. A frontend rollback does
   not pause public contracts or undo transactions. Treat a partially published
   namespace as occupied; review a fresh version for code corrections.
