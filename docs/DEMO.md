# Live demonstration

This document records how to run the cross chain state oracle against a live
chain, and what the run prints. The demonstration covers a storage slot of a
Polygon contract and a two block price average of an Ethereum pair. It settles one
market of each kind twice: once in `gno test`, and once as transactions in a
gnodev node, where the markets persist and the realm views show them.

## Requirements

1. `gno`, `gnodev`, and `gnokey` on the path, built from a gnolang/gno checkout,
   with `GNOROOT` pointing at that checkout.
2. `python3` with the `pycryptodome` package, which provides Keccak-256 and
   Ed25519.
3. Outbound HTTPS to a public JSON-RPC node. The defaults are
   `https://ethereum-rpc.publicnode.com` and
   `https://polygon-bor-rpc.publicnode.com`.
4. No node listening at `NODE_RPC` (default `http://127.0.0.1:26657`). The script
   starts its own gnodev node and stops it at the end, because the transactions
   expect a fresh registry. `SKIP_NODE=1` skips the node part.

```
export GNOROOT=/path/to/gnolang/gno
tools/demo_state_oracle.sh
```

The script takes two to three minutes. Most of that time is the wait between the
two Ethereum blocks that the average needs.

## What the script does

1. Fetches `eth_getProof` for slot 4 and slot 6 of the Polygon Uniswap V3
   USDC/WETH pool, together with the header that roots the answer.
2. Fetches `eth_getProof` for slot 8, slot 9, and slot 10 of the Ethereum Uniswap
   V2 USDC/WETH pair at two blocks, and waits for a block in which the pair
   actually updated its counters.
3. Signs the three headers with one fresh Ed25519 key, so that the run exercises
   the attested path of the registry.
4. Runs `tools/demo_assemble.py`, which writes the captures into a throwaway
   package under `live/` (ignored by git) and into three run scripts built from
   `tools/demo_node`.
5. Runs `gno test ./live -v`. The test registers the relayer, submits three
   headers, verifies two storage slots and the average, opens a storage market
   and an average market, and settles both.
6. Starts gnodev, imports the funded gnodev deployer key into a key home under the
   work directory, and sends the three run scripts with `gnokey maketx run`:
   1. `headers_and_storage.gno` registers the relayer, submits the three headers,
      and settles a storage market on the Polygon pool liquidity from its proof.
   2. `average_from_proofs.gno` settles a market on "average at or above 1400
      USDC" from the six proofs, which records the average in the state oracle.
   3. `average_from_record.gno` opens the opposite market, "average below 1400
      USDC", on the same range and settles it from the recorded average with no
      proof.
7. Reads `Render("")` of `r/gauge/pamm`, `r/gauge/resolver`, and
   `r/gauge/stateoracle` from the node, and asks the node to verify one live slot
   through `r/gauge/stateoracle.VerifyHex`.

The average market does not assume a side. The test and the second run script
compute the expected outcome from the verified price, so a run in which WETH
averages below 1400 USDC settles the market NO and still passes. The third run
script checks that the two opposite markets settled on opposite sides.

## A recorded run

The output below is from one run on 2026-12-11. Block numbers and values change
with every run, which is the point. The state oracle view that the test prints is
the same registry that the node prints, so it is shortened here.

```
== fetching live proofs
block 98851221  ts 1796982340  root 0xcbe827b39d83a4280c9fab8e5e68d0d82d552630fe3afd6d7a6238ac5df3ab83
  account 0x45dDa9cb7c25131DF268515131f647d726f50608  accountProof nodes 9
  slot 0x0000000000000000000000000000000000000000000000000000000000000004 = 0x1a544c0a1fabef  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000006 = 0x0  proof nodes 5
block 26606159  ts 1796982335  root 0xe54ecef9013f2dbc3e02f34205dcf12335efde2d41633a695e22d82ed4c08002
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000000000000000000000000000000000000000000000000000000000000008 = 0x6b1bc57f000000000124bdabb92982d3a75e000000000000000007154cf38258  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000009 = 0x211c9ec5aa7a4a60c3f67c2dabad5344c0df617234c  proof nodes 5
  slot 0x000000000000000000000000000000000000000000000000000000000000000a = 0x78eba16aa4b0fb8121eb8b9a5602  proof nodes 5
block 26606163  ts 1796982383  root 0x6bf9d4fa82fd440e1e499549745137c398ad6d43035106c852279970de0ae6ca
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000000000000000000000000000000000000000000000000000000000000008 = 0x6b1bc657000000000124a925d615def9627000000000000000000715cc7e1e72  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000009 = 0x211ca0f39991a3393cd110c62fbd3f709180431e85c  proof nodes 5
  slot 0x000000000000000000000000000000000000000000000000000000000000000a = 0x78eba6a49baff1b1afb55fa4ca26  proof nodes 5

== assembling the live package under live/ and the node transactions

== running the settlement path against the live proofs
=== RUN   TestLiveStateOracle
headers: chain 137 block 98851221 root 0xcbe827b39d83a4280c9fab8e5e68d0d82d552630fe3afd6d7a6238ac5df3ab83
headers: chain 1 blocks 26606159 to 26606163
slot 0x0000000000000000000000000000000000000000000000000000000000000004 of 0x45dDa9cb7c25131DF268515131f647d726f50608 at Polygon block 98851221 = 7411034958572527
slot 0x0000000000000000000000000000000000000000000000000000000000000006 of 0x45dDa9cb7c25131DF268515131f647d726f50608 is empty, verified value 0
TWAP of 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc slot 0x000000000000000000000000000000000000000000000000000000000000000a over 216 seconds: Q112 7488426973112845795039900
TWAP price: 1442218574387510001470 (scaled by 1e18)
storage market cca0250823392fa61ae8526ed2d29f999cc0fc311edac155c69ebccdc8d43ed7 resolved=true outcome=true
average market 25951e33a2aece01bb8759920ed2a8b5030e8e5a66d113bb291fac4a965f1e6c resolved=true outcome=true
state oracle view: (the same registry that the node prints below)
--- PASS: TestLiveStateOracle (0.33s)
ok      ./live 	1.30s

== settling the same markets in a gnodev node at http://127.0.0.1:26657
   headers_and_storage
      headers: 3
      storage market 8146e452d05320f018f6099edefd19483f6a799111132c7cc11229926a49268d value 7411034958572527 outcome true
      OK!
      GAS USED:   234564162
   average_from_proofs
      average market 04f295ba6c7579c002634c61ce620541fe81b4301b417faf1b4c59488785a4fb price 1442218574387510001470 outcome true
      OK!
      GAS USED:   516411077
   average_from_record
      average market 3fa44a6fa81338e21972c2ce5535199fbcbc6262e75b6fe17d5f84aec36dc4dc settled from the record, outcome false
      OK!
      GAS USED:   44385663

== reading the realm views from the node
   # Gauge collateralized markets

   markets: 3

   - Polygon pool liquidity above one at block 98851221
     id: 8146e452d05320f018f6099edefd19483f6a799111132c7cc11229926a49268d
     status: resolved true
     locked: 0 ugnot
     yes supply: 0
     no supply: 0
   - USDC/WETH average at or above 1400 USDC over blocks 26606159 to 26606163
     id: 04f295ba6c7579c002634c61ce620541fe81b4301b417faf1b4c59488785a4fb
     status: resolved true
     locked: 0 ugnot
     yes supply: 0
     no supply: 0
   - USDC/WETH average below 1400 USDC, same range as 04f295ba6c7579c002634c61ce620541fe81b4301b417faf1b4c59488785a4fb
     id: 3fa44a6fa81338e21972c2ce5535199fbcbc6262e75b6fe17d5f84aec36dc4dc
     status: resolved false
     locked: 0 ugnot
     yes supply: 0
     no supply: 0

   # Gauge resolver

   markets: 3
   relayers: 0
   signatures required: false

   ## 8146e452d05320f018f6099edefd19483f6a799111132c7cc11229926a49268d
   - kind: 0
   - threshold: 1
   - reported: false
   - finalized: true
   - outcome: true

   ## 04f295ba6c7579c002634c61ce620541fe81b4301b417faf1b4c59488785a4fb
   - kind: 0
   - threshold: 1400000000000000000000
   - reported: false
   - finalized: true
   - outcome: true

   ## 3fa44a6fa81338e21972c2ce5535199fbcbc6262e75b6fe17d5f84aec36dc4dc
   - kind: 0
   - threshold: 1400000000000000000000
   - reported: false
   - finalized: true
   - outcome: false

   ## Storage markets

   ### 8146e452d05320f018f6099edefd19483f6a799111132c7cc11229926a49268d
   - chain: 137
   - contract: 0x45dDa9cb7c25131DF268515131f647d726f50608
   - slot: 0x0000000000000000000000000000000000000000000000000000000000000004
   - block at least: 98851221
   - threshold: 1
   - value: 7411034958572527
   - settled at block: 98851221

   ## Average markets

   ### 04f295ba6c7579c002634c61ce620541fe81b4301b417faf1b4c59488785a4fb
   - chain: 1
   - contract: 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc
   - blocks: 26606159 to 26606163
   - threshold: 1400000000000000000000
   - average: 7488426973112845795039900
   - price: 1442218574387510001470
   - seconds: 216

   ### 3fa44a6fa81338e21972c2ce5535199fbcbc6262e75b6fe17d5f84aec36dc4dc
   - chain: 1
   - contract: 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc
   - blocks: 26606159 to 26606163
   - threshold: 1400000000000000000000
   - average: 7488426973112845795039900
   - price: 1442218574387510001470
   - seconds: 216

   ## Payout markets

   # Gauge state oracle

   headers: 3
   verified slots: 5
   averages: 1
   relayers: 1
   signatures required: true
   threshold: 1
   owner: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5

   ## Headers

   ### chain 137
   - latest block: 98851221
   - block time: 1796982340
   - state root: 0xcbe827b39d83a4280c9fab8e5e68d0d82d552630fe3afd6d7a6238ac5df3ab83
   - attestations: 1

   ### chain 1
   - latest block: 26606163
   - block time: 1796982383
   - state root: 0x6bf9d4fa82fd440e1e499549745137c398ad6d43035106c852279970de0ae6ca
   - attestations: 1

   ## Verified slots

   ### 0x45dda9cb7c25131df268515131f647d726f50608 slot 0x0000000000000000000000000000000000000000000000000000000000000004
   - chain: 137
   - block: 98851221
   - value: 7411034958572527

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - chain: 1
   - block: 26606159
   - value: 2452557726639503538866175946151426

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x0000000000000000000000000000000000000000000000000000000000000008
   - chain: 1
   - block: 26606159
   - value: 48446542737102064402069851750375759504412012369862798781556254068061385228888

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - chain: 1
   - block: 26606163
   - value: 2452559344139729731240867674769958

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x0000000000000000000000000000000000000000000000000000000000000008
   - chain: 1
   - block: 26606163
   - value: 48446548560450544506608039719886538508707638761638460949733553359950727487090

   ## Averages

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - timestamp slot: 0x0000000000000000000000000000000000000000000000000000000000000008
   - blocks: 26606159 to 26606163
   - seconds: 216
   - average: 7488426973112845795039900

== verifying one live slot through the node
   VerifyHex -> ("7411034958572527" string)
(true bool)
```

## Reading the numbers

The Polygon slot 4 of a Uniswap V3 pool is the active liquidity of the pool, and
the run proves it twice: once inside the test against the header that the test
submitted, and once in the node against the same header. Slot 6 is empty and the
test proves that as well, which exercises the exclusion path.

The Ethereum pair stores the cumulative price of token1 in slot 10 and the packed
reserves with the timestamp of the last update in slot 8. The two blocks are 216
seconds apart by the clock of the pair, and the difference of the counters divided
by those seconds gives an average of 1442.218574387510001470 USDC per WETH. The
storage market asks whether the liquidity is at least one unit, which it is. The
first average market asks whether the price is at or above 1400 USDC, which it is,
and the second asks whether it is below 1400 USDC, which it is not.

The node lists three markets in `r/gauge/pamm`, all resolved. The transaction
that settled the first average market from six proofs used 516 million gas. The
transaction that opened the second average market and settled it from the record
used 44 million gas.

## Refreshing the checked in fixtures

The test suite ships captures that were taken the same way, so that `gno test
./...` needs no network. They live in `p/gauge/mpt/proofs` and are produced with:

```
python3 tools/fetch_eth_proof.py \
  --address 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc \
  --slot 0x8 --slot 0x9 --slot 0xa --blocks 2 --gap-seconds 60 --require-change \
  --gno-out /tmp/pair.gno --gno-package proofs --gno-var EthereumPair
```

`proofs.PolygonCTF` holds the payout slots of three Polymarket conditions in the
ConditionalTokens contract. Section 5 of `docs/STATE-ORACLE-SPEC.md` gives the
slot derivation, and the capture is produced with one `--slot` flag per slot, in
the order YES numerator then denominator for each condition:

```
python3 tools/fetch_eth_proof.py \
  --rpc https://polygon-bor-rpc.publicnode.com --chain-id 137 \
  --address 0x4D97DCd97eC945f40cF65F87097ACe5EA0476045 \
  --slot <numerator> --slot <denominator> ... \
  --gno-out /tmp/ctf.gno --gno-package proofs --gno-var PolygonCTF
```

Only the `var` block of a generated file goes into `proofs.gno`, because the
package already declares `Snapshot`.

A refresh changes the block numbers and the values, so the expected values in
`p/gauge/mpt/mpt_test.gno`, `r/gauge/stateoracle/stateoracle_test.gno`, and
`r/gauge/resolver/payout_test.gno` must be updated in the same commit. The
assertions state exact numbers on purpose: a verifier that returns a plausible
value has not been tested.

## Node rollback check

Every paid entry point takes only MsgCall arguments, so a user pays with one
MsgCall that sends exactly the amount. The paid router entry points (`Buy`,
`MintAndVault`, `FundBudget` and the rest) run their effects first and call
`runtime.AssertOriginCall` at the end of their body. They rely on the chain to
revert the whole message, including its coins, when the call aborts. Unit tests
cannot show this, because `revive` keeps the effects of the aborted call.
`tools/node_rollback_check.sh` checks it on a real node:

```
export GNOROOT=/path/to/gnolang/gno
tools/node_rollback_check.sh      # NODE_PORT=36657 to use another port
```

The script starts its own `gnodev` and refuses a port that is already in use. It
recovers the gnodev deployer key into a temporary key home and sends real
transactions on chain id `dev`. Failing transactions skip simulation, so they are
included in a block and pay the flat fee of 1000000ugnot. After each failure the
script compares the router's ugnot balance, the caller's balance less the fee, and
the router's `Render`, which shows both vault sides, through `vm/qeval`. After
each paid call it compares the balance of the realm that holds the coins and the
position the call creates. The caller's balance after a successful call is checked
against the send plus the flat fee plus the storage fee the transaction reports.
It exits non-zero on any mismatch.

What one run proves:

1. A MsgCall of `router.BootstrapMarket` with `-send 1000000ugnot` and the same
   seed as its argument bootstraps a market, and the market realm receives the
   seed.
2. A MsgCall that sends 250000ugnot to the router and then aborts leaves no coins
   in the router. The chain credits the send before execution and reverts it with
   the message.
3. A MsgRun script that bootstraps a market, sends 250000ugnot to the router and
   then panics leaves the market count, the router balance and the caller balance
   unchanged.
4. A MsgRun script that calls `router.Buy` with `-send` is refused ("collateral can
   only be paid by a direct user call"), and nothing changes.
5. Two paid MsgCalls of `router.MintAndVault` add 100000 shares to each vault side.
6. A paid MsgCall of `router.Buy` whose `minSharesOut` is one share more than the
   buy delivers fails with "insufficient output". The router's balance, the
   caller's balance apart from the fee, and the vault view are unchanged. A
   simulation of the same call (`-simulate only`, not committed) gives the amount.
7. The same Buy with `minSharesOut` equal to that amount succeeds and delivers
   exactly it.
8. One paid MsgCall per realm moves exactly its send: `orderbook.CreateBidPool`,
   `pmrouter.MakeOrder`, `pamm.Deposit`, `pm.BuyYes`,
   `resolver.CreateNumericMarketAndSeed` (threshold `"100"` as a decimal string)
   and `gaspm.CreateMarketAndBuy`. The coins the resolver and gaspm constructors
   receive reach the market realm, and neither keeps any.

A passing run (gno a9d308e):

```
== starting gnodev on 127.0.0.1:36657
   router address: g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53
   caller address: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5

== 1. MsgCall of router.BootstrapMarket seeded with 1000000ugnot
   seeded bootstrap: included at height 3, succeeded
   market: 4dac1f4d636310e65e04ef4032c7ca11974bd7aeef0ea88ac8cf33dbef54b675
   bootstrapped markets: 1 (expected 1) ok
   pamm ugnot: 1000000 (expected 1000000) ok
   caller ugnot: 9999871328000 (expected 9999871328000) ok

== 2. MsgCall that sends 250000ugnot to the router and aborts
   UpdateTwap on an unknown market: included at height 5, failed with "market is not bootstrapped"
   aborted MsgCall: router ugnot: 0 (expected 0) ok
   aborted MsgCall: caller ugnot: 9999870328000 (expected 9999870328000) ok
   aborted MsgCall: router Render unchanged ok

== 3. MsgRun that bootstraps a market, pays the router and panics
   bootstrap then panic: included at height 7, failed with "abort after the effects"
   panicking MsgRun: router ugnot: 0 (expected 0) ok
   panicking MsgRun: caller ugnot: 9999869328000 (expected 9999869328000) ok
   panicking MsgRun: router Render unchanged ok

== 4. MsgRun script that pays router.Buy with -send 250000ugnot
   script payer: included at height 9, failed with "collateral can only be paid by a direct user call"
   script payer: router ugnot: 0 (expected 0) ok
   script payer: caller ugnot: 9999868328000 (expected 9999868328000) ok
   script payer: router Render unchanged ok

== 5. MsgCalls of router.MintAndVault that deposit 100000 shares on each vault side
   MintAndVault keeping YES: included at height 11, succeeded
   MintAndVault keeping NO: included at height 13, succeeded
   vault yes: 100000 (expected 100000) ok
   vault no: 100000 (expected 100000) ok
   pamm ugnot: 1200000 (expected 1200000) ok

== 6. paid MsgCall of router.Buy with 250000ugnot and an unreachable minSharesOut
   simulated Buy: included at height 0, succeeded
   the Buy delivers 464778 YES shares
   Buy with minSharesOut 464779: included at height 15, failed with "insufficient output"
   unreachable Buy: router ugnot: 0 (expected 0) ok
   unreachable Buy: caller ugnot: 9999862032100 (expected 9999862032100) ok
   unreachable Buy: router Render unchanged ok

== 7. the same Buy with minSharesOut 464778
   Buy with minSharesOut 464778: included at height 17, succeeded
   Buy output: 464778 (expected 464778) ok
   caller YES shares: 564778 (expected 564778) ok
   caller ugnot: 9999860772500 (expected 9999860772500) ok

== 8. one paid MsgCall per realm with the exact -send
   orderbook.CreateBidPool: included at height 19, succeeded
   orderbook ugnot: 50000 (expected 50000) ok
   bid depth at 3000 bps: 50000 (expected 50000) ok
   pmrouter.Register: included at height 21, succeeded
   pmrouter.MakeOrder: included at height 23, succeeded
   pmrouter ugnot: 40000 (expected 40000) ok
   caller orders: 1 (expected 1) ok
   pamm.Deposit: included at height 25, succeeded
   pamm ugnot: 1469501 (expected 1469501) ok
   pamm reserve: 1469501 (expected 1469501) ok
   pm.CreateMarket: included at height 27, succeeded
   pm.BuyYes: included at height 29, succeeded
   pm ugnot: 30000 (expected 30000) ok
   caller pm YES shares: 30000 (expected 30000) ok
   resolver.CreateNumericMarketAndSeed: included at height 31, succeeded
   pamm ugnot: 1529501 (expected 1529501) ok
   resolver ugnot: 0 (expected 0) ok
   resolver markets: 1 (expected 1) ok
   gaspm.CreateMarketAndBuy: included at height 33, succeeded
   pamm ugnot: 1629501 (expected 1629501) ok
   gaspm ugnot: 0 (expected 0) ok
   caller gaspm YES shares: 35903 (expected 35903) ok

PASS: every paid MsgCall moved exactly its send, and every failed transaction left the router and the caller unchanged apart from the fee
```
