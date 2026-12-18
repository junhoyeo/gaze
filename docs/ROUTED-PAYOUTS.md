# Routed Polygon payout markets

`r/gaze/payoutresolver` is a new, standalone realm for **new** markets. It
uses the existing v3 trading stack and state oracle. It does not change the
18 [submitted packages](MAINNET.md), reopen an existing market, migrate
Onyx positions, or operate a relayer. There is no public deployment implied
by the local tests.

## Create, fund and trade

1. Call `payoutresolver.CreatePayoutMarket(description, conditionId,
   blockNumberMin, thresholdText, close, canClose)` with no funds. Use a
   nonempty question, a lowercase `0x`-prefixed 32-byte condition ID, a
   positive minimum Polygon block, a canonical decimal threshold in
   `[1, 1000000000000000000]`, and a future Unix close time in seconds.
   The call returns the market ID (YES) and the NO ID. It emits
   `RoutedPayoutCreated`.
2. The resolver calls `router.BootstrapMarket` with zero collateral and
   fee tier `30`. In the same transaction it binds the returned market ID.
   Bootstrap opens the AMM pool and vault, registers the individual order
   book and initializes the router's checkpoint and budget state. **There
   are no reserves yet.** The fixed fee tier is a pool identifier, not a
   guarantee of a fixed swap fee.
3. A wallet separately calls `router.ProvideLiquidity` directly. Send exactly
   the collateral argument in `ugnot`. Specify the vault allocations, AMM
   cap, minimum inputs in pool token order, recipient and a finite deadline.
   Check the actual LP and vault balances. Only the router can handle this
   funded call on the user's behalf; the resolver is not a custodian.
4. Use the standard [unified quotes and trades](UNIFIED-EXECUTION.md).
   Check the aggregate minimum, expiry and the included `TradeReceipt`.

PAMM records the new realm as **both** creator and resolver. The on-chain
label appends ` [Polygon CTF <conditionId> by <requester>]` so different
requesters and conditions do not collapse to the same [ID](MARKET-IDENTITY.md).
`Requester` is the immediate caller. Changing the threshold, minimum block
or close time does not replace a binding or open a second market with that
identity. Multiple descriptions can still refer to the same source condition.

## Verify before trading

Check `payoutresolver.ConditionOf(marketId)` and require its second return
value to be true. Compare `MarketId`, `Requester`, `ConditionId`,
`BlockNumberMin` and `Threshold` with the intended market. Verify the
question, outcome ordering and contract against the source yourself. A user
can write an arbitrary question or supply a condition that will never report.
A resolver address alone is not evidence of a binding: another caller could
name this realm in an unrelated market. Such a market cannot settle here.

Use `payoutresolver:<marketId>` in gnoweb to see the binding and verified
result. The old `markets` directory recognizes only its original resolver
and displays generic settlement text for the new one. No changes to that
realm or the separate web app are required to run these tests.

## Settle and redeem

The only source is legacy Polygon ConditionalTokens on chain `137` at
`0x4D97DCd97eC945f40cF65F87097ACe5EA0476045`. Do not use a Polymarket V2
condition or assume the text of a question is verified by a storage proof.
The [header and proof prerequisites](ONYX-PAYOUT-RELAYER.md) apply, but
headers must be accepted by the **same deployment's** state oracle.
The Onyx operator tool targets Onyx; it is not a v3 broadcaster.

Anyone can submit `ResolvePayoutFromStateOracle(marketId, blockNumber,
accountProof, numeratorProof, denominatorProof)` with no payment. The proof
strings are comma-separated hex trie nodes. Both slots must verify against
one registered header at or above the bound block. A zero denominator means
unreported. No expiry fallback, manual report or signature bypass is offered.
For a reported result, YES means `floor(numerator * 10^18 / denominator)`
is at least the threshold. A half payout resolves YES at `500000000000000000`
and NO at `1000000000000000000`.

If `canClose` is true, a valid proof can close the market before its deadline.
Otherwise settlement must wait until close. A successful transaction updates
PAMM and the binding and emits `RoutedPayoutResolved` once. Verify `Settled`
before interpreting `Outcome`. Winning wallet shares use `pamm.Claim`;
liquidity providers and makers use the ordinary router and order-book exits.

## Reproduce locally

Use the [pinned toolchain](../tools/live-devnet/build.sh) and a fresh
`gaze-local` node. No public RPC, external wallet, or live Polygon feed is
needed. From the repository root:

```sh
bash tools/live-devnet/build.sh
python3 tools/live-devnet/run.py --listen 127.0.0.1:26657
```

In a second terminal, after the node starts producing blocks:

```sh
python3 tools/live-devnet/payout.py --rpc http://127.0.0.1:26657
```

The test uses two disposable gnodev accounts. It exercises both order books
and the AMM in one buy, funds both vault sides, and replays the checked-in
`PolygonCTF` capture from block 98,850,642. The Ed25519 signature is a
**local test attestation**, not evidence of a public relayer. The test
checks a bad signature, a mismatched slot proof with rollback, a successful
proof, replay rejection and the bank delta after redemption including chain
charges. See `build/live/payout-evidence/summary.json` and the adjacent
transaction receipts. Restart with fresh state before repeating it.

To prepare only the additional production source against v3, choose a new
output directory and run:

```sh
python3 tools/live-devnet/stage_unified.py build/routed-payout-v3 --payoutresolver-only
```

This step is offline. It rewrites imports to the v3 paths. It does not include
the dependencies or publish anything. The default staging command still
produces the original 18 packages. The existing Onyx v2 router does not
provide the v3 registration and unified execution behavior.
