"""Offline tests for the Gaze mainnet read-only adapter."""

import base64
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import Mock


SPEC = importlib.util.spec_from_file_location(
    "gaze_oracle_reader", Path(__file__).with_name("gaze_oracle_reader.py")
)
reader = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(reader)

MID = "ab" * 32
CID = "0x" + "cd" * 32
USER = reader._CREATOR
CONTRACT = "0x" + "12" * 20


def values(kinds, *items):
    return "\n".join(
        f"({json.dumps(item) if item is not None else ''} {kind})"
        for kind, item in zip(kinds.split(), items, strict=True)
    )


def binding(bound_id=MID, found=True, settled=True, won=True):
    if not found:
        return values(
            "bool string string string uint64 string bool bool",
            False,
            None,
            None,
            None,
            0,
            None,
            False,
            False,
        )
    return values(
        "bool string string string uint64 string bool bool",
        found,
        bound_id,
        USER,
        CID,
        25,
        "1000000000000000000",
        settled,
        won,
    )


def market(mid=MID, derived=MID, resolved=True, won=True, creator=reader._PAYOUT, condition=CID):
    return values(
        "string string int64 bool bool bool .uverse.address .uverse.address string string",
        mid,
        derived,
        500,
        False,
        resolved,
        won,
        reader._PAYOUT,
        creator,
        f'Question "A"? [Polygon CTF {condition} by {USER}]',
        "ugnot",
    )


class OracleReaderTest(unittest.TestCase):
    def setUp(self):
        self.r = reader.OracleReader()
        self.r._rpc = Mock()
        self.status = {
            "node_info": {"network": "gnoland-1"},
            "sync_info": {
                "latest_block_height": "3000000",
                "catching_up": False,
                "latest_block_time": "2026-01-01T00:00:00.234567891Z",
            },
        }

    def test_chain_and_metadata(self):
        self.r._rpc.return_value = self.status
        self.assertEqual(self.r.block_time(), 1767225600)

        def meta(path, package):
            self.assertEqual(path, "vm/qpkgmeta_json")
            return json.dumps(
                dict(
                    path=package, creator=USER, status="live", height=reader._HEIGHTS[package.split("/")[-1]]
                )
            )

        self.r._query = Mock(side_effect=meta)
        self.r.check_deployment()
        self.assertEqual(self.r._query.call_count, 3)
        for change in ({"height": 1}, {"path": "other"}, {"creator": "other"}, {"status": "inert"}):
            self.r._query.side_effect = lambda *args: json.dumps(json.loads(meta(*args)) | change)
            with self.assertRaises(ValueError):
                self.r.check_deployment()
        self.status["sync_info"]["catching_up"] = True
        with self.assertRaises(ValueError):
            self.r.block_time()
        self.status["sync_info"]["catching_up"] = False
        self.status["node_info"]["network"] = "testnet"
        with self.assertRaises(ValueError):
            self.r.check_deployment()

    def test_rpc_policy_and_relayer(self):
        result = {"Error": None, "Data": base64.b64encode(b"(2 int)\n(true bool)\n(3 int)").decode()}
        self.r._rpc.return_value = {"response": {"ResponseBase": result}}
        self.assertEqual(self.r.policy(), {"threshold": 2, "requireSignature": True, "relayerCount": 3})
        method, params = self.r._rpc.call_args.args
        self.assertEqual((method, params["path"]), ("abci_query", "vm/qeval"))
        result["Data"] = base64.b64encode(b"(false bool)").decode()
        self.assertFalse(self.r.is_relayer(USER))
        result["Error"] = {"message": "failed"}
        with self.assertRaises(RuntimeError):
            self.r.is_relayer(USER)

    def test_header(self):
        kinds = "bool uint64 uint64 string int64 int"
        self.r._query = Mock(
            side_effect=[
                values(kinds, False, 0, 0, None, 0, 0),
                values(kinds, True, 137, 42, CID, 99, 2),
                values(kinds, True, 1, 42, CID, 99, 2),
                values(kinds, True, 137, 43, CID, 99, 2),
            ]
        )
        self.assertIsNone(self.r.header(42))
        self.assertEqual(
            self.r.header(42), {"blockNumber": 42, "stateRoot": CID, "timestamp": 99, "signers": 2}
        )
        for _ in range(2):
            with self.assertRaises(ValueError):
                self.r.header(42)

    def test_binding(self):
        self.r._query = Mock(
            side_effect=[
                binding(found=False),
                binding(),
                market(),
                binding(settled=False, won=False),
                market(resolved=False, won=False),
            ]
        )
        self.assertIsNone(self.r.market(MID))
        self.assertEqual(self.r._query.call_count, 1)
        self.assertEqual(
            self.r.market(MID),
            {
                "marketId": MID,
                "requester": USER,
                "conditionId": CID,
                "blockNumberMin": 25,
                "threshold": "1000000000000000000",
                "settled": True,
                "outcome": True,
                "close": 500,
                "canClose": False,
                "resolved": True,
                "resolver": reader._PAYOUT,
                "creator": reader._PAYOUT,
                "description": f'Question "A"? [Polygon CTF {CID} by {USER}]',
                "collateral": "ugnot",
            },
        )
        self.assertFalse(self.r.market(MID)["resolved"])

    def test_market_disagreement(self):
        self.r._query = Mock(return_value=binding("00" * 32))
        with self.assertRaises(ValueError):
            self.r.market(MID)
        for change in (
            {"mid": "other"},
            {"derived": "other"},
            {"creator": USER},
            {"condition": "other"},
            {"resolved": False},
            {"won": False},
        ):
            self.r._query.side_effect = [binding(), market(**change)]
            with self.assertRaises(ValueError):
                self.r.market(MID)

    def test_proof(self):
        args = CID, CONTRACT, CID, ["0xc0"], ["0x11", "0x22"]
        self.r._query = Mock(return_value=values("string bool", "0", True))
        self.assertEqual(self.r.verify_hex(*args), 0)
        self.assertIn('[]string{"0xc0"},[]string{"0x11","0x22"}', self.r._query.call_args.args[1])
        for value, ok in (("1", False), ("-1", True), (str(2**256), True)):
            self.r._query.return_value = values("string bool", value, ok)
            with self.assertRaises(ValueError):
                self.r.verify_hex(*args)

    def test_invalid_inputs_never_reach_rpc(self):
        for method, args in [
            (self.r.header, (True,)),
            (self.r.header, (2**64,)),
            (self.r.is_relayer, (USER + '")',)),
            (self.r.market, (MID + '")',)),
            (self.r.verify_hex, (CID, CONTRACT, CID, ['0xaa"}'], ["0xcc"])),
            (self.r.verify_hex, (CID, CONTRACT, CID, ["0xaa"], [])),
        ]:
            with self.assertRaises(ValueError):
                method(*args)
        self.r._rpc.assert_not_called()


if __name__ == "__main__":
    unittest.main()
