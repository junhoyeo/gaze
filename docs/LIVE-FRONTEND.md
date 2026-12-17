# Live frontend integration contract, version 1

This change supplies the protocol side of Gaze's separate Live mode and the
corrected routing model for the directional trading specification.
It adds an explicit execution policy, coherent primitive quotes, actual route
receipts, bounded browser reads and repeatable local-node tooling.

The [Live frontend](https://github.com/junhoyeo/gazeprotocol-frontend) reads the
[Onyx v2 deployment](LIVE-ONYX-READINESS.md) without a wallet. The original
unversioned router predates this API. The browser ABI identifier remains
`gauge-live-v1`; it is a version identifier, not a module path. Local tools
read the module names from `gnomod.toml`.

The native CLI round trip and the browser tests with a test wallet are separate
from personal Adena acceptance. For that check, buy YES, sell part of the
position, reload and compare the result with independent balance queries.

## Product and execution policy

On a verified unified deployment, `FrontendVersionJSON()` advertises
`unifiedExecution: true` and `pmrouterPath` matching the deployment manifest.
Use `BuyUnified` and `SellUnified` (same argument lists as `BuyWithPolicy` and
`SellWithSweep` below), and their `QuoteBuyUnifiedJSON` and `QuoteSellUnifiedJSON`
views. They use a single bounded book walk across both venues. See
[unified execution](UNIFIED-EXECUTION.md) for limits, registration and custody.
Never substitute a different realm for an older deployment's router.

On Onyx v2, **Trade** calls `BuyWithPolicy` with `allowVaultMint=false`. A book or vault fill
delivers the selected shares, an AMM route exchanges the opposite split leg,
and unused collateral refunds to the payer. The protocol cannot silently leave
an opposite vault position when this flag is false.

**Buy + vault** calls `MintAndVaultWithDeadline`. It explicitly splits the whole
input, sends the selected shares to the recipient's wallet and deposits the
opposite shares into that recipient's vault. This produces exposure to both
outcomes. The opposite inventory and its later sale proceeds belong to that
recipient; the proceeds are not all yield.

`allowVaultMint=true` on a routed buy permits fallback after other venues. It
does not force a vault deposit. An interface using this policy must explain
that distinction before signing.

The v2 buy priority is pooled orderbook → qualified vault → usable AMM →
permitted eligible mint → refund. `pmrouter` is a separate book and is not
swept. This is a priority router, not a global allocation optimizer. If the AMM
is usable, it consumes the entire remainder, so it cannot also leave a mint
allocation in that same buy.

The book limit applies only to book prices. The aggregate minimum protects
total acquired shares across all venues. A zero or out-of-range book limit
skips that book, preserving the existing router convention. Mint eligibility
still checks inventory before the proposed mint, after any vault fill; it
does not enforce a post-mint 2:1 inventory bound.

## Native wallet ABI

Every listed argument is primitive and can be supplied as a positional string
in `/vm.m_call`; omit the implicit `cur realm`. Amounts accepted by existing
write APIs remain nonnegative `int64`, at most `9223372036854775807`. All raw
quantities in JSON views are canonical decimal strings. Do not convert them
through JavaScript `Number`.

```gno
BuyWithPolicy(cur realm, marketId string, buyYes bool,
    collateralIn, minSharesOut, maxPriceBps int64, to address,
    allowVaultMint bool, deadline int64)

MintAndVaultWithDeadline(cur realm, marketId string, collateralIn int64,
    keepYes bool, to address, deadline int64)

SellWithSweep(cur realm, marketId string, sellYes bool,
    sharesIn, minOut, minPriceBps int64, to address, deadline int64)
```

Buy and mint calls attach exactly `collateralIn` `ugnot`. Sell attaches no
collateral. The new policy buy, explicit mint and new quote APIs require a
positive deadline that has not passed. Existing legacy entry points retain
their zero-deadline behavior. Native storage `max_deposit` is a coin string,
for example `100000000ugnot`, separate from the trade's attached collateral.

The legacy `Buy`, `BuyWithSweep` and `MintAndVault` remain source-compatible.
The first two reuse the execution helpers with mint permitted, preserving
existing callers. A Live client must deliberately select the new policy ABI.

## JSON quotes and actual receipts

```gno
QuoteBuyWithPolicyJSON(marketId string, buyYes bool,
    collateralIn, maxPriceBps int64, account, to address,
    allowVaultMint bool, deadline int64) string

QuoteMintAndVaultJSON(marketId string, collateralIn int64,
    keepYes bool, account, to address, deadline int64) string

QuoteSellWithPolicyJSON(marketId string, sellYes bool,
    sharesIn, minPriceBps int64, account, to address, deadline int64) string
```

Quotes evaluate the same book invoicing, vault window/depth/rounding rules,
AMM price-impact ceiling, mint gate and recipient restriction as execution.
They do not mutate state or count mint shares when the policy forbids mint.
They are observations of the current state, not reservations.

Successful policy buys, explicit deadline mint-and-vault, and existing
`SellWithSweep` emit `TradeReceipt` from `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router`. Its `receipt`
attribute is the versioned JSON string. Receipts contain allocations captured
while execution runs. No unbounded on-chain receipt history is introduced.
Recover the receipt from the exact successful transaction's events; a prior
quote, synchronous broadcast response or unrelated later event is insufficient.

| Field | Meaning |
| --- | --- |
| `schemaVersion` | Integer `1`; reject unsupported versions |
| `kind` | `quote` or `receipt` |
| `action` | `buy`, `mint-vault` or `sell` |
| `marketId`, `account`, `recipient` | Market, payer/seller, recipient |
| `buyYes` | Selected outcome; also names the outcome being sold |
| `allowVaultMint` | Explicit policy, true for deterministic mint-and-vault |
| `inputRaw` | Buy collateral, or selected shares requested for a sell |
| `minimumOutputRaw` | Actual submitted minimum; quote buys/sells use zero before client slippage selection |
| `desiredSharesRaw`, `oppositeVaultSharesRaw`, `refundRaw` | Actual or expected buy position and payer refund |
| `routes` | Venue `book`, `vault`, `amm`, `mint`, plus `orders` for unified trades, with `collateralRaw` and `sharesRaw` |
| `bookFills`, `bookTruncated` | Unified only: ordered invoices with the posted ratio and order hash (empty for pooled), and whether the bounded walk stopped early |
| `deadline`, `observedHeight`, `observedAt` | Decimal strings; Unix seconds for times |
| `bookLimitBps`, `feeBps`, `resolverFeeBps` | Bounded integer basis-point values |
| `feesRaw` | `null`; no invented aggregate collateral fee breakdown |
| `chainFeesExcluded` | Always true; gas and storage charges belong to transaction accounting |
| `unavailableReasons` | Known evaluated-route reasons, not guesses about untouched venues |
| `vault` | Opposite side/shares, previous unlock, expected/actual unlock, cooldown and extension flag |

A halted-pool sentinel is represented as `feeBps: null`, including market lists and non-AMM routes. AMM `feeBps` describes the pool's observed fee, which is already included in
its output calculation. It is not another collateral deduction to subtract
from the displayed acquired shares. Resolver fees affect winning redemption.
Gross payout and estimated net redemption must have different labels.

For every buy or explicit mint, check both equalities using exact integers:

```
inputRaw = sum(routes.collateralRaw) + refundRaw
desiredSharesRaw = sum(routes.sharesRaw)
```

Refunds use the original input as their percentage denominator, just like every
venue. Do not renormalize the used collateral to 100% and hide a refund.

Sell receipts additionally contain `inputSharesRaw`, `collateralOutRaw`,
`returnedYesRaw` and `returnedNoRaw`. Route `sharesRaw` counts selected shares
actually consumed, excluding returned selected shares. The merge solver may
return shares on either side. Therefore:

```
collateralOutRaw = sum(routes.collateralRaw)
inputSharesRaw = sum(routes.sharesRaw) + returned selected shares
```

Reread both token balances after a sale. A requested sale size is not a promise
that every requested share was extinguished.

## Bounded reads and position semantics

| View | Contract |
| --- | --- |
| `FrontendVersionJSON()` | Schema/ABI, chain ID, `ugnot`, share decimals 6 |
| `FrontendMarketsJSON(offset,count)` | Nonnegative offset, count 1–20, actual count and total |
| `FrontendMarketJSON(id)` | Market identity/state, router availability, reserves, fees, vault inventory and five book levels per side. `spotYesBps` is null until both reserves are positive. |
| `FrontendPositionJSON(id,account)` | Both wallet balances, both vault sides, combined claims, cooldown, ownership flags, redemption estimate and maker positions |
| `FrontendVaultAccountingJSON(id,account)` | Exact combined/per-side sale proceeds and funded rewards, plus explicit legacy attribution status |
| `FrontendVaultAccountingAtJSON(id,account,blockTime)` | Current stored accounting evaluated at a supplied observer time; not a historical state lookup |
| `FrontendBookPositionsJSON(account,after,count)` | Full maker ownership discovery through opaque cursor pages, count 1–100 |

The portfolio includes ordinary token holders even when they never deposited
to a vault. Initial clients should paginate all markets and query account
balances. The vault-only position index is not a complete ownership index.

The position's book list uses up to the first 100 global maker positions and
sets `bookTruncated=true` when more exist. A client must expose that limitation
and use `FrontendBookPositionsJSON` to request further pages. Recheck positions
if the observed block changes between pages. A requested height does not pin
the VM object store or reconstruct past positions. Use committed events for
[historical accounting](LIVE-ACCOUNTING.md). For asks, `remainingRaw`
is shares and `claimableRaw` is collateral. For bids those assets reverse.
`unitsRaw` is the current pooled position's liquidity units, not an individual
simulated order ID. No unsupported cycle ID is invented.

The claim action still combines sale proceeds and incentives across both sides.
New accounting tracks the reward component of pending collateral exactly and
exposes `saleProceedsRaw` and `rewardsRaw` with `accountingComplete=true` when
their sum is attributable. Legacy pending collateral without a recorded split
keeps both categories null, an explicit reason, and its exact combined claim.
`costBasisRaw` remains unavailable from this state-only API; the frontend's
independent history index calculates its documented accounting policy.
Deposit ownership flags remain meaningful even when whole-share inventory is zero.
See [LIVE-ACCOUNTING.md](LIVE-ACCOUNTING.md) for historical-time views, events,
maker cursors and the real-time maturity/cooldown acceptance runner.

Vault claims and withdrawals share the stored cooldown: normally six hours,
or 24 hours for a deposit less than twelve hours before scheduled close.
Additional deposits can extend an existing position's unlock. The quote shows
the recipient's previous and resulting unlock times, and rejects a third-party
deposit that would reset an existing recipient's position without consent.

One raw share redeems one raw collateral unit gross when that outcome wins.
The frontend convention of 1,000,000 raw shares per display share therefore
gives 1 GNOT gross winning redemption per display share. The corrected
`pm.ImpliedYesOdds` measures YES parimutuel contribution weight; it must not be
used as a PAMM order's average acquisition price.

## Reproduce the environment

Install Go 1.25.9, Python 3.11 or newer and Git. Then:

```sh
bash tools/live-devnet/build.sh
python3 -m unittest discover -s tools/live-devnet -p 'test_*.py'
python3 tools/live-devnet/check.py
python3 tools/live-devnet/run.py --wallet <disposable-Adena-address>
```

Keep that process running. In a second terminal:

```sh
python3 tools/live-devnet/seed.py --round-trip
python3 tools/live-devnet/verify.py build/live/evidence --rpc http://127.0.0.1:26657
```

The builder verifies a clean checkout of `.gno-version`, builds `gno`, `gnodev`
and `gnokey` together, and records their SHA-256 hashes. Runners verify those
hashes before starting. The test runner copies the external Gno packages from
the same pinned source into a temporary workspace. This includes `ufmt`, which
the staged `avl` package's own tests import; a fresh test run does not need to
obtain that dependency from a live node.

The local launcher disables file watching and unsafe reset APIs, creates empty
blocks so time advances, and can premine disposable Adena addresses. Its chain
ID is `gaze-local`. This is a long-lived development process; restarting it
creates fresh state. The generated manifest uses an observed block hash as an
immutable anchor so the frontend can reject a restarted node even when the
chain ID is unchanged.

The seeder uses gnodev's publicly known fixture key only against loopback and
the `gaze-local` chain. It seeds a 1,000 GNOT AMM, optionally performs the CLI
round trip, checks the actual served protocol sources against the checkout,
and creates `build/live/deployment.json`. It requires a clean, committed
protocol checkout before contacting the node, so the manifest contains an
exact 40-character protocol revision. Private key files stay outside the
evidence directory. The manifest records the effective source digest, protocol
revision, pinned runtime, ABI paths, denomination, scale, gas/deposit limits,
RPC capabilities and block anchor. Configure the frontend with that file.

The verifier checks exact transaction hashes, successful execution, trusted
receipt emitter, allocation conservation, both share balances, the final
reload, and collateral balances including the gas fee decoded from each
included signed transaction. A wallet may change the requested fee during
approval, so a manifest or `summary.feeRaw` is not the fee authority. Storage
deposits and eligible unlock refunds are reconciled separately; withheld
refunds are excluded. A storage refund is not trade proceeds or yield. With
`--rpc`, the verifier fetches the transaction hashes and final position again
independently of the frontend.

Do not run the existing self-starting state-oracle/rollback demos on this node's
port. They own their own node lifecycle. A vault fixture still needs real
elapsed history/depth; depositing inventory does not immediately qualify it.

## Recorded validation and outstanding gates

The current same-runtime evidence is in
[`evidence/2026-12-14-pinned-live-native.json`](evidence/2026-12-14-pinned-live-native.json).
The earlier v1.8.1 smoke record remains in
[`evidence/2026-12-14-live-native.json`](evidence/2026-12-14-live-native.json)
for comparison; it is not the basis of the same-runtime acceptance result.

| Validation | Result |
| --- | --- |
| Protocol suite | Passed on Gno `9956370d367859acac54491ab8b6a57022ed8662`: 17 protocol test packages and 4 dependency test packages passed; 1 protocol package had no tests |
| New focused scenarios | The ten Live tests and two parimutuel odds regressions are included in the passing full suite |
| Receipt checks | Independently decoded nine unit-test receipts and reconciled their allocations |
| Actual native buy/sell/reload | Passed with `gnodev` and `gnokey` built from the same `9956370` source as the suite binary; served production source matched protocol commit `88619ac0a2e5b87b8b2f36b5a8d4c3e027a7f9bc` |
| Frontend wire decoders | Amino JSON, market/position views, buy/sell quotes, exact-hash execution results, receipt conservation and bank balances passed against unmodified responses from the pinned node |
| Uniform runtime build | All three binaries built using Go 1.25.9; each embeds `vcs.revision=9956370...` and `vcs.modified=false`; SHA-256 checksums retained |
| Independent verifier regressions | Seven offline tests passed using native transaction bytes from both runtimes, covering actual versus requested fees, malformed/hash-mismatched data, canonical bank amounts and storage refunds |
| Two-account native lifecycle | 32 checks passed across 31 included transactions: 30 successful calls and one expected cooldown rejection; see [the lifecycle record](LIVE-NATIVE-LIFECYCLE.md) |
| Hosted native CI | Still unverified: the initial GitHub Actions job failed before runner assignment or any workflow step |
| Adena browser signature, two-wallet scenarios | Required acceptance work, not claimed complete |
| Onyx read-only preflight | Chain ID, advertised runtime and CORS headers observed; configured Gaze realm absent, simulation and deployed wallet flow unverified; see [Onyx readiness](LIVE-ONYX-READINESS.md) |

The observed CLI buy spent `10000000` ugnot and acquired `19827462` YES. A sale
requested `9913731` YES, returned `1` YES from the merge solver and paid
`4975106` ugnot. Independent reload and raw share queries both read `9913732`
YES and `0` NO. In the pinned-node run, buy chain charges were `1353100` ugnot;
sell chain charges were `1170100` ugnot. These include gas and storage and remain separate from trade
input, route allocations and payout multiples.

The buy was included at height 5 with hash
`B2A2ECF7CC5AC4F0DF7431B93AF386D9C21C4DCA92619FCBF4B56A0A5118916E`.
The sale was included at height 7 with hash
`094A9C72E4E27505202BEACEDC672AE6613F028B12A1330976A6BAB28EF839E6`.
The verifier fetched both exact hashes and the final position again from the
running node, separately from the recorded frontend view.

Retain the draft gate until the CI workflow reproduces this local evidence
and real Adena acceptance supplies wallet version,
account/network checks, reviewed transaction, exact hash, inclusion result,
actual receipt, before/after queries and reload evidence. Unit-clock advances
cover cooldown logic but do not substitute for elapsed-time wallet acceptance.
