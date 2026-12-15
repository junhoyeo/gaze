# Proof arguments in messages

A MsgCall converts its arguments only into primitive types, byte slices, and byte
arrays, so it cannot pass a `[]string`. The entry points that verify a storage
proof and change state therefore take each proof as one string.

## Entry points

| Realm | Function | Proof arguments, in order |
| --- | --- | --- |
| `r/gaze/stateoracle` | `VerifyAndStoreSlot(cur, chainId, blockNumber, contractAddr, storageSlot, accountProof, storageProof)` | account, storage |
| `r/gaze/stateoracle` | `VerifyAndComputeTwap(cur, chainId, blockA, blockB, contractAddr, cumulativeSlot, timestampSlot, ...)` | account, cumulative, and timestamp proofs at block A, then the same at block B |
| `r/gaze/resolver` | `ResolveFromStateOracle(cur, marketId, accountProof, storageProof)` | account, storage |
| `r/gaze/resolver` | `ResolveTwapFromStateOracle(cur, marketId, ...)` | the six proofs of `VerifyAndComputeTwap` |
| `r/gaze/resolver` | `ResolvePayoutFromStateOracle(cur, marketId, blockNumber, accountProof, numeratorProof, denominatorProof)` | account, YES numerator, denominator |

The read only `VerifySlot` and `VerifyHex` of `r/gaze/stateoracle` keep their
`[]string` lists. A client calls them through `vm/qeval`, whose expression can
hold a list literal.

## Form

A proof string holds the hex nodes that `eth_getProof` returns for that proof
(`accountProof`, or the `proof` of one `storageProof` entry), in the same order,
joined by commas:

```
0xf90211a0d705...,0xf90211a0367c...,0xf8b180a083...
```

- The empty string is a proof with no nodes. The storage proof of an account
  without storage is empty.
- Nothing else is added: no spaces, brackets, or quotes. Every comma separates
  two nodes, so a leading comma or two commas in a row add an empty node.
- `VerifyAndStoreSlot` splits each proof into nodes before verification.
  `DecodeProof` hex-decodes all entries. A non-hex entry fails even if the
  path would not reach that node. Path verification itself stops at the end
  of the key. As with a list, an extra decodable node (including the empty
  node from a trailing comma) is not part of that walk.
- A failed proof aborts with `gaze: PROOF storage proof does not verify
  against the header` and caches nothing.

From the JSON of an `eth_getProof` answer:

```python
account = ",".join(answer["accountProof"])
storage = ",".join(answer["storageProof"][0]["proof"])
```

and the market settles with one MsgCall:

```
gnokey maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver -func ResolveFromStateOracle \
  -args <marketId> -args "$ACCOUNT_PROOF" -args "$STORAGE_PROOF" \
  -gas-fee 1000000ugnot -gas-wanted 300000000 \
  -broadcast -chainid dev -remote 127.0.0.1:26657 <key>
```

## Size and gas

The proofs recorded in `p/gaze/mpt/proofs` give these argument sizes:

| Call | Proof arguments (characters) |
| --- | ---: |
| Storage slot, `PolygonPool` slot 4 | 12,449 |
| Payout, `PolygonCTF` YES condition | 22,296 |
| Average, `EthereumPairA` and `EthereumPairB` | 30,420 |

The default genesis of `gnoland start` allows 1,000,000 bytes per transaction and
3,000,000,000 gas per block, and the chain charges 10 gas per transaction byte
(gnolang/gno a9d308e). In an earlier local run at `29ab4e4`, the MsgCall of
`VerifyAndStoreSlot` with the `PolygonPool` proof was 12,842 bytes and used
130,457,589 gas, and `ResolveFromStateOracle` with the same proof was 12,782
bytes and used 142,590,267 gas. The six proof average is about 31,000 bytes.
`gnokey` passes each `-args` value as one command line argument, and macOS allows
1,048,576 bytes for all arguments and the environment (`getconf ARG_MAX`).

The split costs about 700 gas per character, which adds about 9 million gas to a
storage settlement and about 32 million to a six-proof average. In the two
average settlement tests this increased gas by 7.74 and 7.83 percent over
list arguments. The average uses each of its two account proofs twice, once per slot,
so those strings are split twice. The splitter uses one range loop because
`strings.Split` scans the string twice by index and costs about twelve times
as much in the Gno VM.

## Direct calls against recorded proofs

A fresh local `gnodev` run on 2026-12-14 used the recorded fixtures in
`p/gaze/mpt/proofs`, the code at `79af81d` and gnolang/gno `a9d308e`.
All 23 transactions were direct `MsgCall` messages, including setup. The
node included 22 successes and one expected refusal. We checked 53 results
against the fixtures and fresh `vm/qeval` reads. No public network was used.

The registry required one signature throughout. We used the recorded header
signatures for `EthereumPairA`, `EthereumPairB` and `PolygonPool` from
`r/gaze/stateoracle/stateoracle_test.gno`. The repository has no recorded
signature for the `PolygonCTF` header. A fresh local test relayer signed that
exact captured header using the demo's `attest` function. The header and
proofs came from Polygon, but this signature is local test evidence, not
independent confirmation of finality.

The table lists the nine verification and settlement messages in execution
order. Market creation and header submission were separate transactions.
Bytes are the signed transaction sizes read back from blocks, not the proof
character counts or the length of an unsigned JSON document.

| Local height | Message | Result | Bytes | Gas used |
| ---: | --- | --- | ---: | ---: |
| 19 | `ResolveTwapFromStateOracle` | YES, first average | 30,772 | 476,845,952 |
| 21 | `VerifyAndComputeTwap` | same average | 30,906 | 451,834,859 |
| 25 | `ResolveTwapFromVerifiedAverage` | YES on `price >= 1400` | 335 | 31,727,141 |
| 29 | `ResolveTwapFromVerifiedAverage` | NO on `price < 1400` | 335 | 32,317,589 |
| 33 | `ResolvePayoutFromStateOracle` | YES, 1 of 1 | 22,650 | 314,628,210 |
| 37 | `ResolvePayoutFromStateOracle` | NO, 0 of 1 | 22,190 | 310,183,835 |
| 41 | `ResolvePayoutFromStateOracle` | refused, not reported | 22,217 | 157,543,858 |
| 45 | `ResolveFromStateOracle` | YES, first slot read | 12,782 | 147,311,951 |
| 47 | `VerifyAndStoreSlot` | same slot value | 12,842 | 129,401,707 |

- `EthereumPairA` and `EthereumPairB` are blocks 26,603,408 and 26,603,418.
  Their headers are 120 seconds apart, but the pair timestamps in slot 8 are
  1,796,949,023 and 1,796,949,203. Dividing the change in slot 10 by 180
  gives `7524680556030675728716162` in Q112.112, or
  `1449.200760480787426257` USDC per WETH at the resolver's precision.
  The first settlement verified four slots and stored one average. The direct
  verification at height 21 checked the same proofs again. Only the two
  settlements from the recorded average omitted the proof arguments.
- The three `PolygonCTF` conditions use block 98,850,642 as both the minimum
  and the proof height, and a threshold of `1000000000000000000`. The
  unreported condition had a zero denominator. The transaction at height 41
  failed without storing a payout or resolving the market. It was not a NO.
- `PolygonPool` slot 4 at block 98,829,170 was `7411034958572527`. Here the
  resolver stored the slot first. In the earlier run above the direct slot
  call came first, so the gas figures are not interchangeable.

The largest signed message was 30,906 bytes, 3.09% of the default transaction
limit. A different transaction used the most gas: 476,845,952, or 15.89% of
the default 3-billion block limit. These are comparisons with the default
limits, not measurements on a public chain. This development node allowed
10 billion gas per block. The two settlements from a record left the number
of recorded averages at one, but still reported net storage deltas of 108
and 144 bytes across the involved realms. Counts of records are not byte
measurements. The markets had no funded positions; no redemption or transfer
to a winning holder was tested here.
