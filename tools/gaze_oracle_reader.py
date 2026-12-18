"""Read-only Gaze v3 mainnet views. Trusts the selected Gno RPC (not a light client).

Instantiate OracleReader(), then call check_deployment() before using the views.
Separate calls observe latest state, not a shared historical snapshot.
"""

import base64
import datetime
import hashlib
import json
import re
import urllib.request


_CREATOR = "g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl"
_PREFIX = f"gno.land/r/{_CREATOR}/gaze/v3/"
_PAYOUT = "g1lhflj7p4jcageekwv3235dadeyc8hlxw03rh3y"
_HEIGHTS = {"stateoracle": 2358999, "pamm": 2359022, "payoutresolver": 2366841}
_ADDRESS = r"g1[02-9ac-hj-np-z]{38}"
_WORD = r"0x[0-9a-fA-F]{64}"


def _validate(text, pattern, label):
    if not isinstance(text, str) or not re.fullmatch(pattern, text):
        raise ValueError(f"invalid {label}")


def _scalar(line, kind):
    # vm/qeval renders zero-value strings as ( string), not ("" string).
    suffix = f" {kind})"
    if not line.startswith("(") or not line.endswith(suffix):
        raise ValueError(f"expected Gno {kind}")
    value = line[1 : -len(suffix)]
    if kind in ("string", ".uverse.address"):
        text = json.loads(value) if value else ""
        if not isinstance(text, str):
            raise ValueError("invalid Gno string")
        return text
    if kind == "bool":
        _validate(value, "true|false", "Gno bool")
        return value == "true"
    _validate(value, r"0|[1-9][0-9]*", "nonnegative Gno integer")
    if int(value) >= 1 << (64 if kind == "uint64" else 63):
        raise ValueError("Gno integer out of range")
    return int(value)


def _proof(nodes):
    # A 64-nibble trie path has at most 65 nodes. The largest branch holds
    # 16 hash links, one empty value and a three-byte RLP prefix.
    if not isinstance(nodes, list) or not 1 <= len(nodes) <= 65:
        raise ValueError("expected proof nodes")
    for node in nodes:
        _validate(node, r"0x(?:[0-9a-fA-F]{2}){1,532}", "proof node")
    return "[]string{" + ",".join(map(json.dumps, nodes)) + "}"


class OracleReader:
    def __init__(self, rpc_url="https://rpc.gno.land"):
        self.rpc_url = rpc_url

    def _rpc(self, method, params):
        body = {"jsonrpc": "2.0", "id": "1", "method": method, "params": params}
        request = urllib.request.Request(
            self.rpc_url, json.dumps(body).encode(), {"Content-Type": "application/json"}
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                reply = json.load(response)
        except OSError as exc:
            raise RuntimeError(f"Gno {method} request failed") from exc
        if reply.get("id") != "1" or reply.get("error") or "result" not in reply:
            raise RuntimeError(f"invalid Gno {method} response")
        return reply["result"]

    def _query(self, path, text):
        result = self._rpc(
            "abci_query",
            {"path": path, "height": "0", "prove": False, "data": base64.b64encode(text.encode()).decode()},
        )
        response = result["response"]["ResponseBase"]
        if response["Error"] is not None:
            raise RuntimeError(f"Gno {path} query failed")
        return base64.b64decode(response["Data"], validate=True).decode()

    def _eval(self, realm, expression, kinds):
        # Select scalar fields inside the VM: qeval_json can return object references.
        lines = self._query("vm/qeval", _PREFIX + realm + "." + expression).splitlines()
        return tuple(_scalar(line, kind) for line, kind in zip(lines, kinds.split(), strict=True))

    def block_time(self) -> int:
        status = self._rpc("status", {})
        sync = status["sync_info"]
        if (
            status["node_info"]["network"] != "gnoland-1"
            or sync["catching_up"] is not False
            or int(sync["latest_block_height"]) <= 0
        ):
            raise ValueError("expected a synced gnoland-1 RPC")
        timestamp = datetime.datetime.fromisoformat(sync["latest_block_time"].replace("Z", "+00:00"))
        if timestamp.utcoffset() != datetime.timedelta(0) or timestamp.timestamp() <= 0:
            raise ValueError("invalid UTC block time")
        return int(timestamp.timestamp())

    def check_deployment(self) -> None:
        self.block_time()
        for realm, height in _HEIGHTS.items():
            path = _PREFIX + realm
            meta = json.loads(self._query("vm/qpkgmeta_json", path))
            if (
                meta["path"] != path
                or meta["status"] != "live"
                or meta["creator"] != _CREATOR
                or type(meta["height"]) is not int
                or meta["height"] != height
            ):
                raise ValueError(f"unexpected {realm} deployment")

    def policy(self) -> dict:
        threshold, required, count = self._eval(
            "stateoracle",
            "func() (int,bool,int) {return Threshold(),RequireSignature(),RelayerCount()}()",
            "int bool int",
        )
        return {"threshold": threshold, "requireSignature": required, "relayerCount": count}

    def is_relayer(self, address: str) -> bool:
        _validate(address, _ADDRESS, "relayer address")
        (registered,) = self._eval("stateoracle", f'IsRelayer(address("{address}"))', "bool")
        return registered

    def history_counts(self):
        headers, slots = self._eval(
            "stateoracle", "func() (int,int) {return HeaderCount(),SlotCount()}()", "int int"
        )
        return {"headers": headers, "slots": slots}

    def tx_event(self, tx_hash, realm, event):
        _validate(tx_hash, r"[0-9a-fA-F]{64}", "transaction hash")
        encoded = base64.b64encode(bytes.fromhex(tx_hash)).decode()
        result = self._rpc("tx", {"hash": encoded, "prove": False})
        tx = base64.b64decode(result["tx"], validate=True)
        base = result["tx_result"]["ResponseBase"]
        if (
            result["hash"] != encoded
            or hashlib.sha256(tx).hexdigest() != tx_hash.lower()
            or int(result["height"]) < _HEIGHTS[realm]
            or base["Error"] is not None
        ):
            raise ValueError("unconfirmed or mismatched transaction")
        matches = [
            e["attrs"]
            for e in base["Events"]
            if e.get("pkg_path") == _PREFIX + realm and e.get("type") == event
        ]
        if len(matches) != 1:
            raise ValueError("missing or ambiguous event")
        attrs = {a["key"]: a["value"] for a in matches[0]}
        if len(attrs) != len(matches[0]):
            raise ValueError("duplicate event attributes")
        return attrs

    def settlement(self, market_id):
        _validate(market_id, r"[0-9a-f]{64}", "market ID")
        valid, number, yes, total = self._eval(
            "payoutresolver",
            "func() (bool,uint64,string,string) "
            f'{{c,ok:=ConditionOf("{market_id}"); return ok && c.Settled,c.BlockNumber,c.Numerator,c.Denominator}}()',
            "bool uint64 string string",
        )
        if not valid:
            raise ValueError("missing settled binding")
        return number, int(yes), int(total)

    def header(self, block: int) -> dict | None:
        if type(block) is not int or not 0 < block < 2**64:
            raise ValueError("invalid block number")
        found, chain, number, root, timestamp, signers = self._eval(
            "stateoracle",
            f"func() (bool,uint64,uint64,string,int64,int) {{h,ok:=HeaderOf(137,{block}); "
            "return ok,h.ChainId,h.BlockNumber,h.StateRoot,h.Timestamp,h.Signers}()",
            "bool uint64 uint64 string int64 int",
        )
        if not found:
            if any((chain, number, root, timestamp, signers)):
                raise ValueError("inconsistent absent header")
            return None
        if chain != 137 or number != block or not timestamp:
            raise ValueError("inconsistent Polygon header")
        _validate(root, _WORD, "state root")
        return {"blockNumber": number, "stateRoot": root, "timestamp": timestamp, "signers": signers}

    def market(self, market_id: str) -> dict | None:
        _validate(market_id, r"[0-9a-f]{64}", "market ID")
        found, bound_id, requester, condition, minimum, threshold, settled, outcome = self._eval(
            "payoutresolver",
            "func() (bool,string,string,string,uint64,string,bool,bool) "
            f'{{c,ok:=ConditionOf("{market_id}"); return ok,c.MarketId,c.Requester,c.ConditionId,'
            "c.BlockNumberMin,c.Threshold,c.Settled,c.Outcome}()",
            "bool string string string uint64 string bool bool",
        )
        if not found:
            if any((bound_id, requester, condition, minimum, threshold, settled, outcome)):
                raise ValueError("inconsistent absent binding")
            return None
        _validate(requester, _ADDRESS, "requester")
        _validate(condition, r"0x[0-9a-f]{64}", "condition ID")
        _validate(threshold, r"[1-9][0-9]{0,18}", "threshold")
        if bound_id != market_id or minimum == 0 or int(threshold) > 10**18:
            raise ValueError("invalid payout binding")
        mid, derived, close, can_close, resolved, won, resolver, creator, description, collateral = (
            self._eval(
                "pamm",
                "func() (string,string,int64,bool,bool,bool,address,address,string,string) "
                f'{{m:=GetMarket("{market_id}"); return m.Id,GetMarketId(m.Creator,m.Description,m.Resolver,m.Collateral),'
                "m.Close,m.CanClose,m.Resolved,m.Outcome,m.Resolver,m.Creator,m.Description,m.Collateral}()",
                "string string int64 bool bool bool .uverse.address .uverse.address string string",
            )
        )
        if not (
            mid == derived == market_id
            and resolver == creator == _PAYOUT
            and close > 0
            and description.endswith(f" [Polygon CTF {condition} by {requester}]")
            and resolved == settled
            and won == outcome
            and (settled or not won)
        ):
            raise ValueError("pamm market and payout binding disagree")
        return {
            "marketId": mid,
            "requester": requester,
            "conditionId": condition,
            "blockNumberMin": minimum,
            "threshold": threshold,
            "settled": settled,
            "outcome": outcome,
            "close": close,
            "canClose": can_close,
            "resolved": resolved,
            "resolver": resolver,
            "creator": creator,
            "description": description,
            "collateral": collateral,
        }

    def verify_hex(
        self, root: str, contract: str, slot: str, account_nodes: list[str], storage_nodes: list[str]
    ) -> int:
        _validate(root, _WORD, "state root")
        _validate(contract, r"0x[0-9a-fA-F]{40}", "contract")
        _validate(slot, _WORD, "storage slot")
        value, ok = self._eval(
            "stateoracle",
            f'VerifyHex("{root}","{contract}","{slot}",{_proof(account_nodes)},{_proof(storage_nodes)})',
            "string bool",
        )
        if not ok:
            raise ValueError("stateoracle.VerifyHex rejected proof")
        _validate(value, r"0|[1-9][0-9]{0,77}", "proof value")
        if int(value) >= 2**256:
            raise ValueError("proof value exceeds uint256")
        return int(value)
