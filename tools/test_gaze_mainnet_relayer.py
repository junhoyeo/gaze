"""Offline Gaze v3 worker tests. No Gno wallet, live signatures or network."""

import base64
import hashlib
import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import Mock, patch

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

import gaze_mainnet_relayer as relay
from test_gaze_polygon_proofs import snapshot


ALT = relay.MARKETS["altman"]
HEADER = {
    "blockNumber": 100_000_000,
    "timestamp": ALT.close,
    "blockHash": "0x" + "35" * 32,
    "stateRoot": "0x" + "01" * 32,
}
SIGNERS = ["g1" + c * 38 for c in "qps"]
PAYER = "g1" + "a" * 38


class SourceTests(unittest.TestCase):
    def test_actual_ctf_proof_and_non_membership(self):
        # Live-chain test vectors for the legacy contract; neither provider alone is trusted.
        vectors = snapshot("PolygonCTF")
        for start, expected in [(0, (1, 1)), (2, (0, 1)), (4, (0, 0))]:
            root, contract, _, account, _ = vectors[start]
            slots = [v[2] for v in vectors[start : start + 2]]
            proof = {
                "address": contract,
                "accountProof": account,
                "storageProof": [
                    {"key": k, "proof": vectors[start + i][4], "value": hex(expected[i])}
                    for i, k in enumerate(slots)
                ],
            }

            def rpc(url, method, params):
                self.assertEqual(params[-1], hex(HEADER["blockNumber"]))
                if method == "eth_getProof":
                    return proof
                self.assertEqual(method, "eth_getStorageAt")
                return hex(expected[slots.index(params[1])])

            with (
                patch.object(relay.polygon, "proof_slots", return_value=slots),
                patch.object(relay.polygon, "rpc", side_effect=rpc),
            ):
                yes, total, paths = relay.verified_proof(("a", "b"), dict(HEADER, stateRoot=root), ALT)
                self.assertEqual((yes, total), expected)
                self.assertEqual(len(paths), 3)
                proof["storageProof"][0]["value"] = "0x7"
                with self.assertRaises(ValueError):
                    relay.verified_proof(("a", "b"), dict(HEADER, stateRoot=root), ALT)

    def test_open_markets_are_watched_and_missing_markets_are_skipped(self):
        reader = Mock()
        reader.market.side_effect = [dict(ALT.expected(), settled=False, resolved=False), None, None]
        with (
            patch.object(relay, "finalized", return_value=(["a", "b"], HEADER)) as source,
            patch.object(relay, "reported", return_value=False),
        ):
            rows = relay.scan(reader)["markets"]
        source.assert_called_once_with(ALT)
        self.assertEqual([v["state"] for v in rows.values()], ["open", "not-listed", "not-listed"])
        self.assertEqual(rows["altman"]["source"], "unreported")

    def test_mainnet_binding_is_reproducible(self):
        from Crypto.Hash import keccak

        for market in relay.MARKETS.values():
            binding = market.expected()
            fields = [
                relay.V3 + "pamm",
                "YES",
                relay.RESOLVER,
                binding["description"],
                relay.RESOLVER,
                "ugnot",
            ]
            encoded = "".join(f"{len(t.encode())}:{t}" for t in fields).encode()
            self.assertEqual(keccak.new(digest_bits=256, data=encoded).hexdigest(), market.id)

    def test_batch_preflight_stays_read_only(self):
        reader = Mock()
        reader.market.return_value = None
        reader.verify_hex.return_value = 0
        with (
            patch.object(relay, "finalized", return_value=([], HEADER)),
            patch.object(relay, "verified_proof", return_value=(0, 0, ["account", "yes", "total"])),
            patch.object(relay, "send_once", side_effect=AssertionError),
            patch.object(relay, "attest", side_effect=AssertionError),
        ):
            results = relay.scan(reader, probe=True)["markets"]
            self.assertEqual([r["source"] for r in results.values()], ["unreported"] * 3)
            self.assertEqual(reader.verify_hex.call_count, 6)
            reader.verify_hex.return_value = 1
            with self.assertRaisesRegex(ValueError, "verifier disagree"):
                relay.scan(reader, probe=True)

    def test_disagreeing_denominators(self):
        with patch.object(relay.polygon, "rpc", side_effect=["0x0", "0x1"]):
            with self.assertRaisesRegex(ValueError, "disagree"):
                relay.reported(["a", "b"], HEADER, ALT)


class LivePolicyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.reader = Mock()
        self.reader.policy.return_value = {"threshold": 2, "requireSignature": True, "relayerCount": 3}
        self.reader.history_counts.return_value = {"headers": 0, "slots": 0}
        self.reader.is_relayer.return_value = True
        self.reader.block_time.return_value = ALT.close + 1
        self.binding = dict(ALT.expected(), settled=False, resolved=False, outcome=False)
        self.reader.market.return_value = self.binding
        self.reader.header.return_value = None
        self.keys = {a: Ed25519PrivateKey.generate() for a in SIGNERS}
        self.roster = {a: k.public_key().public_bytes_raw().hex() for a, k in self.keys.items()}
        self.entries = {
            a: {"publicKey": self.roster[a], "registrationTx": f"{i:064x}"} for i, a in enumerate(SIGNERS)
        }
        self.reader.tx_event.side_effect = self.event
        self.args = SimpleNamespace(
            market="altman",
            action="payout",
            block=HEADER["blockNumber"],
            roster=self.directory / "roster",
            payer=PAYER,
            approve_max_ugnot=2_700_000,
            journal=self.directory / "attempts.sqlite3",
        )
        self.args.roster.write_text(json.dumps(self.entries))

    def event(self, tx, realm, event):
        if event == "RelayerRegistered":
            address = SIGNERS[int(tx, 16)]
            return {"relayer": address, "publicKey": self.roster[address]}
        if event == "HeaderSubmitted":
            return {"chainId": "137", **{k: str(v) for k, v in HEADER.items()}}
        self.assertEqual((realm, event), ("payoutresolver", "RoutedPayoutResolved"))
        return {"marketId": ALT.id, "blockNumber": str(self.args.block)}

    def test_history_and_roster(self):
        self.assertTrue(relay.audit(self.reader, self.entries)["historyEmpty"])
        self.reader.history_counts.return_value["headers"] = 1
        with self.assertRaisesRegex(ValueError, "history"):
            relay.audit(self.reader, self.entries)
        self.entries[SIGNERS[0]]["registrationTx"] = self.entries[SIGNERS[1]]["registrationTx"]
        with self.assertRaisesRegex(ValueError, "receipt"):
            relay.require_quorum(self.reader, self.entries)
        self.reader.policy.return_value["threshold"] = 1
        with self.assertRaisesRegex(ValueError, "2-of-3"):
            relay.require_quorum(self.reader, self.entries)

    def test_terms_and_prior_header(self):
        for field in ALT.expected():
            self.reader.market.return_value = dict(self.binding, **{field: None})
            with self.assertRaisesRegex(ValueError, "binding"):
                relay.market_state(self.reader, ALT)
        for change in [{"timestamp": 5}, {"stateRoot": "different"}, {"signers": 1}]:
            self.reader.header.return_value = {**HEADER, "signers": 2, **change}
            with self.assertRaisesRegex(ValueError, "header"):
                relay.accepted(self.reader, HEADER)

    def test_attestations_and_bundle(self):
        files = []
        for i, a in enumerate(SIGNERS[:2]):
            path = self.directory / str(i)
            with patch.object(relay.polygon, "signer", return_value=(self.keys[a], self.roster[a])):
                relay.attest(HEADER, self.roster, a, "unused", path)
            self.assertFalse(path.stat().st_mode & 0o077)
            files.append(path)
        signed = [json.loads(p.read_text()) for p in files]
        with self.assertRaises(ValueError):
            relay.bundle(HEADER, self.roster, [signed[0]] * 2)
        with self.assertRaises(InvalidSignature):
            relay.bundle(HEADER, self.roster, [signed[0], dict(signed[1], signature="00" * 64)])
        self.args.action = "header"
        self.args.attestations = files

        def send(*args):
            self.assertEqual(args[0], "header")
            self.assertEqual(args[2][-1], relay.bundle(HEADER, self.roster, signed))
            self.reader.header.return_value = dict(HEADER, signers=2)
            return "test-tx"

        with (
            patch.object(relay, "finalized", return_value=([], HEADER)),
            patch.object(relay, "verified_proof", return_value=(1, 1, [])),
            patch.object(relay, "send_once", side_effect=send),
        ):
            relay.process(self.reader, self.args)
            with self.assertRaisesRegex(ValueError, "already accepted"):
                relay.process(self.reader, self.args)

    def test_settled_market_is_not_eligible(self):
        self.reader.market.return_value = dict(self.binding, settled=True, resolved=True, outcome=False)
        with self.assertRaisesRegex(relay.Halt, "not eligible"):
            relay.process(self.reader, self.args)

    def test_unreported_or_uncommitted_header_never_pays(self):
        with (
            patch.object(relay, "finalized", return_value=([], HEADER)),
            patch.object(relay, "send_once") as send,
        ):
            for pair in [(0, 0), (1, 1)]:
                with (
                    patch.object(relay, "verified_proof", return_value=(*pair, [])),
                    self.assertRaises(ValueError),
                ):
                    relay.process(self.reader, self.args)
            send.assert_not_called()

    def test_full_yes_no_split_and_exact_readback(self):
        self.reader.header.return_value = dict(HEADER, signers=2)
        for yes, total in [(1, 1), (0, 1), (1, 2)]:
            self.reader.market.return_value = self.binding
            self.reader.settlement.return_value = (self.args.block, yes, total)

            def send(*args):
                self.assertEqual(args[2][:2], [ALT.id, self.args.block])
                self.reader.market.return_value = dict(
                    self.binding, settled=True, resolved=True, outcome=yes == total
                )
                return "test-tx"

            with (
                patch.object(relay, "finalized", return_value=([], HEADER)),
                patch.object(relay, "verified_proof", return_value=(yes, total, ["account", "yes", "total"])),
                patch.object(relay, "send_once", side_effect=send),
            ):
                relay.process(self.reader, self.args)
                self.reader.market.return_value = self.binding
                self.reader.settlement.return_value = (self.args.block + 1, yes, total)
                with self.assertRaisesRegex(relay.Halt, "unexpected or missing settlement"):
                    relay.process(self.reader, self.args)

    def test_ambiguous_payment_is_not_retried(self):
        args = ("header", 300, [], PAYER, 1_080_000, self.args.journal)
        with (
            patch.object(relay.shutil, "which", return_value="gnokey"),
            patch.object(relay.subprocess, "run") as run,
        ):
            with self.assertRaises(ValueError):
                relay.send_once(*args[:4], 1_079_999, self.args.journal)
            run.return_value = SimpleNamespace(returncode=1, stdout="TX HASH: " + "00" * 32)
            with self.assertRaisesRegex(relay.Halt, "unconfirmed attempt"):
                relay.send_once(*args)
            with self.assertRaisesRegex(ValueError, "reconcile"):
                relay.send_once(*args)
            run.assert_called_once()
            command = run.call_args.args[0]
            self.assertIn("gnoland-1", command)
            self.assertNotIn("-send", command)

    def test_inclusion_is_bound_to_transaction_and_realm(self):
        reader = relay.OracleReader()
        digest = hashlib.sha256(b"tx").digest()
        evt = {
            "pkg_path": relay.V3 + "stateoracle",
            "type": "RelayerRegistered",
            "attrs": [{"key": "publicKey", "value": "abc"}],
        }
        response = {"Events": [evt], "Error": None}
        reader._rpc = Mock(
            return_value={
                "height": "2700000",
                "hash": base64.b64encode(digest).decode(),
                "tx": base64.b64encode(b"tx").decode(),
                "tx_result": {"ResponseBase": response},
            }
        )
        args = digest.hex(), "stateoracle", "RelayerRegistered"
        self.assertEqual(reader.tx_event(*args)["publicKey"], "abc")
        evt["pkg_path"] = "other"
        with self.assertRaises(ValueError):
            reader.tx_event(*args)
