# Native Live lifecycle acceptance

**Recorded:** December 14, 2026  
**Protocol source:** `88619ac0a2e5b87b8b2f36b5a8d4c3e027a7f9bc`  
**All three Gno binaries:** built from `9956370d367859acac54491ab8b6a57022ed8662` with Go 1.25.9.

The local lifecycle runner executed **31 native transactions and passed 32 assertions**. Thirty transactions succeeded; one withdrawal deliberately failed on chain because its vault cooldown had not elapsed. The same runner checks that the rejected withdrawal preserves both wallet and vault inventories.

This extends the reference buy/partial-sale flow to two distinct disposable accounts. It exercises primitive native calls and real node execution. It does not substitute for actual Adena approvals or elapsed-time vault acceptance.

## Covered operations

| Operation | Verified behavior |
| --- | --- |
| Complete sets | Split credits both outcomes; merge burns matching pairs and returns collateral. |
| Pooled ask | Deposit existing shares, partially fill, claim proceeds, migrate remaining inventory, fill the new level, and exit the depleted position. |
| Ask withdrawal | The zero sentinel returns every remaining whole share. |
| Pooled bid | Escrow collateral, partially fill through `SellWithSweep`, claim acquired shares, finish the fill, and exit the depleted position. |
| Bid migration/withdrawal | Move remaining collateral to another price and withdraw it with the zero sentinel. |
| Recipient | A paid split credits both outcomes to the second account. |
| Explicit Buy + vault | Mint selected wallet shares and opposite vault inventory; record a live cooldown. |
| Cooldown enforcement | An immediate native withdrawal fails with the cooldown restriction; inventory does not change. |
| Existing-share deposit | Deposit the other vault side and preserve or extend the prior unlock. |
| Lifecycle | Fund incentives, close a closable fixture through its resolver, settle the budget, resolve YES, finalize, and redeem the second account's winning wallet shares. |
| Reload and independent reads | Both accounts' YES and NO views agree with direct share queries through RPC and `gnokey`. |

Claiming a fully depleted pooled position can itself settle its old cycle. The runner tests partial claims while inventory remains and depleted exit after a later fill; it does not assume a second exit must remain available after a completed claim.

## Collateral and chain charges

Five bank-delta checks separately reconcile merge output, an ask proceeds claim, a depleted ask exit, a bid withdrawal, and winning-share redemption. The calculation accounts for the explicit signed CLI fee, storage deposits, and eligible storage unlock refunds.

One observed ask exit paid **900,000 ugnot** in proceeds and returned **974,400 ugnot** from released storage. With the **1,000,000 ugnot** signed fee, the account's net balance increased by **874,400 ugnot**. The storage refund is not trading proceeds or vault yield. A storage-unlock event whose `refund_withheld` flag is true is excluded from the account's received refund.

The [compact evidence record](./evidence/2026-12-14-native-lifecycle.json) contains the deployment anchor, binary hashes, all transaction hashes/heights/results, representative native receipts, before/after positions and bank reconciliation records.

## Reproduce

Build and check the pinned environment, then keep a local node running:

```sh
bash tools/live-devnet/build.sh
python3 tools/live-devnet/check.py
python3 tools/live-devnet/run.py
```

In a second terminal, seed the running node and execute both scenarios:

```sh
python3 tools/live-devnet/seed.py --round-trip
python3 tools/live-devnet/verify.py build/live/evidence
python3 tools/live-devnet/lifecycle.py
```

The runner checks the clean source revision, manifest, chain ID, ABI and immutable anchor before acting. It signs only against local HTTP endpoints on `gaze-local`, using the documented public development seed and a second HD account. Key homes are excluded from evidence and CI uploads. Run against a fresh disposable node; the deterministic market description intentionally prevents silently reusing an earlier scenario's market.

The remaining vault gates require qualifying history/depth and actual elapsed cooldown coverage. This run deliberately changes neither node time nor cooldown duration.
