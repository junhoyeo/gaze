#!/usr/bin/env python3
"""Fetch Ethereum style state proofs and print them in a form that Gno can read.

The state oracle in this repository verifies an eth_getProof answer against the
state root of a block header. This tool produces that pair of facts: it pins a
block, asks a public JSON-RPC node for the header root, and asks for the account
and storage proofs of one contract at one or more storage slots. It then checks
the answer against the node with eth_getStorageAt so that a stale or partial
answer is rejected before it reaches a test or a demo.

Two outputs are supported. The JSON output keeps every field for inspection. The
Gno output writes a fixture file that a package can compile, which is how the
test suite replays real mainnet bytes.

  python3 tools/fetch_eth_proof.py \\
    --rpc https://ethereum-rpc.publicnode.com --chain-id 1 \\
    --address 0xB4e16d0168e52d35CaCD2c6185b44281Ec28C9Dc \\
    --slot 0x8 --slot 0x9 --slot 0xa --blocks 2 --gap-seconds 60 \\
    --out /tmp/pair.json --gno-out p/gaze/mpt/fixtures_test.gno \\
    --gno-package mpt --gno-var liveEthereumPair

The script needs only the Python standard library and the pycryptodome package,
which provides the Keccak-256 digest that Ethereum uses for trie nodes.
"""

import argparse
import json
import sys
import time
import urllib.request

try:
    from Crypto.Hash import keccak
    from Crypto.PublicKey import ECC
    from Crypto.Signature import eddsa
except ImportError:  # pragma: no cover - the error message is the point
    sys.exit("pycryptodome is required: pip install pycryptodome")


def header_payload(chain_id, block_number, timestamp, state_root):
    """Reproduce stateoracle.HeaderPayload byte for byte."""
    return "%d|%d|%d|%s" % (chain_id, block_number, timestamp, state_root.lower())


def keccak256(data):
    h = keccak.new(digest_bits=256)
    h.update(data)
    return h.digest()


def rpc(url, method, params, timeout=40):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
    req = urllib.request.Request(url, data=body.encode(), headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as response:
        payload = json.load(response)
    if "error" in payload:
        raise RuntimeError("%s: %s" % (method, payload["error"]))
    return payload["result"]


def storage_slot(word):
    """Return the 32 byte word that a slot selector names."""
    if word.startswith("0x") or word.startswith("0X"):
        word = word[2:]
    value = int(word, 16) if word else 0
    if value < 0 or value >= 1 << 256:
        raise ValueError("slot out of range: " + word)
    return "0x%064x" % value


def snapshot(url, address, slots, block_tag="latest"):
    """Fetch and cross check the proof set of one block."""
    proof = rpc(url, "eth_getProof", [address, slots, block_tag])
    if "error" in proof:
        raise RuntimeError(proof["error"])
    block_number = int(proof.get("blockNumber", "0x0"), 16) if proof.get("blockNumber") else None
    return proof, block_number


def pin_block(url):
    head = int(rpc(url, "eth_blockNumber", []), 16)
    block = rpc(url, "eth_getBlockByNumber", [hex(head), False])
    return head, block


def fetch_set(url, address, slots, after_block, attempts=6):
    """Fetch one proof set for a block later than after_block."""
    for attempt in range(attempts):
        head, block = pin_block(url)
        if after_block is not None and head <= after_block:
            time.sleep(2)
            continue
        try:
            proof = rpc(url, "eth_getProof", [address, slots, hex(head)])
        except RuntimeError as error:
            print("retry (%s)" % error, file=sys.stderr)
            time.sleep(2)
            continue
        ok = True
        for entry in proof["storageProof"]:
            onchain = rpc(url, "eth_getStorageAt", [address, entry["key"], hex(head)])
            if int(onchain, 16) != int(entry["value"], 16):
                print("storage disagrees with the node at block %d, retrying" % head, file=sys.stderr)
                ok = False
                break
        if not ok:
            time.sleep(2)
            continue
        return {
            "blockNumber": head,
            "timestamp": int(block["timestamp"], 16),
            "stateRoot": block["stateRoot"],
            "blockHash": block["hash"],
            "account": address,
            "accountProof": proof["accountProof"],
            "slots": [{"slot": entry["key"], "value": entry["value"], "proof": entry["proof"]}
                      for entry in proof["storageProof"]],
        }
    raise RuntimeError("could not capture a consistent snapshot at %s" % address)


def capture(url, address, slots, gap_seconds, require_change=False, attempts=6):
    """Capture two blocks that hold a usable sample, or one block."""
    first = fetch_set(url, address, slots, None, attempts)
    sets = [first]
    if gap_seconds is None:
        return sets
    for round in range(attempts):
        time.sleep(gap_seconds)
        second = fetch_set(url, address, slots, first["blockNumber"], attempts)
        if not require_change:
            return [first, second]
        changed = False
        for left, right in zip(first["slots"], second["slots"]):
            if left["value"] != right["value"]:
                changed = True
                break
        if changed:
            return [first, second]
        print("the two blocks carry the same sample, waiting for an update", file=sys.stderr)
    raise RuntimeError("no update happened between the captured blocks at %s" % address)


def gno_string_list(values, indent=1):
    """Render a []string literal, one element per line, at the given depth."""
    if not values:
        return "nil"
    pad = "\t" * indent
    lines = ["[]string{"]
    for value in values:
        lines.append('%s"%s",' % (pad + "\t", value))
    lines.append(pad + "}")
    return "\n".join(lines)


def attest(sets, chain_id, seed=None):
    """Sign every captured header with one relayer key, random or seeded."""
    if seed:
        key = ECC.construct(curve="ed25519", seed=bytes.fromhex(seed))
    else:
        key = ECC.generate(curve="ed25519")
    public = key.public_key().export_key(format="raw").hex()
    for entry in sets:
        payload = header_payload(chain_id, entry["blockNumber"], entry["timestamp"], entry["stateRoot"])
        entry["relayerPubKey"] = public
        entry["headerSignature"] = eddsa.new(key, "rfc8032").sign(payload.encode()).hex()
    return public


def emit_gno(sets, package, variable, chain_id, note, with_attestation=False):
    """Render captured sets as a Gno fixture file."""
    out = []
    out.append("// Code generated by tools/fetch_eth_proof.py from live chain data. DO NOT EDIT.")
    out.append("//")
    for line in note.splitlines():
        out.append("// " + line)
    out.append("//")
    out.append("// Regenerate with:")
    out.append("//   python3 tools/fetch_eth_proof.py --address <contract> --slot <slot> \\")
    out.append("//     --gno-out <this file> --gno-package %s --gno-var %s" % (package, variable))
    out.append("")
    out.append("package " + package)
    out.append("")
    out.append("// Snapshot is one verified proof set of one contract at one block. The fields")
    out.append("// mirror the response of eth_getProof together with the header that roots it.")
    out.append("type Snapshot struct {")
    out.append("\tChainId      uint64")
    out.append("\tBlockNumber  uint64")
    out.append("\tTimestamp    int64")
    out.append("\tStateRoot    string")
    out.append("\tAccount      string")
    out.append("\tAccountProof []string")
    out.append("\tSlotKeys     []string")
    out.append("\tSlotProofs   [][]string")
    if with_attestation:
        out.append("\tRelayerPubKey  string")
        out.append("\tHeaderSignature string")
    out.append("}")
    out.append("")
    out.append("// SlotProof returns the proof nodes of one storage slot, or nil when the")
    out.append("// snapshot does not hold that slot.")
    out.append("func (s Snapshot) SlotProof(slot string) []string {")
    out.append("\tfor i := 0; i < len(s.SlotKeys); i++ {")
    out.append("\t\tif s.SlotKeys[i] == slot {")
    out.append("\t\t\treturn s.SlotProofs[i]")
    out.append("\t\t}")
    out.append("\t}")
    out.append("\treturn nil")
    out.append("}")
    out.append("")
    for index, entry in enumerate(sets):
        name = variable if len(sets) == 1 else "%s%s" % (variable, "AB"[index])
        out.append("// %s holds the proof set of block %d." % (name, entry["blockNumber"]))
        out.append("var %s = Snapshot{" % name)
        out.append("\tChainId:      %d," % chain_id)
        out.append("\tBlockNumber:  %d," % entry["blockNumber"])
        out.append("\tTimestamp:    %d," % entry["timestamp"])
        out.append('\tStateRoot:    "%s",' % entry["stateRoot"])
        out.append('\tAccount:      "%s",' % entry["account"])
        out.append("\tAccountProof: " + gno_string_list(entry["accountProof"]) + ",")
        out.append("\tSlotKeys:     []string{" + ", ".join('"%s"' % item["slot"] for item in entry["slots"]) + "},")
        out.append("\tSlotProofs:   [][]string{")
        for item in entry["slots"]:
            out.append("\t\t" + gno_string_list(item["proof"], 2) + ",")
        out.append("\t},")
        if with_attestation:
            out.append('\tRelayerPubKey:   "%s",' % entry.get("relayerPubKey", ""))
            out.append('\tHeaderSignature: "%s",' % entry.get("headerSignature", ""))
        out.append("}")
        out.append("")
    return "\n".join(out)


def emit_qeval(sets, slot_index=0):
    """Render a vm/qeval expression that verifies one slot against its root."""
    if not sets or not sets[0]["slots"]:
        return ""
    entry = sets[0]
    item = entry["slots"][slot_index]
    parts = []
    for node in entry["accountProof"]:
        parts.append('"%s"' % node)
    account = "[]string{" + ",".join(parts) + "}"
    parts = []
    for node in item["proof"]:
        parts.append('"%s"' % node)
    storage = "[]string{" + ",".join(parts) + "}"
    return ('gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle.VerifyHex("%s","%s","%s",%s,%s)' % (
        entry["stateRoot"], entry["account"], item["slot"], account, storage))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--rpc", default="https://ethereum-rpc.publicnode.com")
    parser.add_argument("--chain-id", type=int, default=1)
    parser.add_argument("--address", help="contract address to prove")
    parser.add_argument("--slot", action="append", default=[], help="storage slot, repeatable")
    parser.add_argument("--from-json", help="re-emit a saved capture instead of fetching")
    parser.add_argument("--blocks", type=int, default=1, choices=[1, 2], help="capture one block or two blocks for a TWAP")
    parser.add_argument("--gap-seconds", type=int, default=None, help="seconds to wait between the two blocks")
    parser.add_argument("--require-change", action="store_true", help="require the two blocks to carry different slot values")
    parser.add_argument("--attempts", type=int, default=6, help="attempts per capture")
    parser.add_argument("--out", help="write the JSON capture here")
    parser.add_argument("--gno-out", help="write a Gno fixture file here")
    parser.add_argument("--qeval-out", help="write a vm/qeval expression that verifies the first slot")
    parser.add_argument("--gno-package", default="mpt")
    parser.add_argument("--gno-var", default="liveProofSet")
    parser.add_argument("--attest", action="store_true", help="sign each captured header with a fresh relayer key")
    parser.add_argument("--attest-seed", help="32 byte hex seed for the attestation key, so several captures share one relayer")
    args = parser.parse_args()

    if args.from_json:
        saved = json.load(open(args.from_json, encoding="utf-8"))
        sets = saved["sets"]
        args.chain_id = saved.get("chainId", args.chain_id)
        note = "Source: %s, chain %d." % (saved.get("rpc", "saved capture"), args.chain_id)
        if sets:
            note += "\nCaptured at block %d" % sets[0]["blockNumber"]
            if len(sets) > 1:
                note += " and block %d" % sets[1]["blockNumber"]
            note += "."
        if args.attest:
            attest(sets, args.chain_id, args.attest_seed)
        if args.gno_out:
            with open(args.gno_out, "w", encoding="utf-8") as handle:
                handle.write(emit_gno(sets, args.gno_package, args.gno_var, args.chain_id, note, args.attest))
        if args.qeval_out:
            with open(args.qeval_out, "w", encoding="utf-8") as handle:
                handle.write(emit_qeval(sets))
        for entry in sets:
            print("block %d  root %s" % (entry["blockNumber"], entry["stateRoot"]))
        return
    if not args.address or not args.slot:
        parser.error("--address and --slot are required unless --from-json is used")
    slots = [storage_slot(slot) for slot in args.slot]
    gap = args.gap_seconds
    if args.blocks == 2 and gap is None:
        gap = 45
    if args.blocks == 1:
        gap = None
    sets = capture(args.rpc, args.address, slots, gap, args.require_change, args.attempts)
    for entry in sets:
        entry["chainId"] = args.chain_id

    note = "Source: %s, chain %d, contract %s, slots %s." % (
        args.rpc, args.chain_id, args.address, ", ".join(slots))
    if sets:
        note += "\nCaptured at block %d" % sets[0]["blockNumber"]
        if len(sets) == 2:
            note += " and block %d" % sets[1]["blockNumber"]
        note += "."

    if args.out:
        with open(args.out, "w", encoding="utf-8") as handle:
            json.dump({"chainId": args.chain_id, "rpc": args.rpc, "sets": sets}, handle, indent=1)
    if args.attest:
        attest(sets, args.chain_id, args.attest_seed)
    if args.gno_out:
        with open(args.gno_out, "w", encoding="utf-8") as handle:
            handle.write(emit_gno(sets, args.gno_package, args.gno_var, args.chain_id, note, args.attest))
    if args.qeval_out:
        with open(args.qeval_out, "w", encoding="utf-8") as handle:
            handle.write(emit_qeval(sets))

    for entry in sets:
        print("block %d  ts %d  root %s" % (entry["blockNumber"], entry["timestamp"], entry["stateRoot"]))
        print("  account %s  accountProof nodes %d" % (entry["account"], len(entry["accountProof"])))
        for item in entry["slots"]:
            print("  slot %s = %s  proof nodes %d" % (item["slot"], item["value"], len(item["proof"])))


if __name__ == "__main__":
    main()
