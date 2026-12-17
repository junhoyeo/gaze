"""Offline regressions for the Onyx relayer; no credentials or network required."""
import contextlib
import importlib.util
import io
import json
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

    def test_pins_older_explicit_finalized_height(self):
        with patch.object(relayer, "rpc", side_effect=source_rpc(120, 110)) as mocked:
            result = relayer.finalized_pair("https://a.example", "https://b.example", 137,
                                            block_number=90)
        self.assertEqual(result["blockNumber"], 90)
        for url in ("https://a.example", "https://b.example"):
            mocked.assert_any_call(url, "eth_getBlockByNumber", ["0x5a", False])

    def test_rejects_height_above_slower_providers_finality(self):
        with patch.object(relayer, "rpc", side_effect=source_rpc()) as mocked:
            with self.assertRaisesRegex(ValueError, "not finalized by both"):
                relayer.finalized_pair("https://a.example", "https://b.example", 137,
                                       block_number=91)
        self.assertEqual(mocked.call_count, 4)  # no historical reads for an unsafe height

    def test_rejects_nonpositive_explicit_height(self):
        for height in (0, -1):
            with self.subTest(height=height):
                with patch.object(relayer, "rpc", side_effect=source_rpc()):
                    with self.assertRaisesRegex(ValueError, "must be positive"):
                        relayer.finalized_pair("https://a.example", "https://b.example", 137,
                                               block_number=height)

    def test_rejects_finalized_tag_and_exact_height_disagreement(self):
        query = source_rpc()
        def inconsistent(url, method, params):
            if url == "https://b.example" and method == "eth_getBlockByNumber" and params[0] == "finalized":
                return block(90, root="0x" + "33" * 32)
            return query(url, method, params)
        with patch.object(relayer, "rpc", side_effect=inconsistent):
            with self.assertRaisesRegex(ValueError, "finalized tag disagrees"):
                relayer.finalized_pair("https://a.example", "https://b.example", 137)

    def test_rejects_single_provider(self):
        with self.assertRaisesRegex(ValueError, "independent"):
            relayer.finalized_pair("https://a.example", "https://a.example", 137)

    def test_rejects_same_host_spelled_differently(self):
        variants = ["https://a.example", "https://A.EXAMPLE/", "https://a.example:443",
                    "https://a.example./", "https://a.example/v2/other-key",
                    "https://user:pw@a.example/path?x=1"]
        for variant in variants:
            with self.subTest(variant=variant):
                with patch.object(relayer, "rpc") as mocked:
                    with self.assertRaisesRegex(ValueError, "independent.*same host") as raised:
                        relayer.finalized_pair("https://a.example", variant, 137)
                mocked.assert_not_called()
                self.assertNotIn("pw", str(raised.exception))

    def test_distinct_hosts_and_loopback_ports_are_independent(self):
        self.assertNotEqual(relayer.provider_identity("https://a.example"),
                            relayer.provider_identity("https://b.example"))
        self.assertNotEqual(relayer.provider_identity("http://127.0.0.1:8545"),
                            relayer.provider_identity("http://127.0.0.1:8546"))
        self.assertEqual(relayer.provider_identity("http://localhost:8545"),
                         relayer.provider_identity("http://LOCALHOST:8545/"))

    def test_rejects_unparseable_provider_urls(self):
        for url in ("not a url", "https://", "https://a.example:notaport"):
            with self.subTest(url=url):
                with self.assertRaisesRegex(ValueError, "source RPC URL"):
                    relayer.provider_identity(url)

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


class PinnedWorkflowTests(unittest.TestCase):
    SOURCE_ARGS = ["--primary-rpc-env", "TEST_RPC_A", "--secondary-rpc-env", "TEST_RPC_B"]

    def setUp(self):
        env = patch.dict(os.environ, {"TEST_RPC_A": "https://a.example",
                                      "TEST_RPC_B": "https://b.example"})
        env.start()
        self.addCleanup(env.stop)

    def test_header_and_payout_keep_same_height_when_finality_advances(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            seed = temp / "seed"
            relayer.new_key(seed)
            header_out = temp / "header.json"
            payout_out = temp / "payout.json"
            header_args = ["header", *self.SOURCE_ARGS, "--seed-file", str(seed),
                           "--relayer-address", "g1test", "--out", str(header_out)]
            with patch.object(relayer, "rpc", side_effect=source_rpc()), \
                 patch.object(relayer.subprocess, "run") as broadcast, \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(relayer.main(header_args), 0)
                broadcast.assert_not_called()
            header = json.loads(header_out.read_text())["header"]
            self.assertEqual(header["blockNumber"], 90)

            # Re-preparation of a reviewed header also retains the selected height.
            repin_out = temp / "repinned-header.json"
            with patch.object(relayer, "rpc", side_effect=source_rpc(110, 105)), \
                 patch.object(relayer.subprocess, "run") as broadcast, \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(relayer.main(["header", *self.SOURCE_ARGS,
                    "--seed-file", str(seed), "--relayer-address", "g1test",
                    "--block-number", "90", "--out", str(repin_out)]), 0)
                broadcast.assert_not_called()
            self.assertEqual(json.loads(repin_out.read_text())["header"], header)

            numerator, denominator = "0x" + "ab" * 32, "0x" + "cd" * 32
            advanced = source_rpc(120, 110)
            def proof_rpc(url, method, params):
                if method == "eth_getProof":
                    self.assertEqual(params, [CONTRACT, [numerator, denominator], "0x5a"])
                    return {"address": CONTRACT, "accountProof": ["0xa1"], "storageProof": [
                        {"key": numerator, "value": "0x1", "proof": ["0xb1"]},
                        {"key": denominator, "value": "0x1", "proof": ["0xb2"]}]}
                if method == "eth_getStorageAt":
                    self.assertEqual(params[0], CONTRACT)
                    self.assertEqual(params[-1], "0x5a")
                    return "0x1"
                return advanced(url, method, params)

            with patch.object(relayer, "rpc", side_effect=proof_rpc) as rpc, \
                 patch.object(relayer, "proof_slots", return_value=(numerator, denominator)), \
                 patch.object(relayer.subprocess, "run") as broadcast, \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(relayer.main(["payout", *self.SOURCE_ARGS,
                    "--block-number", "90", "--min-block", "89", "--condition-id", "0x" + "44"*32,
                    "--market-id", "55"*32, "--resolver-realm", "example/resolver",
                    "--out", str(payout_out)]), 0)
                for url in ("https://a.example", "https://b.example"):
                    rpc.assert_any_call(url, "eth_getProof", [CONTRACT, [numerator, denominator], "0x5a"])
                    for slot in (numerator, denominator):
                        rpc.assert_any_call(url, "eth_getStorageAt", [CONTRACT, slot, "0x5a"])
                broadcast.assert_not_called()
            evidence = json.loads(payout_out.read_text())
            self.assertEqual(evidence["header"], header)
            self.assertEqual(evidence["payout"]["blockNumber"], header["blockNumber"])
            self.assertEqual(evidence["payout"]["denominator"], 1)
            call_args = evidence["broadcastCommand"]
            args = [call_args[i+1] for i, value in enumerate(call_args) if value == "-args"]
            self.assertEqual(args[1], "90")

    def test_payout_without_pin_fails_before_rpc_or_artifact(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "payout.json"
            with patch.object(relayer, "rpc") as rpc, contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as raised:
                    relayer.main(["payout", *self.SOURCE_ARGS, "--out", str(out)])
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("--block-number matching the submitted", err.getvalue())
            rpc.assert_not_called()
            self.assertFalse(out.exists())

    def test_payout_rejects_broadcast_before_rpc_or_artifact(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "payout.json"
            with patch.object(relayer, "rpc") as rpc, contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as raised:
                    relayer.main(["payout", *self.SOURCE_ARGS, "--out", str(out),
                                  "--block-number", "90", "--broadcast"])
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("payout broadcasts must be reviewed", err.getvalue())
            rpc.assert_not_called()
            self.assertFalse(out.exists())


class RpcEnvironmentTests(unittest.TestCase):
    SECRET = "https://polygon.example/v2/SECRET-API-KEY"

    def run_main(self, argv, env):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "out.json"
            with patch.dict(os.environ, env), patch.object(relayer, "rpc") as rpc, \
                 contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as raised:
                    relayer.main(["header", *argv, "--out", str(out)])
            rpc.assert_not_called()
            self.assertFalse(out.exists())
            return raised.exception.code, err.getvalue()

    def test_unset_or_empty_variable_is_rejected_without_leaking_values(self):
        for name, value in (("TEST_RPC_B", "  "), ("TEST_RPC_MISSING", None)):
            with self.subTest(name=name):
                code, err = self.run_main(
                    ["--primary-rpc-env", "TEST_RPC_A", "--secondary-rpc-env", name],
                    {"TEST_RPC_A": self.SECRET, **({name: value} if value else {})})
                self.assertEqual(code, 2)
                self.assertIn("environment variable %s is not set or empty" % name, err)
                self.assertNotIn("SECRET-API-KEY", err)

    def test_url_flags_are_no_longer_accepted_on_the_command_line(self):
        for flag in ("--primary-rpc", "--secondary-rpc"):
            with self.subTest(flag=flag):
                code, _ = self.run_main(
                    [flag, "https://a.example", "--primary-rpc-env", "TEST_RPC_A",
                     "--secondary-rpc-env", "TEST_RPC_B"],
                    {"TEST_RPC_A": "https://a.example", "TEST_RPC_B": "https://b.example"})
                self.assertEqual(code, 2)

    def test_missing_env_flags_are_rejected(self):
        code, err = self.run_main([], {})
        self.assertEqual(code, 2)
        self.assertIn("--primary-rpc-env", err)


class HeaderBroadcastTests(unittest.TestCase):
    BASE = ["header", "--primary-rpc-env", "TEST_RPC_A", "--secondary-rpc-env", "TEST_RPC_B",
            "--relayer-address", "g1test", "--key-name", "gaze-relayer", "--owner-approved",
            "--broadcast"]

    def setUp(self):
        env = patch.dict(os.environ, {"TEST_RPC_A": "https://a.example",
                                      "TEST_RPC_B": "https://b.example"})
        env.start()
        self.addCleanup(env.stop)

    def test_broadcast_without_block_number_fails_before_rpc_or_artifact(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "header.json"
            with patch.object(relayer, "rpc") as rpc, \
                 patch.object(relayer.subprocess, "run") as broadcast, \
                 contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as raised:
                    relayer.main([*self.BASE, "--seed-file", str(Path(temp) / "seed"),
                                  "--out", str(out)])
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("--broadcast requires --block-number", err.getvalue())
            rpc.assert_not_called()
            broadcast.assert_not_called()
            self.assertFalse(out.exists())

    def test_broadcast_with_reviewed_block_number_submits_that_height(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            seed = temp / "seed"
            relayer.new_key(seed)
            out = temp / "header.json"
            with patch.object(relayer, "rpc", side_effect=source_rpc(120, 110)), \
                 patch.object(relayer.subprocess, "run") as broadcast, \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(relayer.main([*self.BASE, "--seed-file", str(seed),
                                               "--block-number", "90", "--out", str(out)]), 0)
            broadcast.assert_called_once()
            command = broadcast.call_args.args[0]
            args = [command[i + 1] for i, value in enumerate(command) if value == "-args"]
            self.assertEqual(args[:2], ["137", "90"])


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
