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

## Package paths

| Purpose | Repository / local workspace | Onyx deployment |
| --- | --- | --- |
| Read-only presentation | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/markets` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/markets` (proposed, not published) |
| Trade and vault proceeds | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/router` (existing) |
| Market state and wallet winnings | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/pamm` (existing) |
| Proof condition views | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver` | `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/resolver` (existing) |

Run the normal pinned local checks before staging:

```sh
bash tools/live-devnet/build.sh
python3 tools/live-devnet/check.py
python3 tools/stage-onyx-markets.py build/onyx/markets
```

The staging command requires a new output directory and rewrites only the
three presentation package files. It stages no tests and does not invoke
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

## Gnoweb action handoff

A link opens gnoweb's `$help&func=…` page for the existing function. A page
visit does not create a trade or establish wallet support. The Onyx help
pages checked for this implementation generated CLI commands; they did not
provide an Adena signing control. Treat the generated command as a template.
Verify the RPC, chain, package, argument order, recipient, fees and maximum
storage deposit before any use.

| Form | When shown | Prefilled | What the signer must check |
| --- | --- | --- | --- |
| `router.BuyWithPolicy` | Open and registered with the router | `marketId`, `buyYes`, `allowVaultMint=false` | Buy collateral in ugnot; positive `minSharesOut` in raw shares from a fresh quote; book-only `maxPriceBps`; recipient; short Unix-seconds deadline. Set `-send <collateralIn>ugnot` explicitly. The link attaches nothing. |
| `router.SellWithSweep` | Open and registered with the router | `marketId` | Choose `sellYes`; `sharesIn` in raw shares; positive `minOut` in ugnot from a fresh quote; book-only `minPriceBps`; recipient; short Unix-seconds deadline. Omit `-send`. |
| `pamm.Claim` | Resolved | `marketId` | Redeems the signing wallet's **entire winning balance**. Supply an explicit valid recipient and verify winning shares are held by the signing wallet. Omit `-send`. |
| `router.ClaimProceeds` | Registered with the router, independent of trading status | `marketId` | Only for an eligible vault position past cooldown, with accrued proceeds or an eligible unsettled incentive. It does not redeem wallet winnings or withdraw a deposit. Verify eligibility and supply the recipient. Omit `-send`. |

An unregistered market remains readable and can show `pamm.Claim` after
resolution. A registered market can still have no fillable route. No amount,
limit, deadline, attached collateral, or destination is set by a link. `cur`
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
   Sell link, and the appropriate claim links. Inspect the selected function
   and prefilled values. Ensure editable fields remain blank and that no
   visit requests a signature or sends a transaction.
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
   Confirm `pamm.Claim` shows only on a resolved page and reconcile the exact
   payout, winning-share burn, fees and balances. If there is no resolved
   market with owned winnings, mark this case blocked; do not assume an
   outcome or resolve an unrelated market for testing.
5. Test vault proceeds separately only with a mature real testnet vault
   position that has eligible proceeds or incentive accounting. Confirm the
   router link and record the claim and position before and after; do not
   count it as a winnings claim. If cooldown or eligibility is unmet, mark
   it blocked. Record which CLI or wallet path was actually used; a CLI
   acceptance does not establish an Adena acceptance.

## Local and public read-only checks

The pinned Gno tests exercise open, closed, resolved, unregistered and
unseeded markets, proof bindings, paging, and inert user text. Local gnoweb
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
