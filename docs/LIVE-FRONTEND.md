# Live frontend integration contract, version 1

This change supplies the protocol side of Gaze's separate Live mode and the
corrected routing model for [issue #19](https://github.com/junhoyeo/gauge/issues/19).
It adds an explicit execution policy, coherent primitive quotes, actual route
receipts, bounded browser reads and repeatable local-node tooling.

The first acceptance flow is Adena buy YES → sell part → reload → independently
query the exact remaining balances. Native CLI execution of that flow is
recorded below. Browser-wallet acceptance and a uniform local-node toolchain
remain release gates; this draft does not claim those gates have passed.

## Product and execution policy

**Trade** calls `BuyWithPolicy` with `allowVaultMint=false`. A book or vault fill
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

The routed buy priority is pooled orderbook → qualified vault → usable AMM →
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
`SellWithSweep` emit `TradeReceipt` from `gno.land/r/gauge/router`. Its `receipt`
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
| `routes` | Venue `book`, `vault`, `amm`, `mint`, with `collateralRaw` and `sharesRaw` |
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
| `FrontendMarketJSON(id)` | Market identity/state, router availability, reserves, prices, fees, vault inventory, five book levels per side |
| `FrontendPositionJSON(id,account)` | Both wallet balances, both vault sides, combined claims, cooldown, ownership flags, redemption estimate and maker positions |

The portfolio includes ordinary token holders even when they never deposited
to a vault. Initial clients should paginate all markets and query account
balances. The vault-only position index is not a complete ownership index.

The position's book list uses up to the first 100 global maker positions and
sets `bookTruncated=true` when more exist. A client must expose that limitation
instead of presenting the truncated list as complete. For asks, `remainingRaw`
is shares and `claimableRaw` is collateral. For bids those assets reverse.
`unitsRaw` is the current pooled position's liquidity units, not an individual
simulated order ID. No unsupported cycle ID is invented.

Claimable sale proceeds and incentives remain combined, across both sides.
`saleProceedsRaw`, `rewardsRaw` and `costBasisRaw` are null when the accounting
does not expose an exact breakdown/history. The UI should offer the existing
combined “Claim proceeds and rewards” action. Deposit ownership flags remain
meaningful even when rounded whole-share inventory is zero.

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

Install Go 1.25.9, Python 3 and Git. Then:

```sh
bash tools/live-devnet/build.sh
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
hashes before starting. The test runner copies the three external Gno package
dependencies from the same pinned source into a temporary workspace.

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
reload, and collateral balances including configured gas and actual storage
charges. With `--rpc`, it fetches the transaction hashes and final position
again independently of the frontend.

Do not run the existing self-starting state-oracle/rollback demos on this node's
port. They own their own node lifecycle. A vault fixture still needs real
elapsed history/depth; depositing inventory does not immediately qualify it.

## Recorded validation and outstanding gates

The compact evidence is in
[`evidence/2026-12-14-live-native.json`](evidence/2026-12-14-live-native.json).

| Validation | Result |
| --- | --- |
| Protocol suite | Passed on Gno `9956370d367859acac54491ab8b6a57022ed8662`; 18 test packages passed, 3 additional packages had no tests |
| New focused scenarios | Ten Live tests plus two parimutuel odds tests passed |
| Receipt checks | Independently decoded nine unit-test receipts and reconciled their allocations |
| Actual native buy/sell/reload | Passed on gnodev and gnokey v1.8.1 with this protocol source |
| Frontend RPC wire probe | Actual status, ABI JSON, max-int64, bank balance, block hash and exact transaction decoding passed |
| Full uniform runtime build and native CI | Scripts/workflow prepared; not executed in the restricted authoring environment because Go dependencies were unavailable |
| Adena browser signature, two-wallet scenarios | Required acceptance work, not claimed complete |
| Onyx deployment/runtime/CORS/namespace | Required release work, not claimed complete |

The observed CLI buy spent `10000000` ugnot and acquired `19827462` YES. A sale
requested `9913731` YES, returned `1` YES from the merge solver and paid
`4975106` ugnot. Independent reload and raw share queries both read `9913732`
YES and `0` NO. Buy chain charges were `1521700` ugnot; sell chain charges were
`1001500` ugnot. These include gas and storage and remain separate from trade
input, route allocations and payout multiples.

Retain the draft gate until the new CI workflow demonstrates the same node
flow on the pinned runtime and real Adena acceptance supplies wallet version,
account/network checks, reviewed transaction, exact hash, inclusion result,
actual receipt, before/after queries and reload evidence. Unit-clock advances
cover cooldown logic but do not substitute for elapsed-time wallet acceptance.
