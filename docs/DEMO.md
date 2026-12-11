# Live demonstration

This document records how to run the cross chain state oracle against a live
chain, and what the run prints. The demonstration covers a storage slot of a
Polygon contract, a two block price average of an Ethereum pair, the settlement of
one market of each kind, and the realm views that a node serves.

## Requirements

1. `gno` and `gnodev` on the path, built from a gnolang/gno checkout, with
   `GNOROOT` pointing at that checkout.
2. `python3` with the `pycryptodome` package, which provides Keccak-256 and
   Ed25519.
3. Outbound HTTPS to a public JSON-RPC node. The defaults are
   `https://ethereum-rpc.publicnode.com` and
   `https://polygon-bor-rpc.publicnode.com`.

```
export GNOROOT=/path/to/gnolang/gno
tools/demo_state_oracle.sh
```

The script takes about two minutes, most of which is the wait between the two
Ethereum blocks that the average needs.

## What the script does

1. Fetches `eth_getProof` for slot 4 and slot 6 of the Polygon Uniswap V3
   USDC/WETH pool, together with the header that roots the answer.
2. Fetches `eth_getProof` for slot 8, slot 9, and slot 10 of the Ethereum Uniswap
   V2 USDC/WETH pair at two blocks, and waits for a block in which the pair
   actually updated its counters.
3. Signs the three headers with one fresh Ed25519 key, so that the run exercises
   the attested path of the registry.
4. Writes the captures into a throwaway package under `live/`, which is ignored by
   git, and runs `gno test ./live -v`. The test registers the relayer, submits
   three headers, verifies two storage slots, verifies the average, opens a
   storage market and an average market, and settles both.
5. Starts `gnodev` when no node is listening, asks the node for `Render("")` on
   all ten realms, and asks the node to verify one live slot through
   `r/gauge/stateoracle.VerifyHex`.

## A recorded run

The output below is from one run on 2026-12-11. Block numbers and values change
with every run, which is the point.

```
== fetching live proofs
block 98829928  ts 1796950401  root 0x47a44aa6256023f738daf0fbe097adfb426aba08c518867b43f8de8abc4ccd9e
  account 0x45dDa9cb7c25131DF268515131f647d726f50608  accountProof nodes 9
  slot 0x0000...0004 = 0x1a5df3260f5be5  proof nodes 6
  slot 0x0000...0006 = 0x0  proof nodes 5
block 26603514  ts 1796950391  root 0xffed6b4ae534de65c42f3e287c77a56040c11e46c6bde957bdb18a5c92cfe2f6
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000...0008 = 0x6b1b4953...071f03938b97  proof nodes 6
  slot 0x0000...0009 = 0x211b5f5e192c48c20d42cd1ad50a332cce4b5135824  proof nodes 5
  slot 0x0000...000a = 0x78e89d0730c86a0cf5c2cb32c82e  proof nodes 5
block 26603518  ts 1796950439  root 0x324f682c5ba1ddc5d683e883e681c14015ca58afc6bcbf1005ab53e76fea19db
  account 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc  accountProof nodes 8
  slot 0x0000...0008 = 0x6b1b49a7...071f0394a281  proof nodes 6
  slot 0x0000...0009 = 0x211b6034be64d054f4e7f96f1e3c82054ebe48c2934  proof nodes 5
  slot 0x0000...000a = 0x78e89f1527dd796721842d77eb66  proof nodes 5

== running the settlement path against the live proofs
=== RUN   TestLiveStateOracle
headers: chain 137 block 98829928 root 0x47a44aa6256023f738daf0fbe097adfb426aba08c518867b43f8de8abc4ccd9e
headers: chain 1 blocks 26603514 to 26603518
slot 0x0000...0004 of 0x45dDa9cb7c25131DF268515131f647d726f50608 at Polygon block 98829928 = 7421648291453925
slot 0x0000...0006 of 0x45dDa9cb7c25131DF268515131f647d726f50608 is empty, verified value 0
TWAP of 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc slot 0x0000...000a over 84 seconds: Q112 7569677003652612321897238
TWAP price: 1457866761067401377643 (scaled by 1e18)
storage market cca02508...d43ed7 resolved=true outcome=true
average market 25951e33...5f1e6c resolved=true outcome=true
state oracle view:
# Gauge state oracle
headers: 3
verified slots: 6
averages: 1
relayers: 1
signatures required: true
threshold: 1
owner: g1democaller0000000000000000000000000000
### chain 137
- latest block: 98829928
- state root: 0x47a44aa6256023f738daf0fbe097adfb426aba08c518867b43f8de8abc4ccd9e
- attestations: 1
### chain 1
- latest block: 26603518
- state root: 0x324f682c5ba1ddc5d683e883e681c14015ca58afc6bcbf1005ab53e76fea19db
- attestations: 1
### 0x45dda9cb...6f50608 slot 0x0000...0004
- chain: 137
- block: 98829928
- value: 7421648291453925
### 0xb4e16d01...8c9dc slot 0x0000...0008
- chain: 1
- block: 26603514
- value: 48445685734317409017531906208690926018956092029531907697368097250718447274903
## Averages
### 0xb4e16d01...8c9dc slot 0x0000...000a
- blocks: 26603514 to 26603518
- seconds: 84
- average: 7569677003652612321897238
--- PASS: TestLiveStateOracle (0.46s)
ok      ./live   3.09s

== asking the node at http://127.0.0.1:26657
starting gnodev for the node checks
   shares: ("# Gauge share ledger\n\nids with supply: 0\n" string)
   amm: ("# Gauge AMM\n\npools: 0\n" string)
   pamm: ("# Gauge collateralized markets\n\nmarkets: 0\n\n" string)
   pm: ("# Gauge parimutuel markets\n\nmarkets: 0\n\n" string)
   router: ("# Gauge router\n\nbootstrapped markets: 0\n" string)
   orderbook: ("# Gauge orderbook\n\nmarkets with levels: 0\n" string)
   pmrouter: ("# Gauge limit orders\n\nmarkets: 0\n" string)
   resolver: ("# Gauge resolver\n\nmarkets: 0\nrelayers: 0\nsignatures required: false\n\n## Storage markets\n\n## Average markets\n" string)
   gaspm: ("# Gauge metric markets\n\nobservations: 0\ncurrent: 0\naverage: 0\nmax: 0\nmin: 0\nspread: 0\npublic creation: true\nmarkets: 0\n" string)
   stateoracle: ("# Gauge state oracle\n\nheaders: 0\nverified slots: 0\naverages: 0\nrelayers: 0\nsignatures required: true\nthreshold: 1\n" string)

== verifying one live slot through the node
   VerifyHex -> ("7421648291453925" string)
(true bool)
```

## Reading the numbers

The Polygon slot 4 of a Uniswap V3 pool is the active liquidity of the pool, and
the run proves it twice: once inside the test against the header that the test
submitted, and once inside the node against the root that the script fetched. Both
reads return 7421648291453925 because both use the same block. Slot 6 is empty and
the run proves that as well, which exercises the exclusion path.

The Ethereum pair stores the cumulative price of token1 in slot 10 and the packed
reserves with the timestamp of the last update in slot 8. The two blocks are 84
seconds apart by the clock of the pair, and the difference of the counters divided
by those seconds gives an average of 1457.866761067401377643 USDC per WETH. The
storage market asks whether the liquidity is above one unit, which it is, and the
average market asks whether the price is above 1400 USDC, which it is.

## Refreshing the checked in fixtures

The test suite ships captures that were taken the same way, so that `gno test
./...` needs no network. They live in `p/gauge/mpt/proofs` and are produced with:

```
python3 tools/fetch_eth_proof.py \
  --address 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc \
  --slot 0x8 --slot 0x9 --slot 0xa --blocks 2 --gap-seconds 60 --require-change \
  --gno-out /tmp/pair.gno --gno-package proofs --gno-var EthereumPair
```

A refresh changes the block numbers and the values, so the expected values in
`p/gauge/mpt/mpt_test.gno` and `r/gauge/stateoracle/stateoracle_test.gno` must be
updated in the same commit. The assertions state exact numbers on purpose: a
verifier that returns a plausible value has not been tested.
