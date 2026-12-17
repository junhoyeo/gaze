# Live Onyx readiness

The operational payout relayer bootstrap and the native-order routing boundary for the two legacy ConditionalTokens mirrors are tracked in [Onyx payout relayer](ONYX-PAYOUT-RELAYER.md). Header registration and finality-checked settlement remain owner-gated; existing native-only market IDs cannot be attached to the router after creation.

## Onyx v2: current frontend

The [production frontend](https://github.com/junhoyeo/gazeprotocol-frontend) reads `onyx-1` using the
[versioned manifest](https://github.com/junhoyeo/gazeprotocol-frontend/blob/main/public/deployments/onyx.json).
Its router is [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/router`](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/router).
On December 16, 2026 (KST) the public endpoint returned `gauge-live-v1` from
`FrontendVersionJSON` and the expected hash at block 1,885,731. The browser
opened the [testnet market](https://gazeprotocol.org/app/live/market/?id=a2caa5784cf30b4b3e9b1d7e388494c52b8e75466d57bc71ebbed657ef956d32) on desktop and mobile without
requesting a wallet. These checks cover public reads. They do not establish
that a browser wallet signed a transaction or that an indexer serves history.

## December 16, 2026 (KST): original deployment

[The Onyx router](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router) at `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router` went live at height 1,884,519. At height 1,884,672 all seven production libraries and ten realms from [`d42c616`](https://github.com/junhoyeo/gaze/tree/d42c616781b53ed820e91345cacef09526325bc4) were `live` on `onyx-1` and their exact paths were `passed` on [GPAS](https://gpas.onyx.testnets.gno.land/?path=gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router). The README records a native `BootstrapMarket` and `Buy` using that deployment.

This does **not** deploy the Live wallet contract. A fresh `vm/qfuncs` read of the published router lists `Buy`, but neither `BuyWithPolicy` nor `MintAndVaultWithDeadline`. `vm/qeval_json` of `FrontendVersionJSON()` returns `name FrontendVersionJSON not declared`. The same path was absent on `gnoland-1` at check time. Do not reuse a local manifest on a public chain.

## December 14, 2026: historical preflight

The read-only check below predates the namespace migration and deployment. Its captured paths, revisions and raw evidence refer to that run.

### What the endpoint reported at the time

The [official network configuration](https://docs.gno.land/resources/gnoland-networks/) identifies Onyx as `onyx-1` at `https://rpc.onyx.testnets.gno.land:443`. A direct status request confirmed that chain ID, height **1,852,979**, block time `2026-12-14T10:52:42.367900939Z`, and `catching_up=false`.

The node advertised **`v1.8.1-rc.1`**. Its [official release tag](https://github.com/gnolang/gno/tree/v1.8.1-rc.1) resolves to **`296f29ac3a70e2110bdc84c0975aa43625b31132`**, the same source revision as the v1.8.1 native CLI smoke recorded earlier. This tag mapping identifies the advertised runtime; it does not attest the remote executable or establish full protocol compatibility.

| Check | Observation | Limit |
| --- | --- | --- |
| Status and application info | Both responded over HTTPS. | A healthy endpoint does not verify contract compatibility. |
| `vm/qeval_json` | The request reached the VM and returned a structured missing-package error. | No Gaze view could run before deployment. |
| Exact-hash lookup | `tx` accepted a 32-byte hash and returned transaction-not-found. | The probe used an intentionally nonexistent hash; included-transaction decoding still needs verification. |
| CORS | The preview-origin preflight returned HTTP 204 permitting POST and `content-type`; the POST responses allowed wildcard origin. | This was an HTTP header check, not an end-to-end Adena browser session. |
| Gaze router | `gno.land/r/gauge/router` returned package-not-found. | The old path was absent. |
| Transaction simulation | Not tested. | Requires a deployment and a correctly encoded representative transaction. |

`node_info.other.tx_index` reported `off`, while exact-hash lookup still accepted the request. That field must not be treated as evidence that `tx` is disabled, or as evidence that transaction search is available.

The [raw preflight record](./evidence/2026-12-14-onyx-preflight.json) retains the responses, CORS headers, runtime tag mapping and explicit limits.

## Repeatable capability check

The frontend companion now includes a read-only deployment preflight. After the package set is deployed, run it with the generated manifest, a known successful native transaction, a fresh native simulation request and the intended browser origin. It checks the anchor and ABI, bounded market/position/vault/maker views, gas constraints, included transaction bytes, native simulation, RPC CORS and any configured history service. Missing representative inputs are recorded as `not_checked`; they cannot yield a full pass. The tool never requests wallet access, signs, publishes or broadcasts.

Historical accounting must use the new bounded execution events. The locally pinned runtime's unversioned VM base store does not establish historical contract state merely because a query specifies an old block height. Run the history service against retained blocks/results, verify its coverage, and reconcile its current positions before advertising full history or cost basis on a public deployment. Source/runtime-specific limitations are documented in [vault accounting](./LIVE-ACCOUNTING.md) and the frontend's history guide.

## Next deployment steps

1. Run compatibility checks against the exact source revision advertised by the intended deployment, then retain that version alongside the local pinned acceptance result.
2. Choose a new, owned path for any updated testnet deployment. The current testnet packages cannot be patched in place. Update module declarations, imports and trusted paths together, regenerate address-dependent fixtures, and re-run the integration. A manifest alone cannot relocate contracts or move balances.
3. Publish the reviewed package set under the agreed paths, with the intended treasury and resolver setup. Record all publication transactions and served-source checks.
4. Produce a manifest from the running deployment, including an immutable block anchor and the actual source/runtime identities.
5. Verify bounded views, exact known-hash execution lookup, native call simulation, and per-action gas/storage budgets against that deployment.
6. Repeat the real Adena buy → partial sale → reload and independent CLI balance checks with two disposable test accounts. Repeat the relevant maker, recipient, vault and settlement cases.

Until those checks pass, Onyx remains a release gate. The frontend may display the documented endpoint as a configuration target, but it must not present a connected, executable Gaze deployment there.
