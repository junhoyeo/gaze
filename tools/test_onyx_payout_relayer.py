"""Offline regressions for the Onyx relayer; no credentials or network required."""
import contextlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
import unittest.mock
import urllib.parse
import urllib.request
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
                    "https://a.example:8443/rpc?key=other"]
        for variant in variants:
            with self.subTest(variant=variant):
                with patch.object(relayer, "rpc") as mocked:
                    with self.assertRaisesRegex(ValueError, "independent.*same host") as raised:
                        relayer.finalized_pair("https://a.example", variant, 137)
                mocked.assert_not_called()
                self.assertNotIn("other-key", str(raised.exception))

    def test_equivalent_ip_and_idna_spellings_are_the_same_provider(self):
        groups = [
            ["https://192.0.2.7/a", "https://192.0.2.7:443/", "https://[::ffff:192.0.2.7]/"],
            ["https://[2001:db8::1]/", "https://[2001:0db8:0:0:0:0:0:1]:8443/",
             "https://[2001:DB8::1]/x"],
            ["https://b\u00fccher.example/", "https://xn--bcher-kva.example/",
             "https://B\u00dcCHER.example./k"],
            ["http://localhost:8545", "http://127.0.0.1:8545/", "http://LOCALHOST:8545"],
        ]
        for group in groups:
            identities = {relayer.provider_identity(url) for url in group}
            self.assertEqual(len(identities), 1, group)

    def test_legacy_ipv4_spellings_are_the_same_provider(self):
        for spelling in ("https://3221225991/", "https://0xc0.0x00.0x02.0x07/", "https://192.0.2.7./"):
            with self.subTest(spelling=spelling):
                self.assertEqual(relayer.provider_identity(spelling),
                                 relayer.provider_identity("https://192.0.2.7/"))

    def test_distinct_hosts_and_loopback_ports_are_independent(self):
        self.assertNotEqual(relayer.provider_identity("https://a.example"),
                            relayer.provider_identity("https://b.example"))
        self.assertNotEqual(relayer.provider_identity("http://127.0.0.1:8545"),
                            relayer.provider_identity("http://127.0.0.1:8546"))
        self.assertNotEqual(relayer.provider_identity("https://192.0.2.7"),
                            relayer.provider_identity("https://192.0.2.8"))

    def test_rejects_unparseable_provider_urls(self):
        for url in ("not a url", "https://", "https://a.example:notaport", "https://a.example:99999",
                    "https://a.exa mple/", "https://a.example/\n", "https:\\\\a.example",
                    "https://[::1", "https://a..b\u0000.example/"):
            with self.subTest(url=url):
                with self.assertRaisesRegex(ValueError, "source RPC URL"):
                    relayer.provider_identity(url)

    def test_credentials_in_the_url_are_refused_without_echoing_them(self):
        for url in ("https://user:SECRETPW@a.example/x", "https://SECRETPW@a.example/",
                    "https://a.example:SECRETPW@b.example/", "http://127.0.0.1:1@evil.example/"):
            with self.subTest(url=url):
                for call in (relayer.provider_identity, lambda u: relayer.rpc(u, "eth_chainId", [])):
                    with patch.object(relayer.OPENER, "open") as opened:
                        with self.assertRaisesRegex(ValueError, "credentials") as raised:
                            call(url)
                    opened.assert_not_called()
                    self.assertNotIn("SECRETPW", str(raised.exception))
                    self.assertNotIn("evil.example", str(raised.exception))

    def test_nonnumeric_port_is_malformed_without_echoing_it(self):
        with self.assertRaisesRegex(ValueError, "malformed") as raised:
            relayer.rpc("https://a.example:SECRETPW/x", "eth_chainId", [])
        self.assertNotIn("SECRETPW", str(raised.exception))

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
        for url in ("http://example.com", "http://example.com:80/", "http://127.0.0.1/",
                    "http://localhost/", "http://127.0.0.1.evil.example:8545/",
                    "http://localhost.evil.example:8545/", "http://[::1]:8545/", "ftp://a.example/",
                    "file:///etc/passwd", "//a.example/", ""):
            with self.subTest(url=url):
                with self.assertRaisesRegex(ValueError, "HTTPS"):
                    relayer.rpc(url, "eth_chainId", [])
        self.assertEqual(relayer.check_rpc_url("http://127.0.0.1:8545"), ("http", "127.0.0.1", 8545))
        self.assertEqual(relayer.check_rpc_url("http://localhost:1/"), ("http", "localhost", 1))
        self.assertEqual(relayer.check_rpc_url("https://a.example"), ("https", "a.example", 443))


class RedirectTests(unittest.TestCase):
    def redirect(self, source, target, code=302):
        request = relayer.urllib.request.Request(source, data=b"{}")
        return relayer.RefuseDowngradeRedirect().redirect_request(
            request, None, code, "Found", {}, target)

    def test_https_to_http_redirect_is_refused(self):
        for target in ("http://evil.example/rpc", "http://127.0.0.1:8545/", "ftp://x.example/"):
            with self.subTest(target=target):
                with self.assertRaisesRegex(ValueError, "HTTPS to a non-HTTPS"):
                    self.redirect("https://a.example/rpc", target)

    def test_protocol_relative_downgrade_is_not_possible_from_https(self):
        followed = self.redirect("https://a.example/rpc", "//b.example/rpc")
        self.assertTrue(followed.full_url.startswith("https://b.example"))

    def test_https_to_https_redirect_is_followed(self):
        followed = self.redirect("https://a.example/rpc", "https://a.example/v2")
        self.assertEqual(followed.full_url, "https://a.example/v2")

    def test_userinfo_prefix_cannot_smuggle_a_remote_host_past_the_loopback_check(self):
        sneaky = "http://127.0.0.1:1@evil.example/"
        self.assertTrue(sneaky.startswith("http://127.0.0.1:"))  # what the old prefix check accepted
        for source in ("http://127.0.0.1:8545/", "http://localhost:8545/", "https://a.example/rpc"):
            for target in (sneaky, "http://localhost:1@evil.example/", "http://127.0.0.1:1\\@evil.example/",
                           "http://127.0.0.1:1%40evil.example/", "https://a.example%40evil.example/"):
                with self.subTest(source=source, target=target):
                    with self.assertRaises(ValueError):
                        self.redirect(source, target)

    def test_validated_host_is_the_host_urllib_connects_to(self):
        accepted = ["https://a.example/x", "https://a.example#@evil.example/",
                    "https://a.example?@evil.example/", "https://a.example/@evil.example/",
                    "http://127.0.0.1:8545/@evil.example", "http://localhost:9?q=@evil.example",
                    "https://[2001:db8::1]:8443/rpc", "https://A.Example:444/"]
        for url in accepted:
            with self.subTest(url=url):
                scheme, host, port = relayer.check_rpc_url(url)
                # With userinfo and escapes refused, urllib connects to exactly the netloc.
                self.assertEqual(urllib.request.Request(url).host,
                                 urllib.parse.urlsplit(url).netloc)
                self.assertNotIn("evil", host)

    def test_loopback_http_redirect_requires_explicit_loopback_port(self):
        for target in ("http://127.0.0.1/", "http://localhost/x", "http://127.0.0.1.evil.example:1/"):
            with self.subTest(target=target):
                with self.assertRaisesRegex(ValueError, "HTTPS"):
                    self.redirect("http://127.0.0.1:8545/", target)

    def test_loopback_http_may_not_redirect_to_arbitrary_http(self):
        with self.assertRaisesRegex(ValueError, "HTTPS"):
            self.redirect("http://127.0.0.1:8545/", "http://evil.example/")
        followed = self.redirect("http://127.0.0.1:8545/", "http://127.0.0.1:8546/")
        self.assertEqual(followed.full_url, "http://127.0.0.1:8546/")

    def test_rpc_goes_through_the_redirect_policy_opener(self):
        handlers = [type(handler) for handler in relayer.OPENER.handlers]
        self.assertIn(relayer.RefuseDowngradeRedirect, handlers)
        self.assertNotIn(relayer.urllib.request.HTTPRedirectHandler, handlers)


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


class MalformedResponseTests(unittest.TestCase):
    """Garbage from a provider must surface as ValueError, never a KeyError/TypeError traceback."""
    A, B = "https://a.example", "https://b.example"
    NUMERATOR, DENOMINATOR = "0x" + "ab" * 32, "0x" + "cd" * 32

    def http_returns(self, raw):
        response = unittest.mock.MagicMock()
        response.__enter__.return_value = io.BytesIO(raw)
        return patch.object(relayer.OPENER, "open", return_value=response)

    def test_rpc_rejects_non_json_and_non_object_bodies(self):
        for raw in (b"<html>502 Bad Gateway</html>", b"", b"[1, 2]", b'"ok"', b"null", b"\xff\xfe"):
            with self.subTest(raw=raw), self.http_returns(raw):
                with self.assertRaisesRegex(ValueError, "RPC eth_chainId"):
                    relayer.rpc(self.A, "eth_chainId", [])

    def test_chain_id_must_be_a_hex_string(self):
        for bad in (137, ["0x89"], "polygon", "-0x89", {"id": 1}):
            with self.subTest(bad=bad), patch.object(relayer, "rpc", return_value=bad):
                with self.assertRaisesRegex(ValueError, "malformed chain id"):
                    relayer.finalized_pair(self.A, self.B, 137)

    def test_quantities_must_be_strict_0x_hex(self):
        for bad in ("0x", "89", " 0x89", "0x89 ", "0x8_9", "-0x89", "+0x89", "0X", "0xzz", "0x89\n", "٣"):
            with self.subTest(bad=bad):
                with self.assertRaisesRegex(ValueError, "malformed value"):
                    relayer.hex_int(bad, "value")
        self.assertEqual((relayer.hex_int("0x0", "v"), relayer.hex_int("0xAbC", "v")), (0, 0xabc))
        with self.assertRaises(ValueError):
            relayer.check_header({**block(), "number": "0x 5a"})

    def test_header_fields_of_wrong_type_are_invalid_not_a_traceback(self):
        for field, bad in (("stateRoot", 5), ("hash", None), ("number", 90), ("timestamp", [1]),
                           ("number", "ninety")):
            with self.subTest(field=field, bad=bad):
                broken = {**block(), field: bad}
                with self.assertRaisesRegex(ValueError, "invalid source header fields"):
                    relayer.check_header(broken)

    def proof_response(self, **overrides):
        base = {"address": CONTRACT, "accountProof": ["0xa1"], "storageProof": [
            {"key": self.NUMERATOR, "value": "0x1", "proof": ["0xb1"]},
            {"key": self.DENOMINATOR, "value": "0x1", "proof": ["0xb2"]}]}
        return {**base, **overrides}

    def run_proof(self, proof):
        def fake_rpc(url, method, params):
            return proof if method == "eth_getProof" else "0x1"
        with patch.object(relayer, "proof_slots", return_value=(self.NUMERATOR, self.DENOMINATOR)), \
             patch.object(relayer, "rpc", side_effect=fake_rpc):
            return relayer.proof_evidence(self.A, self.B, {"blockNumber": 90}, "0x" + "44" * 32, CONTRACT)

    def test_well_formed_proof_still_succeeds(self):
        result = self.run_proof(self.proof_response())
        self.assertEqual((result["yesNumerator"], result["denominator"]), (1, 1))

    def test_malformed_eth_getproof_shapes_are_value_errors(self):
        good = self.proof_response()["storageProof"]
        cases = {
            "not an object": ["0xa1"],
            "storageProof not a list": self.proof_response(storageProof={"key": "0x"}),
            "storage entry not an object": self.proof_response(storageProof=["x", "y"]),
            "storage entry without key": self.proof_response(storageProof=[{"value": "0x1"}, good[1]]),
            "key not a string": self.proof_response(storageProof=[{**good[0], "key": 7}, good[1]]),
            "duplicate key": self.proof_response(storageProof=[good[0], good[0]]),
            "value missing": self.proof_response(storageProof=[{"key": good[0]["key"], "proof": ["0xb1"]}, good[1]]),
            "value not hex": self.proof_response(storageProof=[{**good[0], "value": "one"}, good[1]]),
            "value not a string": self.proof_response(storageProof=[{**good[0], "value": 1}, good[1]]),
            "address missing": {k: v for k, v in self.proof_response().items() if k != "address"},
            "address not a string": self.proof_response(address=12),
            "account proof missing": {k: v for k, v in self.proof_response().items() if k != "accountProof"},
            "account proof a string": self.proof_response(accountProof="0xa1"),
            "account proof node not hex": self.proof_response(accountProof=["zz"]),
            "account proof node not a string": self.proof_response(accountProof=[1]),
            "storage proof not a list": self.proof_response(storageProof=[{**good[0], "proof": "0xb1"}, good[1]]),
            "storage proof node odd length": self.proof_response(storageProof=[{**good[0], "proof": ["0xb"]}, good[1]]),
        }
        for name, proof in cases.items():
            with self.subTest(name):
                with self.assertRaises(ValueError):
                    self.run_proof(proof)

    def test_malformed_storage_at_result_is_a_value_error(self):
        def fake_rpc(url, method, params):
            return self.proof_response() if method == "eth_getProof" else {"oops": 1}
        with patch.object(relayer, "proof_slots", return_value=(self.NUMERATOR, self.DENOMINATOR)), \
             patch.object(relayer, "rpc", side_effect=fake_rpc):
            with self.assertRaisesRegex(ValueError, "malformed eth_getStorageAt result"):
                relayer.proof_evidence(self.A, self.B, {"blockNumber": 90}, "0x" + "44" * 32, CONTRACT)

    def test_cli_reports_malformed_response_without_traceback(self):
        import http.server
        import subprocess
        import sys
        import threading

        class Garbage(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length", 0)))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"<html>not json-rpc</html>")
            def log_message(self, *args):
                pass

        servers = [http.server.HTTPServer(("127.0.0.1", 0), Garbage) for _ in range(2)]
        for server in servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
        env = {**os.environ, "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1",
               "TEST_RPC_A": "http://127.0.0.1:%d" % servers[0].server_port,
               "TEST_RPC_B": "http://127.0.0.1:%d" % servers[1].server_port}
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run(
                [sys.executable, str(Path(relayer.__file__)), "header",
                 "--primary-rpc-env", "TEST_RPC_A", "--secondary-rpc-env", "TEST_RPC_B",
                 "--out", str(Path(temp) / "out.json")],
                env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 1)
        self.assertIn("relayer: RPC eth_chainId returned a response that is not valid JSON", result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertNotIn("127.0.0.1", result.stderr)


class TransportErrorTests(unittest.TestCase):
    """http.client errors are not OSError; they must not escape as tracebacks or echo the URL."""
    SECRET = "SECRETPW"

    def raw_server(self, payload):
        import socket
        import threading
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        listener.listen(8)
        self.addCleanup(listener.close)

        def serve():
            while True:
                try:
                    conn, _ = listener.accept()
                except OSError:
                    return
                with conn:
                    conn.settimeout(5)
                    try:
                        received = b""
                        while b"\r\n\r\n" not in received:
                            chunk = conn.recv(65536)
                            if not chunk:
                                break
                            received += chunk
                        length = int(received.lower().split(b"content-length:")[1].split(b"\r\n")[0])
                        body = received.split(b"\r\n\r\n", 1)[1]
                        while len(body) < length:
                            body += conn.recv(65536)
                        conn.sendall(payload)
                    except OSError:
                        pass
        threading.Thread(target=serve, daemon=True).start()
        return "http://127.0.0.1:%d/v2/%s" % (listener.getsockname()[1], self.SECRET)

    def run_cli(self, url_a, url_b=None):
        import subprocess
        import sys
        env = {**os.environ, "NO_PROXY": "127.0.0.1,localhost", "no_proxy": "127.0.0.1,localhost",
               "TEST_RPC_A": url_a, "TEST_RPC_B": url_b or "https://b.example"}
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "out.json"
            result = subprocess.run(
                [sys.executable, str(Path(relayer.__file__)), "header",
                 "--primary-rpc-env", "TEST_RPC_A", "--secondary-rpc-env", "TEST_RPC_B",
                 "--out", str(out)], env=env, capture_output=True, text=True, timeout=60)
            self.assertFalse(out.exists())
        return result

    def assert_clean_failure(self, result, message):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertNotIn(self.SECRET, result.stdout + result.stderr)

    def test_garbage_status_line_exits_cleanly(self):
        url = self.raw_server(b"NOT-HTTP garbage\r\n\r\n")
        self.assert_clean_failure(self.run_cli(url), "relayer: RPC eth_chainId transport error: BadStatusLine")

    def test_truncated_body_exits_cleanly(self):
        url = self.raw_server(b"HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n{\"result\"")
        self.assert_clean_failure(self.run_cli(url), "transport error: IncompleteRead")

    def test_oversized_status_line_exits_cleanly(self):
        url = self.raw_server(b"HTTP/1.1 200 " + b"A" * 70000 + b"\r\n\r\n")
        self.assert_clean_failure(self.run_cli(url), "transport error: LineTooLong")

    def test_http_client_exceptions_become_value_errors_without_the_url(self):
        import http.client
        for error in (http.client.InvalidURL("nonnumeric port: '%s@a.example'" % self.SECRET),
                      http.client.BadStatusLine("garbage"), http.client.IncompleteRead(b"x", 5),
                      http.client.LineTooLong("status line"), http.client.NotConnected(),
                      http.client.ResponseNotReady()):
            with self.subTest(error=type(error).__name__):
                with patch.object(relayer.OPENER, "open", side_effect=error):
                    with self.assertRaises(ValueError) as raised:
                        relayer.rpc("https://a.example/v2/key", "eth_chainId", [])
                self.assertEqual(str(raised.exception),
                                 "RPC eth_chainId transport error: " + type(error).__name__)

    def test_userinfo_url_exits_cleanly_and_never_prints_the_secret(self):
        for url in ("https://user:%s@a.example/x" % self.SECRET, "https://a.example:%s@b.example/" % self.SECRET,
                    "https://a.example:%s/x" % self.SECRET):
            with self.subTest(url=url):
                result = self.run_cli(url)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertRegex(result.stderr, "relayer: source RPC URL")
                self.assertNotIn("Traceback", result.stderr)
                self.assertNotIn(self.SECRET, result.stdout + result.stderr)

    def test_same_host_with_userinfo_is_rejected_without_leaking(self):
        result = self.run_cli("https://a.example/x", "https://user:%s@a.example/y" % self.SECRET)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertNotIn(self.SECRET, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stderr)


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
