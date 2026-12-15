// Package proofs holds replay data that was captured from live chains.
//
// Every snapshot in this package is the exact answer of eth_getProof on a
// public node together with the state root of the block header that roots it.
// The captures let the test suite run the Merkle Patricia Trie verifier and the
// state oracle against bytes that a real chain produced, without a network
// connection and without trusting the test author to build a trie by hand.
//
// The package carries data only. It imports nothing and it holds no logic, so a
// consumer can read a snapshot and nothing else. tools/fetch_eth_proof.py
// regenerates the file in proofs.gno from the current head of a chain.
//
// The Ethereum pair snapshots come from Uniswap V2 USDC/WETH, where slot 8 packs
// the reserves and the timestamp of the last update, slot 9 holds the cumulative
// price of token0, and slot 10 holds the cumulative price of token1. The Polygon
// snapshot comes from a Uniswap V3 USDC/WETH pool, where slot 4 holds the
// liquidity and slot 6 is empty, which gives the verifier an exclusion proof to
// check. See docs/STATE-ORACLE-SPEC.md for the proof format.
package proofs
