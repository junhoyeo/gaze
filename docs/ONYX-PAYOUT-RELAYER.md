# Onyx payout relayer and routing boundary (issue #2)

This is a **testnet runbook**, not a claim that the deployed mirror markets can
route or settle. The existing Onyx v2 Dune and Manchester United payout listings
were created directly with `CreatePayoutMarket`. They accept native orders.
They were **not** registered with the router; `BootstrapMarket` creates a
*different* market and cannot adopt their positions, condition bindings or IDs.

The existing listings must not be silently re-created or manually settled.
A future **new-ID** router-integrated payout constructor/registration flow
requires a separate contract review, deployment, proof resolver and a migration
plan. A new mirror of the same question must be explicitly distinguished.

## Trust and settlement boundaries

- Onyx `gaze/stateoracle` defaults to `RequireSignature() == true`.
  The owner must explicitly approve the operational Ed25519 public key and
  register its canonical Gno address through `RegisterRelayer`. **Never**
  bypass signature verification, change the threshold to circumvent approval,
  register a demo key or set `SetRequireSignature(false)` on a public chain.
- The helper insists on **two source JSON-RPC providers on different hosts**
  (hosts are canonicalised before comparing: case, trailing dot, IDNA, IP
  spelling such as `::ffff:192.0.2.7` or `3221225991`, and `localhost` versus
  `127.0.0.1` all collapse, and port and path are ignored, so
  `https://A.example:443/x` and `https://a.example/y` are the same provider
  and are refused; two loopback nodes are told apart by port) with chain ID 137,
  reads the `finalized` tag from both, and pins the **lower finalized height**
  by default for header preparation, or an explicit `--block-number` no higher
  than either finalized height. It re-reads the exact height at both nodes and
  compares height, hash, timestamp and state root. When a finalized tag is
  already at that height, it must also match the exact-height re-read. A
  disagreeing, incomplete or non-finalized RPC fails closed.
  Two matching providers still do not replace independent consensus verification.
  Distinct hostnames can still be operated by the same company or sit behind
  the same upstream node; the check only catches the obvious mistake, so pick
  providers that are independent in fact.
- `HeaderPayload` bytes are exactly
  `<chainId>|<blockNumber>|<timestamp>|<lowercase-0x-stateRoot>`.
  Ed25519 signs those bytes, matching the deployed `SubmitHeader` verifier.
- A header alone does **not** settle a market. For a legacy Polygon
  ConditionalTokens condition, source `payoutDenominator` must be nonzero.
  The helper fetches numerator and denominator proofs at the **same finalized
  block**, checks both providers' storage values and prepares the crossing
  message. Gno must cryptographically validate the MPT proof on execution.
  **Known limitation:** this CLI does not verify the account or storage
  Merkle-Patricia proof nodes locally against the header's state root. It
  checks that both providers return the same storage values (via both
  `eth_getProof` and `eth_getStorageAt`) and that proof nodes are well-formed
  hex, but a proof that does not hash to the state root is only rejected when
  the Gno resolver executes it. Treat the artifact as unverified until then.
  A zero numerator with a **positive denominator** can mean NO; a zero
  denominator means **not reported** and never means NO.
- Only legacy ConditionalTokens is supported: Polygon chain 137 at
  `0x4D97DCd97eC945f40cF65F87097ACe5EA0476045`. Polymarket V2
  market conditions do not settle through these slots. Confirm Gamma
  `version == v1`, the condition ID, the deployed market binding, close
  state and `BlockNumberMin` before preparing a payout.

## Install and prepare

Requires Python 3.10+, `cryptography`, `pycryptodome` (for payout slot
derivation), an independently funded operational `gnokey` account, and two
**independently operated** Polygon JSON-RPC providers that implement
`eth_getBlockByNumber("finalized")` and `eth_getProof`.

`tools/onyx-relayer-requirements.txt` pins exact versions of the two direct
dependencies and their transitive dependencies, each with `sha256` hashes, so
install it with `--require-hashes` (preferably in a virtualenv):

```sh
python3 -m venv .venv-relayer
.venv-relayer/bin/python -m pip install --require-hashes -r tools/onyx-relayer-requirements.txt
umask 077
.venv-relayer/bin/python tools/onyx_payout_relayer.py keygen --out /secure/gaze-relayer.seed
# The CLI prints only the public key. Protect/backup the seed outside the repository.
```

Record the public key and wallet address for the oracle owner. The owner
verifies the identity out-of-band and calls:

```text
stateoracle.RegisterRelayer(<canonical-relayer-g1-address>, <ed25519-public-key>)
```

The owner must confirm `Owner()`, `RequireSignature()`, `Threshold()`,
`IsRelayer(address)` and the exact registered key. For quorum greater than
one, a single `SubmitHeader` does not suffice: obtain independent
attestations and use `SubmitHeaderBundle`. This CLI does not aggregate
quorum signatures.

Provider URLs normally embed API keys, so the CLI never accepts them as
arguments (they would show up in `ps` and shell history). Export each URL in
an environment variable and pass only the **variable name**; the URL is never
printed or written to the artifact. Set them without echoing, e.g. from a
secret manager or with `read -rs POLYGON_RPC_A`, and `export` both:

```sh
export POLYGON_RPC_A POLYGON_RPC_B
```

Generate a **non-broadcast** header artifact:

```sh
.venv-relayer/bin/python tools/onyx_payout_relayer.py header \
  --primary-rpc-env POLYGON_RPC_A --secondary-rpc-env POLYGON_RPC_B \
  --seed-file /secure/gaze-relayer.seed \
  --relayer-address "$REGISTERED_GNO_ADDRESS" \
  --key-name gaze-relayer --out /secure/header-0001.json
```

The artifact contains `publicKey`, `signedPayload`, `signature`,
`header`, and a complete `gnokey maketx call` argument vector for the
existing state oracle realm. It contains **no secret seed**. Verify the
registered key, network, funding, CLI account/address match, finalized
height and exact deployment path before broadcasting.

`--relayer-address` is **informational**: it is recorded in the artifact
only. `SubmitHeader` authorizes the transaction sender, i.e. the `gnokey`
account named by `--key-name`, so check with `gnokey list` that this account's
address equals the owner-registered relayer address; the CLI does not.

An operator may explicitly submit **only the header**. `--broadcast` is
rejected unless `--block-number` is also given, so a height nobody reviewed
can never be signed and submitted. Read `header.blockNumber` from the
reviewed artifact, set `SUBMITTED_POLYGON_BLOCK` to that exact decimal height,
and repeat the header command with the following arguments (replace the
original `--out` rather than overwriting it):

```sh
  --block-number "$SUBMITTED_POLYGON_BLOCK" \
  --out /secure/header-0001-submit.json \
  --owner-approved --broadcast
```

Both providers must still agree on that exact finalized header, and the
submitted height must not be above either provider's current `finalized`
block. Check the
prepared header against the reviewed artifact and confirm the accepted Onyx
`HeaderOf(137, block)` before payout preparation. If the source finality has
advanced, the pinned height remains unchanged.

`--broadcast` is opt-in; no registration or oracle administration is
automated. Configure `--key-home`, `--onyx-rpc`, fee and gas arguments
appropriately for the funded operator. The script exits on a failing
`gnokey` call. A periodic production feed must additionally persist a
checkpoint, reconcile `HeaderOf` after inclusion, avoid duplicate heights,
alert on inconsistent roots and keep hardware-backed keys where possible.
This single-shot CLI is a safer bootstrap tool, **not** a continuously running
or monitored relayer service.

## Prepare a reported payout

After **both** independent source providers show the reported legacy payout,
and after an owner-approved relayer submitted the relevant finalized header,
set `SUBMITTED_POLYGON_BLOCK` to the **exact** source block already registered
on Onyx (not the current finalized tip). Payout preparation requires that
height and independently checks it again against both providers:

```sh
.venv-relayer/bin/python tools/onyx_payout_relayer.py payout \
  --primary-rpc-env POLYGON_RPC_A --secondary-rpc-env POLYGON_RPC_B \
  --block-number "$SUBMITTED_POLYGON_BLOCK" \
  --condition-id "$LEGACY_CTF_CONDITION_ID" \
  --market-id "$EXACT_ONYX_MARKET_ID" \
  --min-block "$ONCHAIN_BLOCK_NUMBER_MIN" \
  --resolver-realm "$DEPLOYED_ONYX_V2_RESOLVER_REALM" \
  --out /secure/payout-evidence-0001.json
```

The artifact contains both MPT storage proofs and an explicit
`ResolvePayoutFromStateOracle` call vector. **Payout broadcasting is not
automated**: compare `PayoutConditionOf(marketId)`, `HeaderOf(137, block)`,
the exact registered header's timestamp and state root, the condition ID,
the two computed slots, oracle reporting, and source finality with the deployed
chain before any manual signed transaction. If payout was not yet reported
at that pinned height, first prepare and register a newer independently
finalized header and then use that new height for payout.
Run one disposable testnet condition to prove **both YES and NO payout
cases**, plus an unreported (zero-denominator) case, then verify on-chain
receipts, outcome shares, and independently queried balances.

## Outstanding operational blockers

1. Owner approval and on-chain registration of the relayer identity.
2. Funded operator wallet, redundant finalized Polygon providers, a
   durable checkpoint and monitoring for production feed operations.
3. Onyx tx receipts proving an accepted signed header and, **after the
   source reports**, an accepted storage proof/payout settlement.
4. Separately reviewed router-compatible **new** payout market deployment
   if full routing is desired. It cannot retrofit the existing native-only
   mirrors.

Source RPC URLs must be `https://`, or `http://` to `127.0.0.1`/`localhost`
with an explicit port for a local node. A URL containing `user:password@`
credentials or percent-escapes in the host is **refused**, not stripped:
put the provider key in the path or query (`https://host/v2/KEY`) and pass the
URL through the environment variable. Redirects that would leave HTTPS, or that
point at a URL the same rules would refuse, are not followed. A malformed or
truncated provider response, a transport error or an invalid URL is reported as
a short `relayer:` error that never contains the URL, and no artifact is
written.

Neither this PR nor its tests changes any existing Onyx market or owner
configuration, nor asserts a successful Onyx broadcast.

See [state oracle protocol](STATE-ORACLE-SPEC.md) and
[live Onyx readiness](LIVE-ONYX-READINESS.md) for the contract's trust boundary.
