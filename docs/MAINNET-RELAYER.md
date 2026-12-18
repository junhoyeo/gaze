# Mainnet Polygon payout operations

`tools/gaze_mainnet_relayer.py` is an **operator-controlled** worker for the
[deployed v3 payout resolver](MAINNET.md). The registered relayers and live
markets are listed in [MAINNET-MARKETS.md](MAINNET-MARKETS.md). It does not list or fund markets,
register operators, run on startup, or change oracle policy. The watcher is
read-only. A successful `check` does not mean a market or relayer is live.
Onyx v2 and manually resolved markets, including Gnome Tavern, are out of scope.

## Reviewed targets, not an inventory of live markets

| CLI target | Polymarket source | Gaze trading cutoff (UTC) | Earliest Polygon block |
| --- | --- | --- | ---: |
| `altman` | [Sam Altman out as OpenAI CEO](https://gamma-api.polymarket.com/markets/687559) | 2027-01-01 04:59 | 99,258,851 |
| `dune` | [Dune: Part Three, Best Picture](https://gamma-api.polymarket.com/markets/2371741) | 2027-01-20 00:00 | 99,116,440 |
| `united` | [Manchester United relegation](https://gamma-api.polymarket.com/markets/3848391) | 2027-05-01 00:00 | 99,116,440 |

The first question concerns departure, including an announced future departure,
not the appointment of a permanent successor. Trading close need not be the
source deadline. Neither a delay nor a zero payout denominator means NO.
Early closure is enabled: a verified reported payout settles the market at
once, even before the Gaze cutoff, so a known result cannot be traded against
the pool. Until then the market stays open.
These are legacy V1 Polygon 137 ConditionalTokens conditions with YES at index 0.
The projected IDs are reproducible using `pamm.GetMarketId`. The worker also
checks `ConditionOf`, the requester, creator, resolver, collateral, full
question, minimum block, full-YES threshold, close and enabled early closure.
A split payout is NO. There is no timeout refund or manual fallback.

## Before listing

1. Use Python 3.12 with `pip install --require-hashes --only-binary=:all: -r tools/onyx-relayer-requirements.txt`
   in an isolated environment. The pin file is shared with the Onyx CLI. For
   publication only, install the reviewed Gno `v1.9.0` `gnokey` on PATH. Do not
   set up a wallet on a monitoring host.
2. Supply `POLYGON_RPC_A` and `POLYGON_RPC_B` from the operator's local secret
   manager. Use independently operated HTTPS archive nodes with `finalized`,
   `eth_getStorageAt` and `eth_getProof` at the same historical block. Hostname
   checks cannot prove operator independence. Require reliable access through
   resolution, not just a successful head read. Never pass endpoint credentials
   in command arguments or commit them.
3. Recheck the source, outcome ordering and underlying token IDs before
   approving any new binding. `probe` verifies both account and storage paths
   against a common finalized header on both nodes and cross-checks with the
   deployed read-only `VerifyHex`. It can run before listing or registration.
   Stop if either provider disagrees, blocks proof requests or prunes the block.
   On December 18, 2026, Tenderly (`polygon.gateway.tenderly.co`) and
   QuickNode (`rpc-mainnet.matic.quiknode.pro`) public gateways passed a full
   `probe`. dRPC and PublicNode rejected the default Python client, and ZAN and
   Tatum rate-limited `eth_getProof`. Public gateways can change without notice.

```sh
python tools/gaze_mainnet_relayer.py check
python tools/gaze_mainnet_relayer.py probe
```

4. Obtain separate approval for three independent operators and a funded fee
   payer. Each operator retains a separate mainnet-only Ed25519 seed outside
   the repository, stored as 32 bytes encoded in hex, mode 0600. Exchange only
   public keys and canonical Gno addresses. Never reuse demo or Onyx keys:
   `HeaderPayload` is not scoped to a destination chain. The operator is
   attesting a state root, not merely approving one market. Other contracts
   may rely on that root. The Gno RPC, the registry owner and the reliability
   and independence of the signers remain trust assumptions.
5. The owner registers the three approved keys in `v3/stateoracle` via
   `RegisterRelayer` and sets `SetThreshold(2)`. Never turn signatures off.
   Coordinate this window: the initial threshold is one. Verify the latest
   registration and revocation events independently. The public reader can
   check `IsRelayer` and each supplied receipt but cannot prove a registered
   public key has never been replaced. An old header remains usable after a
   policy change. Immediately after setup, before listing or accepting any
   headers, require `audit` success and separately confirm the owner and that
   no keys have been rotated since those receipts.

The operator-approved roster is a local JSON object keyed by each Gno address.
For each of the three entries use the following value shape (do not include
secret keys): `{"publicKey":"<64 lowercase hex>","registrationTx":"<64 hex>"}`.
The tool expects one `RelayerRegistered` event per registration transaction.

```sh
python tools/gaze_mainnet_relayer.py audit --roster /secure/roster.json
python tools/gaze_mainnet_relayer.py watch
```

Run `watch` under a supervisor, alert on any nonzero exit, changed policy,
prolonged missing reports and any open market with a reported payout. It
checks every five minutes. Early closure makes a prompt response valuable: a
reported payout leaves the pool exposed until it is submitted. Until a binding exists, `not-listed` means no
matching routed payout binding was found, not that an ID is free to use.
`watch` does not sign, store wallet material or retry transactions. Before
funding a newly created market run `check` again and require the target to
be `open` with the approved binding. Re-verify all registration records after
any rotation. The initial empty-history audit is not a rotation procedure.

## After the source reports

Pick the same `polygonBlock` on every host. Each attestor independently reads
both providers, rechecks policy and binding and verifies proofs. Agree on the
exact chain, block, timestamp, root and block hash out of band. If the exact
header is already accepted with sufficient quorum, skip signing and header
submission. Do not switch to a newer block mid-operation.

Each of two independent operators can issue one attestation using a dedicated
private host. Keep the output private until release: anyone with the bundle
can submit the header. No attestation is needed for unreported conditions.

```sh
python tools/gaze_mainnet_relayer.py attest "$TARGET" --block "$HEIGHT" \
  --roster /secure/roster.json --operator "$ADDRESS" \
  --seed-file /secure/mainnet.seed --out /secure/attestation.json
```

The next commands **spend mainnet GNOT**. Use only after independent review
and explicit per-action approval. Each invocation uses one transaction and
sends no collateral. Limit the payer account separately. The header fee is
0.08 GNOT with a 1 GNOT deposit cap; the proof fee is 0.7 GNOT with a 2 GNOT
deposit cap. These are upper limits for the individual actions, not a global
budget. A simulation failure is a stop condition, not a reason to raise caps.

```sh
python tools/gaze_mainnet_relayer.py header "$TARGET" --block "$HEIGHT" \
  --roster /secure/roster.json --payer "$FEE_PAYER" --journal /secure/attempts.db \
  --attestations /secure/a.json /secure/b.json --approve-max-ugnot 1080000
python tools/gaze_mainnet_relayer.py payout "$TARGET" --block "$HEIGHT" \
  --roster /secure/roster.json --payer "$FEE_PAYER" --journal /secure/attempts.db \
  --approve-max-ugnot 2700000
```

Use a single persistent SQLite journal for the one fee payer. Keep backups.
Before calling `gnokey`, the worker reserves the header height or market ID.
Success requires the included transaction and matching realm event, then a
matching header or exact settlement (including block and numerator/denominator).
A false outcome is a valid NO, not a submission failure. An interrupted or
unconfirmed attempt remains reserved. Inspect the journal and on-chain
receipts, `HeaderOf`, `ConditionOf` and PAMM before deciding whether any
recovery is appropriate. Never clear a reservation or create another journal
merely to rerun a command.
