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
   starts its own gnodev node on that address and stops it at the end, because the
   transactions expect a fresh registry. `SKIP_NODE=1` skips the node part, and
   then only `gno` is required.

```
export GNOROOT=/path/to/gnolang/gno
tools/demo_state_oracle.sh
```

The script takes two to three minutes. Most of that time is the wait between the
two Ethereum blocks that the average needs. When the pair does not trade between
the sampled blocks, the fetch retries, so a run can take several minutes or fail
after six attempts; a longer `GAP_SECONDS` makes an update more likely.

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
      The average covers the time between the last updates that the pair
      recorded at or before the two blocks, not the time between the blocks.
   3. `average_from_record.gno` opens the opposite market, "average below 1400
      USDC", on the same range and settles it from the recorded average with no
      proof.
7. Runs `tools/demo_check_node.py`, which reads `Render("")` of `r/gauge/pamm`,
   `r/gauge/resolver`, and `r/gauge/stateoracle` from the node and asks the node
   to verify one live slot through `r/gauge/stateoracle.VerifyHex`.

No market assumes a side. The test and the run scripts compute the expected
outcome from the verified liquidity and the verified price, so a run in which WETH
averages below 1400 USDC settles the market NO and still passes.

The script exits non zero when a transaction fails, and
`tools/demo_check_node.py` exits non zero unless the node holds three resolved
markets with the same ids and outcomes in `r/gauge/pamm` and `r/gauge/resolver`,
the two average markets settled on opposite sides on the blocks, the value and the
seconds of the one recorded average, each with the price that the average decodes
to at the market's decimals, and a `VerifyHex` call that returns true. A query that
the node answers with an error also fails the run.

## A recorded run

The output below is from one run on 2026-12-11 with `GAP_SECONDS=75`. Block
numbers and values change with every run, which is the point. The first fetch
attempts found no pair update between the sampled blocks, and the public node
briefly reported one block as not found, so the tool retried as designed. The
state oracle view that the test prints is the same registry that the node prints,
so it is shortened here.

```
== fetching live proofs
block 98853696  ts 1796986053  root 0x89fa0b092c07ce8f5690f9401520dd4fd0c5c20c13c356c4085c75a28675a909
  account 0x45dDa9cb7c25131DF268515131f647d726f50608  accountProof nodes 9
  slot 0x0000000000000000000000000000000000000000000000000000000000000004 = 0x1a5cc9e38e61d6  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000006 = 0x0  proof nodes 5
the two blocks carry the same sample, waiting for an update
retry (eth_getProof: {'code': -32001, 'message': 'block not found: 0x195fb90'})
the two blocks carry the same sample, waiting for an update
block 26606467  ts 1796986043  root 0x7b0c761e6da0cb5e850ca07e81689bd554a176764469339a837366f6ee032882
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000000000000000000000000000000000000000000000000000000000000008 = 0x6b1bd2cf000000000123509f57a563b7b55c0000000000000000071e3410420d  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000009 = 0x211cc0e83893401d92d4b185269f00282f1fb946bc4  proof nodes 5
  slot 0x000000000000000000000000000000000000000000000000000000000000000a = 0x78ebf47c96ae2ad9d7e0ac33dfbe  proof nodes 5
block 26606486  ts 1796986271  root 0x93389071de9490f6e7e99c9f55b447ec2080ac88eaf2103ae20e043fc9513679
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000000000000000000000000000000000000000000000000000000000000008 = 0x6b1bd59f000000000123476479a17e5a225c0000000000000000071e6dfa8fc2  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000009 = 0x211cc819eb38a59428e94454fb95013c8cc75630e44  proof nodes 5
  slot 0x000000000000000000000000000000000000000000000000000000000000000a = 0x78ec0614424c676456f46d32a10e  proof nodes 5

== assembling the live package under live/ and the node transactions

== running the settlement path against the live proofs
=== RUN   TestLiveStateOracle
headers: chain 137 block 98853696 root 0x89fa0b092c07ce8f5690f9401520dd4fd0c5c20c13c356c4085c75a28675a909
headers: chain 1 blocks 26606467 to 26606486
slot 0x0000000000000000000000000000000000000000000000000000000000000004 of 0x45dDa9cb7c25131DF268515131f647d726f50608 at Polygon block 98853696 = 7420371570418134
slot 0x0000000000000000000000000000000000000000000000000000000000000006 of 0x45dDa9cb7c25131DF268515131f647d726f50608 is empty, verified value 0
TWAP of 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc slot 0x000000000000000000000000000000000000000000000000000000000000000a over 720 seconds: Q112 7561949179640622834754697
TWAP price: 1456378436300436851760 (scaled by 1e18)
storage market cca0250823392fa61ae8526ed2d29f999cc0fc311edac155c69ebccdc8d43ed7 resolved=true outcome=true
average market 25951e33a2aece01bb8759920ed2a8b5030e8e5a66d113bb291fac4a965f1e6c resolved=true outcome=true
state oracle view: (the same registry that the node prints below)
--- PASS: TestLiveStateOracle (0.32s)
ok      ./live 	1.28s

== settling the same markets in a gnodev node at http://127.0.0.1:26657
   headers_and_storage
      headers: 3
      storage market 0324aaa71c470e565417ebad18e8b52afe966254beb9272087c0563378afb7c0 value 7420371570418134 outcome true
      GAS USED:   234843945
   average_from_proofs
      average market 35dc3e1437eae42c076e97d769c97d0aeec0ea6a98b39a6d8437f826c55eadda price 1456378436300436851760 outcome true
      GAS USED:   517525451
   average_from_record
      average market fb29ea62a1e622c19908f8394ed9527dee1ff288cef93144a1f6133d535546e2 settled from the record, outcome false
      GAS USED:   44615061

== reading the settled state from the node
   # Gauge collateralized markets

   markets: 3

   - Polygon pool liquidity above one at block 98853696
     id: 0324aaa71c470e565417ebad18e8b52afe966254beb9272087c0563378afb7c0
     status: resolved true
     locked: 0 ugnot
     yes supply: 0
     no supply: 0
   - USDC/WETH average at or above 1400 USDC between the pair updates recorded at blocks 26606467 and 26606486
     id: 35dc3e1437eae42c076e97d769c97d0aeec0ea6a98b39a6d8437f826c55eadda
     status: resolved true
     locked: 0 ugnot
     yes supply: 0
     no supply: 0
   - USDC/WETH average below 1400 USDC, same range as 35dc3e1437eae42c076e97d769c97d0aeec0ea6a98b39a6d8437f826c55eadda
     id: fb29ea62a1e622c19908f8394ed9527dee1ff288cef93144a1f6133d535546e2
     status: resolved false
     locked: 0 ugnot
     yes supply: 0
     no supply: 0

   # Gauge resolver

   markets: 3
   relayers: 0
   signatures required: false

   ## 0324aaa71c470e565417ebad18e8b52afe966254beb9272087c0563378afb7c0
   - kind: 0
   - threshold: 1
   - reported: false
   - finalized: true
   - outcome: true

   ## 35dc3e1437eae42c076e97d769c97d0aeec0ea6a98b39a6d8437f826c55eadda
   - kind: 0
   - threshold: 1400000000000000000000
   - reported: false
   - finalized: true
   - outcome: true

   ## fb29ea62a1e622c19908f8394ed9527dee1ff288cef93144a1f6133d535546e2
   - kind: 0
   - threshold: 1400000000000000000000
   - reported: false
   - finalized: true
   - outcome: false

   ## Storage markets

   ### 0324aaa71c470e565417ebad18e8b52afe966254beb9272087c0563378afb7c0
   - chain: 137
   - contract: 0x45dDa9cb7c25131DF268515131f647d726f50608
   - slot: 0x0000000000000000000000000000000000000000000000000000000000000004
   - block at least: 98853696
   - threshold: 1
   - value: 7420371570418134
   - settled at block: 98853696

   ## Average markets

   ### 35dc3e1437eae42c076e97d769c97d0aeec0ea6a98b39a6d8437f826c55eadda
   - chain: 1
   - contract: 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc
   - blocks: 26606467 to 26606486
   - threshold: 1400000000000000000000
   - average: 7561949179640622834754697
   - price: 1456378436300436851760
   - seconds: 720

   ### fb29ea62a1e622c19908f8394ed9527dee1ff288cef93144a1f6133d535546e2
   - chain: 1
   - contract: 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc
   - blocks: 26606467 to 26606486
   - threshold: 1400000000000000000000
   - average: 7561949179640622834754697
   - price: 1456378436300436851760
   - seconds: 720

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
   - latest block: 98853696
   - block time: 1796986053
   - state root: 0x89fa0b092c07ce8f5690f9401520dd4fd0c5c20c13c356c4085c75a28675a909
   - attestations: 1

   ### chain 1
   - latest block: 26606486
   - block time: 1796986271
   - state root: 0x93389071de9490f6e7e99c9f55b447ec2080ac88eaf2103ae20e043fc9513679
   - attestations: 1

   ## Verified slots

   ### 0x45dda9cb7c25131df268515131f647d726f50608 slot 0x0000000000000000000000000000000000000000000000000000000000000004
   - chain: 137
   - block: 98853696
   - value: 7420371570418134

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - chain: 1
   - block: 26606467
   - value: 2452583435589818404254591237742526

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x0000000000000000000000000000000000000000000000000000000000000008
   - chain: 1
   - block: 26606467
   - value: 48446634616600306051450135394755445706647546327384054857038145737609280766477

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - chain: 1
   - block: 26606486
   - value: 2452588880193227745503032261124366

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x0000000000000000000000000000000000000000000000000000000000000008
   - chain: 1
   - block: 26606486
   - value: 48446654027761906399910784101671958151275315570651139850080185869709285691330

   ## Averages

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - timestamp slot: 0x0000000000000000000000000000000000000000000000000000000000000008
   - blocks: 26606467 to 26606486
   - seconds: 720
   - average: 7561949179640622834754697

   VerifyHex -> ("7420371570418134" string) (true bool)
   node state checked: 3 resolved markets, opposite average outcomes, 1 recorded average
```

## Reading the numbers

The Polygon slot 4 of a Uniswap V3 pool is the active liquidity of the pool, and
the run proves it twice: once inside the test against the header that the test
submitted, and once in the node against the same header. Slot 6 is empty and the
test proves that as well, which exercises the exclusion path.

The Ethereum pair stores the cumulative price of token1 in slot 10 and the packed
reserves with the timestamp of the last update in slot 8. The average covers the
seconds between the last updates that the pair recorded at or before the two
blocks, which were 720 seconds apart, while the two block headers were 228
seconds apart. The difference of the counters divided by those 720 seconds gives
an average of 1456.378436300436851760 USDC per WETH. The storage market asks
whether the liquidity is at least one unit, which it is. The first average market
asks whether the price is at or above 1400 USDC, which it is, and the second asks
whether it is below 1400 USDC, which it is not.

The node lists three markets in `r/gauge/pamm`, all resolved, and
`tools/demo_check_node.py` checks that state before the script exits 0. The
transaction that settled the first average market from six proofs used 517
million gas. The transaction that opened the second average market and settled it
from the record used 45 million gas.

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

Before the numbered steps, the script checks that `resolver.Owner`,
`stateoracle.Owner`, `gaspm.Owner`, `pamm.FeeAdmin`, `router.Treasury`, and
`pmrouter.Admin` all return the deployer key. gnodev deploys the packages with
that key, each realm records its deployer in `init`, and the script signs with
the same key, so `pmrouter.Register` in step 8 runs as the administrator.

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
   `pmrouter.MakeOrder`, `pamm.Split`, `pm.BuyYes`,
   `resolver.CreateNumericMarketAndSeed` (threshold `"100"` as a decimal string)
   and `gaspm.CreateMarketAndBuy`. `pamm.Split` raises the market realm's
   reserve by its send and gives the caller as many YES and NO shares. The coins
   the resolver and gaspm constructors receive reach the market realm, and
   neither keeps any. After the last call the market realm's free reserve
   (`pamm.FreeReserve`) is zero.
9. A MsgCall of `pm.CreateMarket` whose resolver argument is `ugnot` fails with
   "invalid resolver", and the pm market count does not change. The chain passes
   an address argument as a string that nothing checks, and the share id
   collision between pm and pamm used this resolver. Before the realm checked
   the address, the same MsgCall created the market.

A passing run (gno a9d308e):

```
== starting gnodev on 127.0.0.1:36657
   router address: g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53
   caller address: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5

== administrators recorded at deployment
   resolver.Owner: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5 (expected g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5) ok
   stateoracle.Owner: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5 (expected g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5) ok
   gaspm.Owner: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5 (expected g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5) ok
   pamm.FeeAdmin: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5 (expected g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5) ok
   router.Treasury: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5 (expected g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5) ok
   pmrouter.Admin: g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5 (expected g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5) ok

== 1. MsgCall of router.BootstrapMarket seeded with 1000000ugnot
   seeded bootstrap: included at height 3, succeeded
   market: fecc8ee8c8bbd27fcfa248865eef1d3528b105a66e8b0f8039dccd4268aa7b41
   bootstrapped markets: 1 (expected 1) ok
   pamm ugnot: 1000000 (expected 1000000) ok
   caller ugnot: 9999861695900 (expected 9999861695900) ok

== 2. MsgCall that sends 250000ugnot to the router and aborts
   UpdateTwap on an unknown market: included at height 5, failed with "market is not bootstrapped"
   aborted MsgCall: router ugnot: 0 (expected 0) ok
   aborted MsgCall: caller ugnot: 9999860695900 (expected 9999860695900) ok
   aborted MsgCall: router Render unchanged ok

== 3. MsgRun that bootstraps a market, pays the router and panics
   bootstrap then panic: included at height 7, failed with "abort after the effects"
   panicking MsgRun: router ugnot: 0 (expected 0) ok
   panicking MsgRun: caller ugnot: 9999859695900 (expected 9999859695900) ok
   panicking MsgRun: router Render unchanged ok

== 4. MsgRun script that pays router.Buy with -send 250000ugnot
   script payer: included at height 9, failed with "collateral can only be paid by a direct user call"
   script payer: router ugnot: 0 (expected 0) ok
   script payer: caller ugnot: 9999858695900 (expected 9999858695900) ok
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
   unreachable Buy: caller ugnot: 9999852400200 (expected 9999852400200) ok
   unreachable Buy: router Render unchanged ok

== 7. the same Buy with minSharesOut 464778
   Buy with minSharesOut 464778: included at height 17, succeeded
   Buy output: 464778 (expected 464778) ok
   caller YES shares: 564778 (expected 564778) ok
   caller ugnot: 9999851140700 (expected 9999851140700) ok

== 8. one paid MsgCall per realm with the exact -send
   orderbook.CreateBidPool: included at height 19, succeeded
   orderbook ugnot: 50000 (expected 50000) ok
   bid depth at 3000 bps: 50000 (expected 50000) ok
   pmrouter.Register: included at height 21, succeeded
   pmrouter.MakeOrder: included at height 23, succeeded
   pmrouter ugnot: 40000 (expected 40000) ok
   caller orders: 1 (expected 1) ok
   pamm.Split: included at height 25, succeeded
   pamm ugnot: 1469501 (expected 1469501) ok
   pamm reserve: 1469501 (expected 1469501) ok
   caller YES shares: 634778 (expected 634778) ok
   caller NO shares: 170000 (expected 170000) ok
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
   pamm free reserve: 0 (expected 0) ok

== 9. MsgCall of pm.CreateMarket whose resolver argument is not an address
   pm.CreateMarket with the resolver ugnot: included at height 35, failed with "invalid resolver"
   pm markets: 1 (expected 1) ok

PASS: every paid MsgCall moved exactly its send, and every failed transaction left the router and the caller unchanged apart from the fee
```
