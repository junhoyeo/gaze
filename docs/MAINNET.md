# Gaze v3 mainnet packages

We submitted 11 realms and 7 libraries to `gnoland-1` on December 18, 2026 (UTC). Start with [Gaze Markets](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets). Each block number links to the exact submission receipt. [Protocol source](https://github.com/junhoyeo/gaze/tree/d31c058be45ae12b036a2cecb40133e633db9732)

After the original submission, the [routed Polygon payout resolver](https://github.com/junhoyeo/gaze/tree/dbb56ee0a86b2dfcfe8ff038c5fbdd39798a0112/r/gaze/payoutresolver) was added as a twelfth realm. All 19 packages were live at block 2,367,770. Activation alone does not provide registered signers, funded markets or settlement. See the [mainnet relayer runbook](MAINNET-RELAYER.md).

## Realms

| Component | Package path | Submission block |
| --- | --- | ---: |
| Gnoweb market directory, portfolios and Adena links | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets) | [2,359,046](https://rpc.gno.land/tx?hash=0x1a4db0faccc7efb73cc98d1e9cf331e83a3994a59858f709e663a991ef9b921b&prove=false) |
| Routed Polygon payouts | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/payoutresolver`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/payoutresolver) | [2,366,841](https://rpc.gno.land/tx?hash=0x6013b88db5e9c9d82a9d69e3678bf1f5e02c1e8d74de69c62bdc0c79ffdb8c73&prove=false) |
| Unified trading, vaults and incentives | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/router`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/router) | [2,359,042](https://rpc.gno.land/tx?hash=0x4a53f612d1d57e167c2ab1af17f74f1d9bd802ec08fb7ead32237efe0ac29160&prove=false) |
| Pooled limit orders | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/orderbook`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/orderbook) | [2,359,029](https://rpc.gno.land/tx?hash=0xc356aa3b38c1d431261081cff0289bb1559297c263b27777cc2610edb66dbd72&prove=false) |
| Individual limit orders and escrow | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/pmrouter`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/pmrouter) | [2,359,033](https://rpc.gno.land/tx?hash=0x9378d1c431f353925d22a589a3034d760d2a5fb715c843c119be2b0b1cfcbb91&prove=false) |
| Liquidity pools and swaps | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/amm`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/amm) | [2,359,011](https://rpc.gno.land/tx?hash=0x7864c4668fb71c108c7de8415786283c2334728ac38d6c609916681a4fb81b8a&prove=false) |
| Outcome token balances and transfers | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/shares`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/shares) | [2,359,008](https://rpc.gno.land/tx?hash=0x3c328c699ef08ebd8ceba8412964530a0a6078176512a48c30e900af43a1424b&prove=false) |
| Collateralized prediction markets | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/pamm`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/pamm) | [2,359,022](https://rpc.gno.land/tx?hash=0x1f876eff9e18eeaf5cd930c06faf433e7d04d7f9f026e75e7df7a77e5b84c3a7&prove=false) |
| Parimutuel markets | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/pm`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/pm) | [2,359,018](https://rpc.gno.land/tx?hash=0xb259afc8292afa57cc92f9fb270690e8eb64daa0a845f3ef1a4796305e441dac&prove=false) |
| Metric-based market factory | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/gaspm`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/gaspm) | [2,359,026](https://rpc.gno.land/tx?hash=0xd85268c68166526cc68ab3d4e86ba84459d8d74218ee6831a9320991a0c13f95&prove=false) |
| Settlement rules and outcome resolution | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/resolver`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/resolver) | [2,359,037](https://rpc.gno.land/tx?hash=0xe0882fae486b284c95009cbd19c2f32885f4d17ae3d1506421002e4075b2bc0d&prove=false) |
| Cross-chain headers and storage proofs | [`gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/stateoracle`](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/stateoracle) | [2,358,999](https://rpc.gno.land/tx?hash=0xf58665fd6eee6ba58405b3e7a9ba1b156a76323b6b762b22d44f19c3dbcbd7c2&prove=false) |

## Libraries

| Component | Package path | Submission block |
| --- | --- | ---: |
| Trade routing math | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/router`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/router) | [2,359,005](https://rpc.gno.land/tx?hash=0xd6ee02cc3e9a4afe40adce1151aaef8ed43e6462c95a33759102acbdcce8ada6&prove=false) |
| Automated market maker math | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/amm`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/amm) | [2,359,002](https://rpc.gno.land/tx?hash=0x1f4bf884cef1a45f87dafcd480e156aaf176c4b9ad453c2e1a095f8b8de26149&prove=false) |
| Fee calculations | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/feehook`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/feehook) | [2,358,991](https://rpc.gno.land/tx?hash=0x30325e4f6b6d3423d7d24ed6ddf250846bbbbca8bd537bcf85494730944a75eb&prove=false) |
| Accounting primitives | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/ledger`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/ledger) | [2,358,994](https://rpc.gno.land/tx?hash=0x980a43a8b7879355948c07cad1c9f158675151521eb7fb3cee3c1186a29c33ac&prove=false) |
| Integer arithmetic | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/math`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/math) | [2,358,988](https://rpc.gno.land/tx?hash=0x4e9e0d3be4558a19ef324d8291301d3aa45f03a0dc6818e49a01d1da570aae6b&prove=false) |
| Merkle Patricia trie proof verification | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/mpt`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/mpt) | [2,358,977](https://rpc.gno.land/tx?hash=0xf08795a16dfca6ce7fedbb4d35dc3f371395c4bc3674fd4b80bfd4c54441c5da&prove=false) |
| Shared protocol errors | [`gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/errors`](https://gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/errors) | [2,358,967](https://rpc.gno.land/tx?hash=0x53bf9477feaa95a3185ec1c5d1eceebdb0443b36aa5016bcdf3f6a0be740d165&prove=false) |
