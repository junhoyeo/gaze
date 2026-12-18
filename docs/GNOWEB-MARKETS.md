# Gaze markets on gnoweb

`r/gaze/markets` is a read-only presentation realm for the collateralized
markets in `pamm`. It holds no funds and does not route, sign, or send calls.
The directory shows up to ten markets per page, newest first. Pages use
`markets:page/<offset>` and details use `markets:<YES market ID>`. The first
page is `markets` with no suffix. A market's display close time is its current
on-chain close in UTC. The assigned resolver can close some markets early.

The details page shows the resolver and, where bound, the on-chain EVM
storage, two-block TWAP, or payout condition. It does not treat the question
text as verified settlement criteria. An unbound or report-based market does
not get an inferred rule. AMM spot odds require reserves on both sides and
are not execution prices. The AMM reserves and vault inventory are raw share
balances, not order book depth or a guarantee that a route can fill.

## Unified deployments and Onyx v2

The repository realm depends on the **unified** router and individual-order
ABI. Build it alongside its own matching contracts. Its quote readers call
`QuoteBuyUnifiedJSON` and `TryQuoteSellUnifiedJSON`; the latter returns an
empty result when no merge route exists. The matching transaction forms are
`BuyUnified` and `SellUnified`. Router bootstrap registers its market with
`pmrouter`; a PAMM-only market is not assumed to support these actions.

**Do not redirect these forms to Onyx v2.** The presentation-only staging
command below selects the v2 source list and supplies a separate legacy
trade adapter. It omits the unified and individual pages, their imports,
and their links. It retains `BuyWithPolicy` and `SellWithSweep` against v2.
A new unified namespace has independent balances, market IDs and positions;
it is not a view of v2 holdings. No deployment is performed by staging.

## Package paths

| Purpose | Repository / local workspace | Onyx deployment |
| --- | --- | --- |
| Read-only presentation | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/markets` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/markets` (proposed, not published) |
| Trade and vault management | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/router` (existing) |
| Market state and wallet winnings | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/pamm` (existing) |
| Pooled limit positions | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/orderbook` (existing) |
| Proof condition views | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/resolver` (existing) |

Run the normal pinned local checks before staging:

```sh
# Use Go 1.25.9 as required by the build script.
bash tools/live-devnet/build.sh
python3 tools/live-devnet/check.py
python3 -m unittest discover -s tools/live-devnet -p 'test_*.py'
GNOROOT="$PWD/build/live/gno" build/live/bin/gno fmt -diff -imports=false r/gaze/markets
python3 tools/stage-onyx-markets.py build/onyx/markets
```

The staging command requires a new output directory and rewrites only the
presentation package files. It stages no tests and does not invoke
`gnokey`, touch the published `home` realm, or redeploy trading contracts.
The Onyx copy uses the existing v2 package imports and same-origin gnoweb
links. In that namespace on `onyx-1`, the [Gaze Live app](https://gazeprotocol.org/app/live/markets/)
is a secondary link. The local copy does not send local market IDs to the
Onyx app.

After approval, an operator with the Onyx namespace key can publish the
staged package to the proposed path, if that path is still free. This is a
separate release action. Check the intended chain (`onyx-1`) and exact full
paths again before an addpkg. Confirm afterward that the served package files
match the staged ones, then check the directory, detail, and paging links.

## Public account and liquidity pages

- `markets:portfolio/<g1-address>` reads the public bank balance in ugnot and
  wallet shares and vault positions across the PAMM catalogue. The page scans
  ten markets oldest first; append `/10`, `/20`, etc. to continue. An empty
  page does not mean the address is empty. Bank collateral excludes escrow;
  pooled maker inventory is in a separate view. No wallet connection or
  authentication is inferred from the address. An address in the URL can
  appear in browser or server history.
- `markets:orders/<g1-address>` lists up to ten indexed pooled bid/ask entries
  (including depleted or closed-market entries) and links to the next opaque
  cursor when present. These are deposits at shared price levels with
  proportional fills, not discrete resting orders with queue priority. The
  individual `pmrouter` order book is separate and is not exposed in the
  staged v2 interface.
  Use `markets:limit/<YES market ID>` to find placement forms on open `ugnot`
  markets, including PAMM markets without a router vault.
- `markets:vault/<YES market ID>` shows public vault inventory. Append a
  canonical `g1` address to inspect that account's current position and see
  eligible action forms. A cooldown postpones withdrawals and claims; it
  does not reduce the displayed receivable. Certain legacy balances show
  only a common amount, not a proceeds/rewards breakdown. A closed market
  can still have withdrawals or a claim. Unsettled reward accounting can
  be eligible even when the claim pays zero.

Each page is a current public read, not a historical snapshot or proof of
signing eligibility. The view does not infer cost basis, P&L, guaranteed
returns, positions in other venues, or unobserved history. Raw share and
coin units are marked separately.

## Unified-only pages

- `markets:fifo/<YES market ID>` shows up to ten individual orders for each
  YES/NO bid/ask book. This bounded preview does not include pooled depth.
  The price is the original ratio of ugnot to raw shares, not a rounded
  basis-point quote. Equal-price orders are queued oldest first. A partial
  fill changes escrow, not the original ratio. An order may require a full
  fill. Trading must still be open and the individual venue registered to
  offer placement.
- `markets:individual/<g1-address>` lists up to ten orders, newest first.
  Follow the offset links for older entries. New orders can shift these pages.
  Expiry or early market close stops fills but does not return escrow.
  Cancel to recover it. Proceeds remain claimable on the original order
  after cancellation, replacement, expiry or closing. The portfolio links
  to these separate balances. Wallet totals do not count them twice.
- `markets:quote/<YES market ID>` describes the read-only quote URL. Append
  `/<buy|sell>/<yes|no>/<amount>/<book-bps>/<refund|mint>/<g1-address>`.
  Amount is a positive integer in ugnot for buys or raw shares for sales.
  Use `refund` for sales. For buys, `mint` allows a fallback that deposits
  opposite shares and can reset the vault cooldown. The account is also
  the recipient. A preview uses a 60-second deadline capped at market close;
  it does not prefill a signing deadline. Address privacy caveats apply.

The book limit (1 to 9,999 bps, or 0 to skip both books) applies only to the
books. Eligible asks are considered cheapest first, bids highest first.
Pooled levels win exact ties. Buys then use vault inventory, AMM, and
explicit mint or refund policy. Sales use bids then the AMM merge route.
Read `bookFills` for actual planned ordering across `book` (pooled) and
`orders` (individual). Venue totals in `routes` are not that ordering.
Check `bookTruncated` before assuming the walk saw every eligible order.
Use the desired shares or collateral output to set a positive aggregate
minimum. A quote does not reserve a fill. Reconcile the emitted `TradeReceipt`
with actual balances, including refunds and returned shares, after inclusion.

| Unified-only form | Prefilled | Signer inputs and custody |
| --- | --- | --- |
| `router.BuyUnified` / `SellUnified` | As with the v2 buy and sell forms below | Same units and send rules. Use a fresh unified quote, a finite deadline and a positive aggregate minimum. `allowVaultMint=false` by default on buys. |
| `pmrouter.MakeOrder` | `marketId`, `isYes`, `isBuy` | Positive `sharesIn` and `collateralIn`, future Unix-seconds `deadline` by close, `partialFill`, and `to` (an Adena review binds it to empty, so the signer owns the order; in a native form, your own address). Bid sends exactly `collateralIn` ugnot; ask supplies wallet shares without sending coins. |
| `pmrouter.ReplaceOrder` | `orderHash`, `expectedEscrow` (remaining ugnot on bids or raw shares on asks) | Owner only, active orders only. Enter new totals **excluding** old fills, new deadline and `partialFill`. Same market, side and direction. A bid sends exactly the positive increase over current escrow, otherwise nothing. A decrease is refunded. An ask transfers the share difference with no send. Refresh after fills. Replacement has a new hash and queue position. |
| `pmrouter.CancelOrder` | `orderHash` | Owner only. Adena binds `to` to empty (the signer); a native form takes your own address. No send. Returns remaining escrow only. |
| `pmrouter.ClaimProceeds` | `orderHash` | Owner only. Adena binds `to` to empty (the signer); a native form takes your own address. No send. Pays unclaimed ugnot on asks or outcome shares on bids without cancelling. |

## Gnoweb action handoff

Individual bids attach the requested total collateral. For replacements,
the review reloads the market index entry, checks the order hash and
remaining escrow, and attaches only a positive bid increase. An ask
transfers shares, never coins. A changed escrow requires a fresh review;
a fill during wallet approval also fails the signed `expectedEscrow` check.

**Adena** opens a non-executing gnoweb form. Enter the amounts and limits
and a positive storage ceiling in ugnot. These values appear in the URL.
Never enter a private key, seed phrase or password. The first submit only renders a review. Check the market, side,
contract, account, payment, limits and expiry against a fresh quote. Clicking
**Review in Adena** passes an ordinary [GnoConnect TxLink](https://docs.gno.land/resources/gnoconnect/)
to the extension. The realm neither connects to the wallet nor signs.

The final link uses literal ABI argument names. Paid calls derive `.send`
from the requested collateral. Unfunded calls omit it. The review shows
paid and capped amounts in ugnot and in GNOT. `.max_deposit` is
the entered storage ceiling, separate from both collateral and gas. The form
limits that ceiling to the deployment's per-action budget. Review the actual
Adena request and reject it if the account, arguments, network, payment or
storage differs. Edits in the extension need not update related values. If
anything changes, return to the form and prepare a fresh request.

Entry points whose empty recipient means the signer (`router` trades, vault
and proceeds calls, `pmrouter` order calls, and every `orderbook` call) get `to=` or `receiver=`
bound to empty. The page accepts no recipient from the URL, so a crafted
link cannot send shares or coins to another account. Only `pamm.Claim` and
`pamm.ClaimAmount` refuse an empty address; their review keeps the entered
address and shows a warning naming it as the payout recipient. Native
forms still take a recipient you type.

**Native form** keeps the original gnoweb Actions path. A compatible wallet
can intercept these links too. Without an extension, open Actions and review
the `gnokey` command manually. Gnoweb may require opting into `-send` and
may omit `-max-deposit`. A native form submit is not equivalent to clicking
the prepared link: [Adena 1.24.1's parser](https://github.com/onbloc/adena-wallet/blob/02b38c6232ca435c08ad28560d1697f6230c4dbb/packages/adena-extension/src/inject/message/methods/gno-connect.ts)
reads these two fields from the link, not from action form inputs.

**Check mainnet transaction** (`gnoland-1`) and **Check Onyx transaction**
(`onyx-1`) accept a wallet transaction hash (hex or base64). The realm uses
its own chain ID to select the matching RPC, never an address from a link.
Other chains do not offer this lookup. Verify
inclusion and successful execution, compare contract events and amounts,
and reload positions. A review, wallet prompt, click, or submitted hash is
not proof of execution. The realm cannot observe extension approval or
confirm a transaction automatically.

### Native form presets

| Form | When shown | Prefilled | What the signer must check |
| --- | --- | --- | --- |
| `router.BuyWithPolicy` (v2 only in this interface) | Open and registered with the router | `marketId`, `buyYes`, `allowVaultMint=false` | Buy collateral in ugnot; positive `minSharesOut` in raw shares from a fresh quote; book-only `maxPriceBps`; recipient; short Unix-seconds deadline. Set `-send <collateralIn>ugnot` explicitly: the native form attaches nothing. The Adena review link attaches `.send=<collateralIn>ugnot` itself. |
| `router.SellWithSweep` (v2 only in this interface) | Open and registered with the router | `marketId` | Choose `sellYes`; `sharesIn` in raw shares; positive `minOut` in ugnot from a fresh quote; book-only `minPriceBps`; recipient; short Unix-seconds deadline. Omit `-send`. |
| `router.MintAndVaultWithDeadline` | Open and registered with the router | `marketId`, `keepYes` | Buy + Vault splits the entire input, not just a fallback remainder. Keep YES (`true`) or NO (`false`) in the wallet and deposit the opposite side. This can reset the cooldown. Set `collateralIn` in ugnot, your own `to`, and a short Unix-seconds deadline. Attach exactly `-send <collateralIn>ugnot`. |
| `pamm.Claim` | Resolved | `marketId` | Redeems the signing wallet's **entire winning balance**. Supply an explicit valid recipient and verify winning shares are held by the signing wallet. Omit `-send`. |
| `pamm.ClaimAmount` | Resolved, including markets without a router | `marketId` | Enter a positive `amount` of raw winning shares no greater than your wallet balance, not a payout amount. Supply `to`; omit `-send`. The remaining shares stay in the wallet. |
| `orderbook.DepositShares` / `CreateBidPool` | On an open `ugnot` market's pooled limit page | `marketId`, `isYes` for ask or `buyYes` for bid | Set price from 1 to 9,999 bps and the position owner. Ask: positive `sharesIn` (raw shares), no send. Bid: positive `collateralIn` (ugnot), attach exactly `-send <collateralIn>ugnot`. |
| `orderbook.WithdrawFromPool` / `WithdrawFromBidPool` | Position with whole remaining inventory, even after close | `marketId`, `isYes`, existing `priceBps` | Set amount (`sharesToWithdraw` in raw shares or `collateralToWithdraw` in ugnot). Zero means all whole remaining inventory. Also pays accrued fills. Enter recipient; no send. |
| `orderbook.MigrateAskPosition` / `MigrateBidPosition` | Position with whole remaining inventory on an open `ugnot` market | `marketId`, `isYes`, `oldPriceBps` | Set distinct `newPriceBps` and `sharesToMigrate` (raw shares) or `collateralToMigrate` (ugnot). Moves inventory to the new shared level and pays accrued fills. Enter recipient; no send. |
| `orderbook.ClaimProceeds` / `ClaimBidShares` | Position with a whole payout | `marketId`, `isYes`, existing `priceBps` | Ask pays ugnot, bid pays raw outcome shares. No withdrawal of remaining inventory. Enter recipient; no send. |
| `orderbook.ExitDepletedAskPool` / `ExitDepletedBidPool` | Position with zero whole inventory and reported units or payout | `marketId`, `isYes`, existing `priceBps` | Close out depleted pool accounting and take any remaining payout. Enter recipient; no send. |
| `router.DepositToVaultWithDeadline` | Open registered vault, entered address holds shares on that side | `marketId`, `isYes` | Positive `shareAmount` in raw shares, own address as `receiver`, short Unix-seconds `deadline`; no send. A deposit starts or resets the cooldown. |
| `router.WithdrawFromVaultWithDeadline` | Entered address has a deposit on this side and no cooldown | `marketId`, `isYes` | Positive raw `vaultShares` cap (withdrawal can return fewer shares), explicit `to`, short Unix-seconds `deadline`; no send. This is separate from claiming vault collateral. |
| `router.ClaimProceeds` | Entered address has accrued proceeds or unsettled incentive accounting, with no cooldown | `marketId` | Collects eligible proceeds and incentives from both sides. Does not redeem wallet winnings or withdraw shares. Enter `to`; no send. |

A market unregistered with the router remains readable and can show `pamm.Claim` after
resolution and pooled limit placement while open if denominated in ugnot. A
registered market can still have no fillable route. No amount, new price,
trade limit, deadline, payment, or destination is set in the initial shortcuts.
A known old price or order hash identifies the existing position. `cur`
is implicit and is not a transaction argument. Read the deployed ABI with
`gnokey query vm/qfuncs -data '<package>' -remote https://rpc.onyx.testnets.gno.land:443`.

There are 1,000,000 ugnot per GNOT and 1,000,000 raw shares per display
share. Fees and storage deposits are separate from the input or output. A
maximum storage deposit is a spending cap, not a charge estimate. Review
[the current Onyx manifest](https://github.com/junhoyeo/gazeprotocol-frontend/blob/main/public/deployments/onyx.json)
for per-action bounds; do not rely on gnoweb's generic gas defaults.

## Disposable Onyx acceptance (not run by this change)

Release operators should run the following separately, with explicit
permission to send Onyx transactions. Use only a funded disposable Onyx
wallet and testnet GNOT. Do not use a mainnet account or treat a read-only
quote as a signed test.

1. Confirm `onyx-1`, the deployment manifest's block anchor, and that the v2
   router, PAMM and resolver paths serve the expected ABI. Open the staged
   package's public gnoweb page after publication. Follow both Buy links, the
   Sell link, and the appropriate claim links. Enter a public address and
   inspect the portfolio, pooled positions and vault pages. Follow placement,
   management and vault links to verify the exact parameter names, both
   sides, and prefilled market and old-price context. Ensure amounts, new
   prices, deadlines, sends and recipients remain blank and no visit requests
   a signature or sends a transaction. For Adena, use the review flow and
   confirm that the proposed call matches its payment, cap and named arguments.
   Reject the request once and check that no transaction was broadcast.
2. Choose an open, router-registered test market with enough liquidity and
   time before close. Record both raw share balances and the collateral
   balance for the disposable account. Using that account as recipient,
   get `QuoteBuyWithPolicyJSON` for a small test buy with vault mint disabled.
   Use chain time and a deadline before close, choose a positive minimum
   output from that quote, and set exactly the quoted collateral envelope
   as the MsgCall send. Simulate the exact planned call. Review all fields,
   including a gas and storage budget, before separately authorizing a send.
3. For each authorized execution, record the exact transaction hash,
   inclusion result and emitted receipt (including fills and refunds), then
   query both raw share balances and collateral again and reload the page.
   For a partial sale, use a fresh `QuoteSellWithPolicyJSON` after the buy
   has been included; sell only owned shares, set a positive minimum output,
   attach no collateral, and repeat the simulation and verification. A quote
   does not reserve liquidity and a trade can fail or fill differently.
4. Verify an unresolved closed page has no Buy, Sell or Claim winnings. To
   test winnings on Onyx, wait for a legitimate resolution by the authorized
   resolver and use a disposable account already holding the winning side.
   Check both redemption links. Use `pamm.ClaimAmount` for part of the balance,
   then `pamm.Claim` for the remainder. Reconcile the payout, winning-share burn,
   fees and remaining balance after each call. If there is no resolved
   market with owned winnings, mark this case blocked; do not assume an
   outcome or resolve an unrelated market for testing.
5. With separate authorization, test pooled placement on an open `ugnot`
   market. Record the bank and share balances and both sides of the maker
   position before and after each call. Simulate and verify the exact bid
   send and confirm the ask sends nothing. Reprice available inventory in
   an open market, then withdraw it; verify any filled proceeds or shares
   are reconciled, including payouts collected along with an action. If
   there is no fill, mark direct claim and depleted-position tests blocked.
   Do not treat this as a test of individually queued orders.
6. For a separately authorized vault test, deposit wallet shares on one
   side, verify the resulting shares and cooldown, and confirm no withdrawal
   or claim is offered during cooldown. After maturity, simulate and verify
   a withdrawal and reconcile the position and returned shares. Test the
   separate proceeds claim only with eligible proceeds or incentive
   accounting. If cooldown or eligibility is unmet, mark that case blocked.
   No vault operation is a wallet winnings claim. Record which CLI or wallet
   path was used; a CLI acceptance does not establish an Adena acceptance.

## Local and public read-only checks

The pinned Gno tests exercise open, closed, resolved, unregistered and
unseeded markets, proof bindings, paging, inert user text, transferred
wallet shares, maker inventory and placement, and vault cooldown checks.
Local gnoweb
also rendered an unsigned genesis fixture, first against the repository
paths and then with the staged package and sources read from the existing
Onyx v2 dependencies. These are localhost replays, not public publication.

On 2026-12-17 UTC the router returned the expected `gauge-live-v1` ABI. The
open demo market `a2caa5784cf30b4b3e9b1d7e388494c52b8e75466d57bc71ebbed657ef956d32` showed
50.00% YES / 50.00% NO and 20,000,000 raw shares in each AMM reserve at height
1,915,342. GET requests to the existing Buy, Sell, winnings and vault proceeds
help pages returned the correct function and market ID; the Buy pages selected
the corresponding side and `allowVaultMint=false`. No signatures, broadcasts,
or publication were performed. Those reads do not verify the proposed realm
on the public chain or any executed transaction from gnoweb.

The account and liquidity update was replayed against both sets of package
paths using an unsigned local fixture with a bank balance, wallet shares,
a vault deposit in cooldown, and pooled positions. It verified HTML link
navigation and action input names, values and blanks. Read-only Onyx GETs
also verified the deployed native ABIs and forms for placement, withdrawal,
repricing, claims, and depleted pools. At height 1,915,687 the separate
`pmrouter` reported zero registered markets. This update does not test any
public transaction or publish the proposed realm.
