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

This transcript predates the exact-block rule for storage markets. In the
current resolver the storage section prints `- block: N` once. The two older
lines, `- block at least:` and `- settled at block:`, show the same height in
this run. Only a payout market still accepts a block above its minimum.

The output below is from one run on 2026-12-13 with `GAP_SECONDS=75`. Block
numbers and values change with every run, which is the point. The first three
fetch attempts found no pair update between the sampled blocks, so the tool
retried as designed. The state oracle view that the test prints is the same
registry that the node prints, so it is shortened here. The market ids are those
of the share id scheme in README section 2.5: the resolver creates each market in
`r/gauge/pamm`, which hashes its package path and length prefixed fields.

```
== fetching live proofs
block 98963238  ts 1797150373  root 0x7ab3d9f7598dc67c270f185ff2499930c51bc1ad136a4bfa2ac8583b95b429ba
  account 0x45dDa9cb7c25131DF268515131f647d726f50608  accountProof nodes 9
  slot 0x0000000000000000000000000000000000000000000000000000000000000004 = 0x1a1eb9d6dd86b7  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000006 = 0x0  proof nodes 5
the two blocks carry the same sample, waiting for an update
the two blocks carry the same sample, waiting for an update
the two blocks carry the same sample, waiting for an update
block 26620128  ts 1797150371  root 0xa0a2088d9bbc2c2cadec27ed5f85436a90f4aef86805b63e4afac5186f54ded8
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000000000000000000000000000000000000000000000000000000000000008 = 0x6b1e567f00000000011fd42df99e7bfb15eb000000000000000007319f108b6e  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000009 = 0x21232c72dc78f79a288ea099eeb68a523987aa0dd18  proof nodes 5
  slot 0x000000000000000000000000000000000000000000000000000000000000000a = 0x78fbb667be665d76c5615fd70186  proof nodes 5
block 26620153  ts 1797150671  root 0x1ef03695cc563cbb94774457d84de1b5ab5ed7b7aca260f230d40c6f38e4b9a1
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000000000000000000000000000000000000000000000000000000000000008 = 0x6b1e57cf00000000011fd3f7f980cddfb35d00000000000000000731a06b18f9  proof nodes 6
  slot 0x0000000000000000000000000000000000000000000000000000000000000009 = 0x21232fbb14e3395ae4661fcebbe4a69410401a26af8  proof nodes 5
  slot 0x000000000000000000000000000000000000000000000000000000000000000a = 0x78fbbecd946a48d89a2824c5c0a6  proof nodes 5

== assembling the live package under live/ and the node transactions

== running the settlement path against the live proofs
=== RUN   TestLiveStateOracle
headers: chain 137 block 98963238 root 0x7ab3d9f7598dc67c270f185ff2499930c51bc1ad136a4bfa2ac8583b95b429ba
headers: chain 1 blocks 26620128 to 26620153
slot 0x0000000000000000000000000000000000000000000000000000000000000004 of 0x45dDa9cb7c25131DF268515131f647d726f50608 at Polygon block 98963238 = 7352132917102263
slot 0x0000000000000000000000000000000000000000000000000000000000000006 of 0x45dDa9cb7c25131DF268515131f647d726f50608 is empty, verified value 0
TWAP of 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc slot 0x000000000000000000000000000000000000000000000000000000000000000a over 336 seconds: Q112 7735095967501416796055210
TWAP price: 1489725294651993595539 (scaled by 1e18)
storage market 40090c5f0a64c24097ce917729816beb7cec05c9d9955eb8c87652bd90b96043 resolved=true outcome=true
average market 81dc7c11581cac5d5deaafdf553c115da34886d65aa8c80ec1797f4b9ef0d6b8 resolved=true outcome=true
state oracle view: (the same registry that the node prints below)
--- PASS: TestLiveStateOracle (0.32s)
ok      ./live 	1.20s

== settling the same markets in a gnodev node at http://127.0.0.1:26657
   headers_and_storage
      headers: 3
      storage market 2d7cff00d7ee03c70cba34aad23002f729121504effac0ad905a84e2ea13bd50 value 7352132917102263 outcome true
      GAS USED:   237274147
   average_from_proofs
      average market 904a3ba243f6da4ef8203f6ce3694f651e45f81254dedc7194ed42e6ec2f1086 price 1489725294651993595539 outcome true
      GAS USED:   520774025
   average_from_record
      average market 951efee5fde04cca4b1730c3ed9d31175b22fa2c8f756e3a0151bc809f20a464 settled from the record, outcome false
      GAS USED:   48956970

== reading the settled state from the node
   # Gauge collateralized markets

   markets: 3

   - Polygon pool liquidity above one at block 98963238
     id: 2d7cff00d7ee03c70cba34aad23002f729121504effac0ad905a84e2ea13bd50
     status: resolved true
     locked: 0 ugnot
     yes supply: 0
     no supply: 0
   - USDC/WETH average at or above 1400 USDC between the pair updates recorded at blocks 26620128 and 26620153
     id: 904a3ba243f6da4ef8203f6ce3694f651e45f81254dedc7194ed42e6ec2f1086
     status: resolved true
     locked: 0 ugnot
     yes supply: 0
     no supply: 0
   - USDC/WETH average below 1400 USDC, same range as 904a3ba243f6da4ef8203f6ce3694f651e45f81254dedc7194ed42e6ec2f1086
     id: 951efee5fde04cca4b1730c3ed9d31175b22fa2c8f756e3a0151bc809f20a464
     status: resolved false
     locked: 0 ugnot
     yes supply: 0
     no supply: 0

   # Gauge resolver

   markets: 3
   relayers: 0
   signatures required: false

   ## 2d7cff00d7ee03c70cba34aad23002f729121504effac0ad905a84e2ea13bd50
   - kind: 0
   - threshold: 1
   - reported: false
   - finalized: true
   - outcome: true

   ## 904a3ba243f6da4ef8203f6ce3694f651e45f81254dedc7194ed42e6ec2f1086
   - kind: 0
   - threshold: 1400000000000000000000
   - reported: false
   - finalized: true
   - outcome: true

   ## 951efee5fde04cca4b1730c3ed9d31175b22fa2c8f756e3a0151bc809f20a464
   - kind: 0
   - threshold: 1400000000000000000000
   - reported: false
   - finalized: true
   - outcome: false

   ## Storage markets

   ### 2d7cff00d7ee03c70cba34aad23002f729121504effac0ad905a84e2ea13bd50
   - chain: 137
   - contract: 0x45dDa9cb7c25131DF268515131f647d726f50608
   - slot: 0x0000000000000000000000000000000000000000000000000000000000000004
   - block at least: 98963238
   - threshold: 1
   - value: 7352132917102263
   - settled at block: 98963238

   ## Average markets

   ### 904a3ba243f6da4ef8203f6ce3694f651e45f81254dedc7194ed42e6ec2f1086
   - chain: 1
   - contract: 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc
   - blocks: 26620128 to 26620153
   - decimals: 12
   - threshold: 1400000000000000000000
   - average: 7735095967501416796055210
   - price: 1489725294651993595539
   - seconds: 336

   ### 951efee5fde04cca4b1730c3ed9d31175b22fa2c8f756e3a0151bc809f20a464
   - chain: 1
   - contract: 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc
   - blocks: 26620128 to 26620153
   - decimals: 12
   - threshold: 1400000000000000000000
   - average: 7735095967501416796055210
   - price: 1489725294651993595539
   - seconds: 336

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
   - latest block: 98963238
   - block time: 1797150373
   - state root: 0x7ab3d9f7598dc67c270f185ff2499930c51bc1ad136a4bfa2ac8583b95b429ba
   - attestations: 1

   ### chain 1
   - latest block: 26620153
   - block time: 1797150671
   - state root: 0x1ef03695cc563cbb94774457d84de1b5ab5ed7b7aca260f230d40c6f38e4b9a1
   - attestations: 1

   ## Verified slots

   ### 0x45dda9cb7c25131df268515131f647d726f50608 slot 0x0000000000000000000000000000000000000000000000000000000000000004
   - chain: 137
   - block: 98963238
   - value: 7352132917102263

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - chain: 1
   - block: 26620128
   - value: 2453831872919565639147028345192838

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x0000000000000000000000000000000000000000000000000000000000000008
   - chain: 1
   - block: 26620128
   - value: 48451077184451905802477725901661173220681562248090284957762199610039454436206

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - chain: 1
   - block: 26620153
   - value: 2453834471911810719623071819743398

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x0000000000000000000000000000000000000000000000000000000000000008
   - chain: 1
   - block: 26620153
   - value: 48451086242993985965092696830856492154941575936211636701747911133221314304249

   ## Averages

   ### 0xb4e16d0168e52d35cacd2c6185b44281ec28c9dc slot 0x000000000000000000000000000000000000000000000000000000000000000a
   - timestamp slot: 0x0000000000000000000000000000000000000000000000000000000000000008
   - blocks: 26620128 to 26620153
   - seconds: 336
   - average: 7735095967501416796055210

   VerifyHex -> ("7352132917102263" string) (true bool)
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
blocks, which were 336 seconds apart, while the two block headers were 300
seconds apart. The difference of the counters divided by those 336 seconds gives
an average of 1489.725294651993595539 USDC per WETH. The storage market asks
whether the liquidity is at least one unit, which it is. The first average market
asks whether the price is at or above 1400 USDC, which it is, and the second asks
whether it is below 1400 USDC, which it is not.

The node lists three markets in `r/gauge/pamm`, all resolved, and
`tools/demo_check_node.py` checks that state before the script exits 0. The
transaction that settled the first average market from six proofs used 521
million gas. The transaction that opened the second average market and settled it
from the record used 49 million gas.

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
   The pool has less than 1,800 seconds of two-sided history, so the vault
   offers no shares. This is independent of the informational TWAP view.
6. A paid MsgCall of `router.Buy` whose `minSharesOut` is one share more than the
   buy delivers fails with "insufficient output". The router's balance, the
   caller's balance apart from the fee, and the vault view are unchanged. A
   simulation of the same call (`-simulate only`, not committed) gives the amount.
7. The same Buy with `minSharesOut` equal to that amount succeeds and delivers
   exactly the quoted output. The AMM fills the buy (source `amm`) and the
   vault's YES side keeps its 100000 shares. A full history also needs
   enough depth to make an offer.
8. One paid MsgCall per realm moves exactly its send: `orderbook.CreateBidPool`,
   `pmrouter.MakeOrder`, `pamm.Split`, `pm.BuyYes`,
   `resolver.CreateNumericMarketAndSeed` (threshold `"100"` as a decimal string)
   and `gaspm.CreateMarketAndBuy`. `pamm.Split` raises the market realm's
   reserve by its send and gives the caller as many YES and NO shares. The coins
   the resolver and gaspm constructors receive reach the market realm, and
   neither keeps any. After the last call the market realm's free reserve
   (`pamm.FreeReserve`) is zero.
   Step **8b** then uses this same signer as maker and taker. It checks that
   a 12-ugnot bid for 20 YES shares ranks ahead of the existing bid. A routed
   sale of three shares pays 1, and a direct sale of one more pays 1. The
   maker claims four shares and gets 10 ugnot back on cancellation. In the
   pooled book a five-share ask at 4,000 bps first sells one share for 1.
   A sweep buys the remaining four for 1, returns 1 of its 2 ugnot and
   leaves the provider 2 to claim. The script checks the quotes, balances,
   live index and fill events. These are accounting checks, not trades
   between independent parties.
9. A MsgCall of `pm.CreateMarket` whose resolver argument is `ugnot` fails with
   "invalid resolver", and the pm market count does not change. The chain passes
   an address argument as a string that nothing checks, and the share id
   collision between pm and pamm used this resolver. Before the realm checked
   the address, the same MsgCall created the market.
10. A 60,000-share YES deposit and a 40,000-share NO deposit stay in the
    router across early close, allocation and finalization. The script derives
    the expected shares of a 90,000 ugnot pot from the block timestamps. It
    compares the aggregate and owner scores, allocation, zero merged pairs,
    original cooldowns, both owners' positions, actual balances and a repeated
    finalization. One of the two owners never signs a transaction.
11. A second market resolves NO. Calling `FinalizeMarket` before explicit
    budget settlement keeps the 50,000-share deposit and the 30,000 ugnot
    reward. Calling settlement afterwards allocates nothing more.
12. A market without providers sends its 25,000 ugnot budget to the treasury
    once. The router still holds the previous markets' rewards, and the
    first market's two inventories have not changed.
13. Using direct `MsgCall` messages, the signer sells 70 parimutuel shares,
    reports a metric and sets a resolver threshold of
    `123456789012345678901234567890`, sets a 100-share allowance and revokes
    it, and deposits 100 YES. The VM refuses a second approval with an extra
    1 ugnot send. The account pays only the fee and the allowance remains zero.
    An immediate withdrawal fails with
    `WITHDRAWAL_TOO_SOON` and leaves the deposit intact. `CreatorOf` identifies
    the signer on markets opened through each of the three factories.
14. Two messages in one signed transaction buy 500 NO for 500 ugnot on the
    par market in step 8 and sell 200 of them. The signer holds 300 NO. A
    second transaction repeats the buy, then tries to sell 801, one share
    more than the signer would hold. The sale fails. The buy rolls back with
    it: the signer still has 300 NO, the pot, NO supply and realm balance are
    unchanged, and the signer has paid only the fee.

The script uses measured chain times. Pot splits can differ across runs.
These transactions exercise earned rights, not the later withdrawal or
claim after six hours. The realm tests advance simulated time for those
checks and for vault fills after the 30-minute warm-up, and the wall-clock
soak below waits for both on a real node.

### Reading the local vault proof

`NODE_PORT=36657 tools/check_vault.sh` combines the model, the Gno tests and
this node run. The node runs the repository's normal market and custody code,
not a reference implementation or a simulation of the chain clock.

Here is an example from a local `gnodev` run (Gno `a9d308e`). In step 10 the
first deposit was at chain second 1797171378, the second at 1797171379, and
trading stopped at 1797171381. The seeded pool remained at even odds.

| Position | Shares | Earned seconds | Share-seconds | Budget (ugnot) |
| --- | ---: | ---: | ---: | ---: |
| YES, inactive holder | 60,000 | 3 | 180,000 | 62,307 |
| NO, signer | 40,000 | 2 | 80,000 | 27,693 |

The YES side receives `floor(90000 * 180000 / 260000) = 62307`. The NO side
receives the other 27,693. A split by closing inventory alone would instead
pay 54,000 and 36,000. Reading both positions immediately after close showed
62,307 and 27,693 while the entire 90,000 was still unallocated in storage.
The first settlement allocated those exact amounts and merged zero pairs.
Both deposits and both rewards remained on the books after finalization;
repeating it paid zero and emitted no second terminal event.

Selected output from the earlier 192-check run (amounts in base units).
The current script also requires 46 checks in step 8b, 24 in step 13 and 11
in step 14, for 273 total:

```text
== 1. MsgCall of router.BootstrapMarket seeded with 1000000ugnot
== 2. MsgCall that sends 250000ugnot to the router and aborts
== 3. MsgRun that bootstraps a market, pays the router and panics
== 4. MsgRun script that pays router.Buy with -send 250000ugnot
== 5. MsgCalls of router.MintAndVault that deposit 100000 shares on each vault side
== 6. paid MsgCall of router.Buy with 250000ugnot and an unreachable minSharesOut
   QuoteBuy shares and vault shares: 448798 0 (expected 448798 0) ok
== 7. the same Buy with minSharesOut 448798
   Buy output: 448798 (expected 448798) ok
   Buy source: amm (expected amm) ok
   vault yes after the Buy: 100000 (expected 100000) ok
== 8. one paid MsgCall per realm with the exact -send
   pamm free reserve: 0 (expected 0) ok
== 9. MsgCall of pm.CreateMarket whose resolver argument is not an address
== 10. a closable market finalizes while both of its providers keep their deposits
   bootstrap at 1797171378, YES deposit at 1797171378, NO deposit at 1797171379, close at 1797171381
   expected pots: YES 62307, NO 27693, unallocated 0
   inactive provider's position before settlement: 60000 0 62307 (expected 60000 0 62307) ok
   signer's position before settlement: 0 40000 27693 (expected 0 40000 27693) ok
   incentive state before settlement: false 0 0 0 90000 (expected false 0 0 0 90000) ok
   budget before settlement: 90000 (expected 90000) ok
   pairs merged: 0 (expected 0) ok
   allocated by the repeat: 0 (expected 0) ok
   FinalizeMarket: paid to the treasury: 0 (expected 0) ok
   FinalizeMarket: MarketFinalized events: 1 (expected 1) ok
   repeated FinalizeMarket: paid to the treasury: 0 (expected 0) ok
   repeated FinalizeMarket: MarketFinalized events: 0 (expected 0) ok
   inactive provider's position after the repeat: 60000 0 62307 (expected 60000 0 62307) ok
   signer's position after the repeat: 0 40000 27693 (expected 0 40000 27693) ok
== 11. a closable market finalized before any settlement keeps its provider's deposit and reward
   bootstrap at 1797171386, NO deposit at 1797171386, close at 1797171388
   signer's position before FinalizeMarket: 0 50000 30000 (expected 0 50000 30000) ok
   FinalizeMarket before any settlement: paid to the treasury: 0 (expected 0) ok
   FinalizeMarket before any settlement: MarketFinalized events: 1 (expected 1) ok
   signer's position after the settlement: 0 50000 30000 (expected 0 50000 30000) ok
== 12. a closable market whose budget no provider earned pays it to the treasury once
   FinalizeMarket: paid to the treasury: 25000 (expected 25000) ok
   FinalizeMarket: MarketFinalized events: 1 (expected 1) ok
   repeated FinalizeMarket: paid to the treasury: 0 (expected 0) ok
   repeated FinalizeMarket: MarketFinalized events: 0 (expected 0) ok
   router ugnot held for the rewards of steps 10 and 11: 120000 (expected 120000) ok
PASS: 192 checks. Every paid MsgCall moved exactly its send, every failed transaction left the router and the caller unchanged apart from the fee, and every finalization kept the deposits and rewards and paid the treasury only what no one owns, once
```

## Wall-clock soak

The node rollback check finishes within minutes, so it cannot reach the vault's
1,800-second price window or the six-hour withdrawal cooldown.
`tools/node_soak_check.py` waits for both on a real node. It requests empty blocks
at one-second intervals so chain time follows the machine's clock even when
there are no transactions. It does not advance the clock itself.

```
export GNOROOT=/path/to/gnolang/gno
python3 tools/node_soak_check.py start  --dir RUN   # --port 46119 by default
python3 tools/node_soak_check.py resume --dir RUN   # about six hours
python3 tools/node_soak_check.py status --dir RUN
python3 tools/node_soak_check.py stop   --dir RUN
```

`start` copies `p/`, `r/` and `gnowork.toml` into `RUN/src`, records their
digest and the commits of the repository and of GNOROOT, and starts gnodev from
that copy in its own session, so the node keeps running after the command
exits. If the port is in use, it stops after creating only `RUN/runner.lock`,
and the same `RUN` can be retried. It then sends the setup:

- a seeded `BootstrapMarket` whose resolver is the signer, closable early,
  with its close three days away;
- one `MintAndVault` that deposits 100,000 YES shares for the signer. It lands
  more than 12 hours before the scheduled close, so it starts a six-hour
  cooldown, and it is the signer's only deposit;
- a 90,000 ugnot budget;
- a Buy before the price window is ready, which only the AMM fills.

`resume` has to start early enough to observe the vault before the price
window opens, 30 minutes after bootstrap. The runner needs at least one
successful observation in the five minutes before that gate, and another
in the five minutes before the cooldown expires. `resume` checks that the
node belongs to this run, reads the views it needs and simulates the claim
and withdrawal without sending them. It then runs three phases on chain time:

1. The reads in the five minutes before the window is ready show no vault
   offer. 1,800 seconds after the bootstrap, the vault offers all but one share
   at the price that the setup's reserves give. A Buy of exactly 50,000 shares
   is filled by the vault alone. The resolver closes the market early and
   resolves it YES. Before anything freezes the budget, the views show the
   whole budget as the signer's reward. `FinalizeMarket` pays the treasury
   nothing and keeps the deposit recorded. A claim and a withdrawal are
   refused.
2. Five minutes before the cooldown ends, the same claim and withdrawal are
   refused again, and both land before it ends.
3. The reads in the five minutes before the cooldown ends show it counting
   down. When the cooldown ends, six hours after the deposit, the withdrawal
   and the claim pay exactly what `PreviewVaultWithdrawal` and `PositionOf`
   showed. Repeated calls pay nothing, and the router holds what it held before
   the bootstrap.

The runner requests 200,000,000 gas for each transaction and preflight
simulation. The fee stays at 1,000,000 ugnot. Preflight cannot measure the
cost of a successful withdrawal: the cooldown still prevents that path.

Only `tx` records have a positive inclusion height and a transaction hash.
A missing height or hash produces `tx-not-included` with the client output,
not a verified receipt. It stops the phase. If the output was incomplete,
this alone cannot prove the transaction did not land. Check the blocks and
balances before taking any further action. Do not treat an event or storage
amount from a simulation as an executed change.

A timeout during submission or a failed block lookup can leave the phase in
`sending` without a receipt line. This is also an unknown outcome. Do not
start a second submission on the assumption that the first one failed.

`RUN/receipts.jsonl` has one line per check, view, transaction, heartbeat, gate
and other event. Each line has the machine's wall time when it was written. A
view also has the chain time its query read, which is the time of the node's
latest block. A transaction has the wall time it was sent, the height of the
block that included it and that block's time. A heartbeat or a gate has the
latest height and its chain time. A check has its label and its expected and
actual values, but no height or chain time of its own. Share reads have no
height or chain time, and ugnot balance reads have no line of their own: they
appear only as values in checks. A read near a gate that does not reach the
node is recorded as a read error and is not counted. `RUN/state.json` keeps the
phases and the values that later phases need.

A phase can be interrupted and resumed while it waits. Once it reaches its
gate, or a read before the gate shows a mismatch, an interruption ends the run,
so a restart cannot drop what the phase saw. A transaction that does not end
as required also ends the run. The chain is in memory, so a run whose node
stops cannot continue.

The signer is gnodev's default deployer, whose mnemonic is public. The runner
keeps its key only in a temporary key home. This one development identity is
the signer, the buyer, the liquidity provider, the resolver and the treasury,
and every recipient argument names it or defaults to it. The balance checks
cannot tell these roles apart, so the soak does not show that the router pays
the right recipient when they are different accounts.

The runner's offline unit tests replace the node, gnokey and the clock with
fakes: `python3 tools/node_soak_check_test.py`.

The runner now sends `WithdrawFromVault` as a direct MsgCall with the
share quantity in base units and the development signer as recipient.
It reads the two returned values separately. The earlier withdrawal below
used a MsgRun because the amount was then a pointer argument. Its gas cost
is not an estimate for the direct call.

With position removal, the claim in this scenario is the last collection.
The runner also checks the `VaultPositionClosed` event with both final scores
and checks that `ScoreOf` then reads zero. Repeating the withdrawal must
report no position. These two additional checks make 131 in a complete run
of the current script. The historical run below predates this behavior.

### Observed withdrawal and claim, December 13–14, 2026 UTC

**The runner stopped in the payout phase.** The withdrawal and claim below
were then executed and checked in a separate follow-up on the same chain.
The first three phases passed 37, 51 and 9 checks. We did not get an
uninterrupted 129-check pass.

The deposit landed at 21:47:47 UTC. Although the resolver closed the market
early, the withdrawal cooldown ran until 03:47:47 UTC the next day. No vault
offer appeared in 60 observations before the window opened. At 1,804 seconds
the runner observed 99,999 YES offered at 5,302 bps. The vault sold 50,000
YES for 26,510 ugnot. The owner supplied all qualifying share-time, so it
also earned the 90,000 ugnot incentive budget. The final early claim and
withdrawal landed 298 and 297 seconds before expiry. The countdown matched
chain time in all 60 pre-expiry reads in the last phase.

Once the cooldown read zero, the preview showed 50,000 YES and the position
showed 116,510 ugnot to claim. The client's first withdrawal simulation needed
103,604,462 gas, above its 100,000,000 limit. It reported height zero and no
transaction hash. Its event and storage output were provisional. The old
parser even took the word `Enter` on the next line for the empty hash. No
transaction landed. We checked the original node identity, deposit, shares,
claim, signer and router balances before sending anything else. None of those
balances had changed.

The follow-up requested 200,000,000 gas, below this node's 10,000,000,000
block limit. The same withdrawal script passed simulation, then the signed
withdrawal and claim both landed. The elapsed time includes the investigation
and the follow-up, not an extra delay imposed by the vault. The follow-up
sent both repeat calls and checked the router balance. An omitted fee constant
in the separate driver interrupted its last checks. We checked the signer's
balance for both fees and sent only the remaining finalization in a second
step. No successful withdrawal or claim was resent for that step.

Here are all 18 included transactions. Seconds are block timestamps relative
to the deposit, in whole seconds. Gas measures computation. Net storage is the
storage charge minus the release. The flat fee was 1,000,000 ugnot per
included transaction, including each of the six expected refusals.

| Local block | Seconds | Operation | Return or status | Gas | Net storage (ugnot) |
| ---: | ---: | --- | --- | ---: | ---: |
| 4 | 0 | Seed the market | included | 54,111,526 | 9,125,600 |
| 6 | 0 | Deposit YES | included | 44,984,333 | 2,926,900 |
| 8 | 0 | Fund the incentive | included | 15,821,870 | 0 |
| 10 | 1 | Buy before the window | 97278 amm | 63,394,008 | 516,500 |
| 1,647 | 1,806 | Buy from the vault | 50000 otc | 45,909,867 | 169,200 |
| 1,649 | 1,806 | Close early | included | 14,259,673 | 500 |
| 1,651 | 1,807 | Resolve YES | included | 13,450,988 | 0 |
| 1,653 | 1,808 | Finalize | 0 | 31,158,098 | 0 |
| 1,655 | 1,808 | Repeat finalization | 0 | 19,757,224 | 0 |
| 1,657 | 1,808 | Early claim | refused | 11,095,138 | 0 |
| 1,659 | 1,809 | Early withdrawal | refused | 21,253,350 | 0 |
| 19,321 | 21,302 | Claim near expiry | refused | 11,095,138 | 0 |
| 19,323 | 21,303 | Withdraw near expiry | refused | 21,253,350 | 0 |
| 19,803 | 21,831 | Withdraw YES | 50000 116510 | 103,604,462 | -337,500 |
| 19,805 | 21,832 | Claim proceeds | 116510 | 21,440,958 | 1,200 |
| 19,807 | 21,832 | Repeat claim | refused | 16,268,444 | 0 |
| 19,809 | 21,832 | Repeat withdrawal | refused | 22,358,589 | 0 |
| 19,860 | 21,887 | Finalize after collection | 0 | 20,607,588 | 0 |

The withdrawal increased the signer's YES balance from 147,278 to 197,278
and left 116,510 ugnot pending. Only the claim transferred that collateral.
The router balance fell from 116,510 to zero. The signer received the transfer
but its balance fell by 884,690 ugnot: 116,510 minus the fee and 1,200 for
storage. The final check found no shares or collateral in the router. A zero
balance does not prove that a position record was removed.

We compared all 18 signed transaction hashes, heights, timestamps, execution
results, gas, net storage and events with the node's blocks and execution
results. The cumulative counts in those blocks went from 1 to 18 without a
gap. The original attempt at height zero is not one of these 18 transactions.
This was one local development account in all roles.

The 144 captured files (`p/`, `r/` and `gnowork.toml`) matched `c68d0c9`
and `0568a0e`. The Gno checkout was `a9d308e`. Setup used the runner at
`c68d0c9`. Monitoring began at `c0791d6` and restarted twice with `42964ec`
before the first observation period. The node, market and deposit stayed in place. The follow-up used the
payout checks from `1f8a0b3` with the higher gas request. The withdrawal used
MsgRun and the claim used MsgCall. This is not a six-hour run of the revised
runner or later realm interfaces.

At `fdc1431`, the reviewed head of the gas change, these router files
`vault.gno`, `vaultside.gno`, `settlement.gno`, `budget.gno`, `price.gno` and
`liquidity.gno` were byte-for-byte the same. The entry points for withdrawal,
claim and finalization also matched. Other code changed in the meantime,
including how an AMM buy reads the pool's effective price impact ceiling.
Identical vault files alone cannot establish identical transaction results
or gas costs on a different build. The later wallet interface changed
`WithdrawFromVault` to take an `int64`, added checks for explicit recipients
and updated calls across realm boundaries. The position cleanup change also
postdates this measurement.
