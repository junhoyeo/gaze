# Proof arguments in messages

A MsgCall converts its arguments only into primitive types, byte slices, and byte
arrays, so it cannot pass a `[]string`. The entry points that verify a storage
proof and change state therefore take each proof as one string.

## Entry points

| Realm | Function | Proof arguments, in order |
| --- | --- | --- |
| `r/gauge/stateoracle` | `VerifyAndStoreSlot(cur, chainId, blockNumber, contractAddr, storageSlot, accountProof, storageProof)` | account, storage |
| `r/gauge/stateoracle` | `VerifyAndComputeTwap(cur, chainId, blockA, blockB, contractAddr, cumulativeSlot, timestampSlot, ...)` | account, cumulative, and timestamp proofs at block A, then the same at block B |
| `r/gauge/resolver` | `ResolveFromStateOracle(cur, marketId, accountProof, storageProof)` | account, storage |
| `r/gauge/resolver` | `ResolveTwapFromStateOracle(cur, marketId, ...)` | the six proofs of `VerifyAndComputeTwap` |
| `r/gauge/resolver` | `ResolvePayoutFromStateOracle(cur, marketId, blockNumber, accountProof, numeratorProof, denominatorProof)` | account, YES numerator, denominator |

The read only `VerifySlot` and `VerifyHex` of `r/gauge/stateoracle` keep their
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
- A failed proof aborts with `gauge: PROOF storage proof does not verify
  against the header` and caches nothing.

From the JSON of an `eth_getProof` answer:

```python
account = ",".join(answer["accountProof"])
storage = ",".join(answer["storageProof"][0]["proof"])
```

and the market settles with one MsgCall:

```
gnokey maketx call -pkgpath gno.land/r/gauge/resolver -func ResolveFromStateOracle \
  -args <marketId> -args "$ACCOUNT_PROOF" -args "$STORAGE_PROOF" \
  -gas-fee 1000000ugnot -gas-wanted 300000000 \
  -broadcast -chainid dev -remote 127.0.0.1:26657 <key>
```

## Size and gas

The proofs recorded in `p/gauge/mpt/proofs` give these argument sizes:

| Call | Proof arguments (characters) |
| --- | ---: |
| Storage slot, `PolygonPool` slot 4 | 12,449 |
| Payout, `PolygonCTF` YES condition | 22,296 |
| Average, `EthereumPairA` and `EthereumPairB` | 30,420 |

The default genesis of `gnoland start` allows 1,000,000 bytes per transaction and
3,000,000,000 gas per block, and the chain charges 10 gas per transaction byte
(gnolang/gno a9d308e). On a local gnodev node, the MsgCall of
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
