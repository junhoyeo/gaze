"""Offline regressions for the Onyx relayer; no credentials or network required."""
import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "onyx_payout_relayer", Path(__file__).with_name("onyx_payout_relayer.py"))
relayer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(relayer)

ROOT = "0x" + "11" * 32
BLOCK_HASH = "0x" + "22" * 32
CONTRACT = relayer.CTF


def block(height=90, root=ROOT, timestamp=1797400000):
    return {"number": hex(height), "timestamp": hex(timestamp),
            "stateRoot": root, "hash": BLOCK_HASH}


def source_rpc(finalized_a=100, finalized_b=90, different_root=False, chain=137):
    def query(url, method, params):
        if method == "eth_chainId":
            return hex(chain)
        if method == "eth_getBlockByNumber":
            if params[0] == "finalized":
                return block(finalized_a if url == "https://a.example" else finalized_b)
            root = ("0x" + "33" * 32) if (different_root and url == "https://b.example") else ROOT
            return block(int(params[0], 16), root=root)
        raise AssertionError("unexpected RPC call " + method)
    return query


class FinalityTests(unittest.TestCase):
    def test_pins_lower_finalized_height(self):
        with patch.object(relayer, "rpc", side_effect=source_rpc()):
            result = relayer.finalized_pair("https://a.example", "https://b.example", 137)
        self.assertEqual(result["blockNumber"], 90)
        self.assertEqual(result["stateRoot"], ROOT)

    def test_rejects_single_provider(self):
        with self.assertRaisesRegex(ValueError, "independent"):
            relayer.finalized_pair("https://a.example", "https://a.example", 137)

    def test_rejects_forked_roots(self):
        with patch.object(relayer, "rpc", side_effect=source_rpc(different_root=True)):
            with self.assertRaisesRegex(ValueError, "disagree"):
                relayer.finalized_pair("https://a.example", "https://b.example", 137)

    def test_rejects_wrong_chain(self):
        with patch.object(relayer, "rpc", side_effect=source_rpc(chain=1)):
            with self.assertRaisesRegex(ValueError, "chain id"):
                relayer.finalized_pair("https://a.example", "https://b.example", 137)

    def test_rejects_invalid_state_root(self):
        with self.assertRaisesRegex(ValueError, "invalid finalized header"):
            relayer.check_header(block(root="0x1234"))

    def test_exact_wire_payload(self):
        self.assertEqual(relayer.payload(137, relayer.check_header(block())),
                         "137|90|1797400000|" + ROOT)

    def test_rejects_unencrypted_http(self):
        with self.assertRaisesRegex(ValueError, "HTTPS"):
            relayer.rpc("http://example.com", "eth_chainId", [])


class SignerTests(unittest.TestCase):
    def test_keypair_roundtrip(self):
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "relayer.seed"
            pub = relayer.new_key(path)
            self.assertEqual(len(pub), 64)
            self.assertEqual(path.stat().st_mode & 0o077, 0)
            private, actual = relayer.signer(path)
            self.assertEqual(actual, pub)
            message = relayer.payload(137, relayer.check_header(block())).encode()
            signature = private.sign(message)
            Ed25519PublicKey.from_public_bytes(bytes.fromhex(pub)).verify(signature, message)
            with self.assertRaises(Exception):
                Ed25519PublicKey.from_public_bytes(bytes.fromhex(pub)).verify(signature, message + b"x")
            with self.assertRaises(FileExistsError):
                relayer.new_key(path)

    @unittest.skipIf(os.name == "nt", "POSIX file modes")
    def test_rejects_world_readable_seed(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "relayer.seed"
            path.write_text("11" * 32)
            os.chmod(path, 0o644)
            with self.assertRaisesRegex(ValueError, "chmod 600"):
                relayer.signer(path)


class PayoutTests(unittest.TestCase):
    def test_zero_denominator_never_means_no(self):
        numerator = "0x" + "ab" * 32
        denominator = "0x" + "cd" * 32
        values = {numerator: 0, denominator: 0}

        def fake_rpc(url, method, params):
            if method == "eth_getProof":
                return {"address": CONTRACT, "accountProof": ["0xa1"], "storageProof": [
                    {"key": key, "value": hex(value), "proof": ["0xb1"]}
                    for key, value in values.items()]}
            if method == "eth_getStorageAt":
                return hex(values[params[1]])
            raise AssertionError(method)

        with patch.object(relayer, "proof_slots", return_value=(numerator, denominator)):
            with patch.object(relayer, "rpc", side_effect=fake_rpc):
                with self.assertRaisesRegex(ValueError, "never infer NO"):
                    relayer.proof_evidence("https://a.example", "https://b.example",
                                           {"blockNumber": 90}, "0x" + "44" * 32, CONTRACT)

    def test_rejects_inconsistent_provider(self):
        numerator, denominator = "0x" + "ab" * 32, "0x" + "cd" * 32

        def fake_rpc(url, method, params):
            val = 2 if url == "https://a.example" else 3
            if method == "eth_getProof":
                return {"address": CONTRACT, "accountProof": ["0xa1"], "storageProof": [
                    {"key": numerator, "value": "0x1", "proof": ["0xb1"]},
                    {"key": denominator, "value": hex(val), "proof": ["0xb2"]}]}
            if method == "eth_getStorageAt":
                return "0x1" if params[1] == numerator else hex(val)
            raise AssertionError(method)

        with patch.object(relayer, "proof_slots", return_value=(numerator, denominator)):
            with patch.object(relayer, "rpc", side_effect=fake_rpc):
                with self.assertRaisesRegex(ValueError, "payout RPC nodes disagree"):
                    relayer.proof_evidence("https://a.example", "https://b.example",
                                           {"blockNumber": 90}, "0x" + "44" * 32, CONTRACT)

    def test_rejects_non_ctf_contract(self):
        with self.assertRaisesRegex(ValueError, "legacy Polygon"):
            relayer.proof_evidence("https://a.example", "https://b.example",
                                   {"blockNumber": 90}, "0x" + "44" * 32,
                                   "0x" + "77" * 20)

    def test_refuses_replacing_evidence(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "evidence.json"
            relayer.write_evidence(path, {"ok": True})
            with self.assertRaises(FileExistsError):
                relayer.write_evidence(path, {"ok": False})


if __name__ == "__main__":
    unittest.main()
