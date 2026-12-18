"""Offline EIP-1186 regressions using the same live-chain vectors as Gno."""

import re
import unittest
from pathlib import Path

if __package__:
    from . import gaze_polygon_proofs as proofs
else:
    import gaze_polygon_proofs as proofs


FIXTURE = Path(__file__).resolve().parents[1] / "p/gaze/mpt/proofs/proofs.gno"


def snapshot(name):
    block = FIXTURE.read_text().split(f"var {name} = Snapshot{{")[1].split("\n}")[0]
    account, slots = block.split("SlotKeys:")
    keys, paths = slots.split("SlotProofs:")

    def strings(text):
        return re.findall(r'"(0x[0-9a-fA-F]+)"', text)

    root, address, *nodes = strings(account)
    storage = [strings(group) for group in re.findall(r"\[\]string\{([^}]*)\}|nil", paths)]
    assert len(strings(keys)) == len(storage)
    return [(root, address, slot, nodes, path) for slot, path in zip(strings(keys), storage)]


class StorageProofTests(unittest.TestCase):
    def test_live_storage(self):
        for name, expected in [
            ("PolygonCTF", [1, 1, 0, 1, 0, 0]),
            ("PolygonPool", [7411034958572527, 0]),
            ("EthereumWETH", [2176977416040445173]),
        ]:
            with self.subTest(name=name):
                self.assertEqual([proofs.verify_storage(*args) for args in snapshot(name)], expected)

    def test_short_slot_quantity(self):
        root, address, _, account, storage = snapshot("PolygonPool")[0]
        self.assertEqual(proofs.verify_storage(root, address, "0x4", account, storage), 7411034958572527)

    def test_absent_account_is_not_a_storage_proof(self):
        with self.assertRaisesRegex(ValueError, "account absent"):
            proofs.verify_storage(*snapshot("EthereumAbsent")[0])

    def test_invalid_claims(self):
        first, second, *_ = snapshot("PolygonCTF")
        root, address, slot, account, storage = first
        for index, invalid in enumerate(
            [
                ["0x" + "00" * 32, root[:-2], None],
                ["0x" + "00" * 20, address + "00"],
                [second[2], "0x", "0x 4", slot + "00"],
                [None, [], account[:-1], account + account[:1], ["0x81"] + account[1:]],
                [[], storage[:-1], storage + storage[:1], second[4], storage[:-1] + ["0x00"]],
            ]
        ):
            for i, replacement in enumerate(invalid):
                args = list(first)
                args[index] = replacement
                with self.subTest(index=index, case=i), self.assertRaises(ValueError):
                    proofs.verify_storage(*args)

    def test_incomplete_exclusion_is_not_zero(self):
        root, address, slot, account, path = snapshot("PolygonPool")[1]
        with self.assertRaises(ValueError):
            proofs.verify_storage(root, address, slot, account, path[:-1])

    def test_empty_trie_and_embedded_children(self):
        key = bytes(32)
        self.assertIsNone(proofs._walk(proofs._hash(b"\x80"), key, []))
        # Extension for 62 nibbles, then an inline branch with two inline leaves.
        digest = proofs._hash(key)
        children = [b"\x80"] * 16
        children[digest[-1] >> 4] = bytes([0xC2, 0x30 | (digest[-1] & 15), 7])
        children[(digest[-1] >> 4) ^ 1] = bytes.fromhex("c23008")
        node = b"\xf7\xa0\x00" + digest[:-1] + b"\xd5" + b"".join(children) + b"\x80"
        self.assertEqual(proofs._walk(proofs._hash(node), key, ["0x" + node.hex()]), b"\x07")

    def test_malformed_authenticated_nodes_cannot_prove_absence(self):
        for text in [
            "c24001",
            "c22101",
            "c22001",
            "c20080",
            "c21001",
            "c0",
            "c3812001",
            "f8022001",
            "c2200100",
            "c220",
            "b90038",
        ]:
            with self.subTest(text=text), self.assertRaises(ValueError):
                proofs._walk(proofs._hash(bytes.fromhex(text)), bytes(32), ["0x" + text])


if __name__ == "__main__":
    unittest.main()
