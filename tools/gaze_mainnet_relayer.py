#!/usr/bin/env python3
"""Gaze v3 on-demand Polygon payouts. The watcher never signs or spends."""

import argparse
import base64
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import time

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

import onyx_payout_relayer as polygon  # source-chain primitives only; never its tx builder
from gaze_oracle_reader import OracleReader
from gaze_polygon_proofs import verify_storage


OWNER = "g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl"
RESOLVER = "g1lhflj7p4jcageekwv3235dadeyc8hlxw03rh3y"
V3 = f"gno.land/r/{OWNER}/gaze/v3/"
ADDRESS = re.compile(r"g1[02-9ac-hj-np-z]{38}")


class Halt(ValueError):
    """Actionable local diagnostics that contain no provider or wallet data."""


@dataclass(frozen=True)
class Market:
    id: str
    condition: str
    question: str
    minimum: int
    close: int

    def expected(self):
        return {
            "marketId": self.id,
            "requester": OWNER,
            "conditionId": self.condition,
            "blockNumberMin": self.minimum,
            "threshold": "1000000000000000000",
            "close": self.close,
            "canClose": True,
            "collateral": "ugnot",
            "resolver": RESOLVER,
            "creator": RESOLVER,
            "description": f"{self.question} [Polygon CTF {self.condition} by {OWNER}]",
        }


# Projected pamm.GetMarketId values. A matching ID alone does not bind the terms.
MARKETS = {
    "altman": Market(
        "537995409ac0cff756bc6bfaa0376472717b53590e08434c1661478e9c1ea525",
        "0xb4da508a1a36438fd1b44143415f7359abcbcc23c8d67cab26af43a4562ced2a",
        "Sam Altman out as OpenAI CEO before 2027?",
        99_258_851,
        1_798_779_540,
    ),
    "dune": Market(
        "7f76591856de6e7390ccb6faf5723f732e982e308082dbe4b5e57ad4ff5c0686",
        "0x8b0bff62eba47fc856e75a1b6b9693935f6dc700a554a52696efd9e402968a83",
        'Will "Dune: Part Three" be nominated for Best Picture at the 99th Academy Awards?',
        99_116_440,
        1_800_403_200,
    ),
    "united": Market(
        "9d379e7e456a20708633a84ce0955c47276d3dfaf34d9a658f3722c5e265f6d7",
        "0xe5633102d81bb159b72bdd4edf3122e7cf7193df214e8493cb8cbc7a53bb79ee",
        "Will Manchester United be relegated from the 2026-27 Premier League?",
        99_116_440,
        1_809_129_600,
    ),
}


def market_state(reader, market):
    record = reader.market(market.id)
    if record is None:
        return "not-listed"
    for field, value in market.expected().items():
        if record.get(field) != value:
            raise Halt(f"unexpected market binding: {field}")
    if record["settled"] != record["resolved"]:
        raise Halt("inconsistent settlement")
    if record["settled"]:
        return "settled-yes" if record["outcome"] else "settled-no"
    # Early closure is enabled: a verified report settles at once, before the cutoff.
    return "open"


def finalized(market, height=None):
    sources = [os.environ.get(k, "").strip() for k in ("POLYGON_RPC_A", "POLYGON_RPC_B")]
    if not all(sources):
        raise Halt("set POLYGON_RPC_A and POLYGON_RPC_B")
    header = polygon.finalized_pair(*sources, 137, block_number=height)
    if header["blockNumber"] < market.minimum:
        raise Halt("source block below the market minimum")
    return sources, header


def reported(sources, header, market):
    # Do not pay for or even assemble a header for an unreported condition.
    _, denominator = polygon.proof_slots(market.condition)
    args = [polygon.CTF, denominator, hex(header["blockNumber"])]
    counts = {polygon.hex_int(polygon.rpc(url, "eth_getStorageAt", args), "denominator") for url in sources}
    if len(counts) != 1:
        raise Halt("Polygon providers disagree on payout status")
    return counts.pop() != 0


def verified_proof(sources, header, market):
    slots = polygon.proof_slots(market.condition)
    tag = hex(header["blockNumber"])
    proofs = []
    for url in sources:
        proof = polygon.rpc(url, "eth_getProof", [polygon.CTF, list(slots), tag])
        entries = polygon.storage_entries(proof)
        if str(proof.get("address")).lower() != polygon.CTF.lower() or set(entries) != set(slots):
            raise Halt("wrong CTF account or storage keys")
        account = polygon.hex_nodes(proof.get("accountProof"), "CTF account")
        values, paths = [], []
        for slot in slots:
            entry = entries[slot]
            path = polygon.hex_nodes(entry.get("proof"), "payout slot")
            value = verify_storage(header["stateRoot"], polygon.CTF, slot, account, path)
            raw = polygon.rpc(url, "eth_getStorageAt", [polygon.CTF, slot, tag])
            if value != polygon.hex_int(entry.get("value"), "proof value") or value != polygon.hex_int(
                raw, "slot"
            ):
                raise Halt("proved value disagrees with Polygon RPC")
            values.append(value)
            paths.append(",".join(path))
        proofs.append((values, [",".join(account), *paths]))
    if proofs[0][0] != proofs[1][0]:
        raise Halt("Polygon providers disagree on the payout")
    yes, total = proofs[0][0]
    if yes > total:
        raise Halt("invalid payout fraction")
    return yes, total, proofs[0][1]


def accepted(reader, header):
    saved = reader.header(header["blockNumber"])
    if saved is None:
        return False
    if saved["signers"] < 2 or any(saved[k] != header[k] for k in ("blockNumber", "stateRoot", "timestamp")):
        raise Halt("existing header differs from finalized reference or lacks quorum")
    return True


def require_quorum(reader, entries):
    policy = reader.policy()
    if not policy["requireSignature"] or policy["threshold"] != 2 or policy["relayerCount"] != 3:
        raise Halt("expected the approved 2-of-3 oracle policy")
    if not isinstance(entries, dict) or len(entries) != 3:
        raise Halt("expected three approved operators")
    roster = {}
    for address, entry in entries.items():
        key = entry["publicKey"]
        if (
            not ADDRESS.fullmatch(address)
            or not re.fullmatch("[a-f0-9]{64}", key)
            or not reader.is_relayer(address)
        ):
            raise Halt("invalid or unregistered operator")
        event = reader.tx_event(entry["registrationTx"], "stateoracle", "RelayerRegistered")
        if event.get("relayer") != address or event.get("publicKey") != key:
            raise Halt("registration receipt does not match approved operator")
        roster[address] = key
    if len(set(roster.values())) != 3:
        raise Halt("operator public keys must be distinct")
    return roster


def audit(reader, entries):
    """Before initial listing only. Threshold changes do not affect old headers."""
    reader.check_deployment()
    require_quorum(reader, entries)
    if reader.history_counts() != {"headers": 0, "slots": 0}:
        raise Halt("review previous oracle history before listing")
    return {"registrationReceipts": 3, "historyEmpty": True}


def attest(header, roster, address, seed, dest):
    if address not in roster:
        raise Halt("unknown operator")
    private, public = polygon.signer(seed)
    if public != roster[address]:
        raise Halt("key differs from the approved roster")
    signature = private.sign(polygon.payload(137, header).encode()).hex()
    # A complete bundle is usable by any fee payer. Never log signatures.
    with os.fdopen(os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
        json.dump({"address": address, "header": header, "signature": signature}, stream)


def bundle(header, roster, attestations):
    signatures = {}
    for attestation in attestations:
        address, signature = attestation["address"], attestation["signature"]
        if address not in roster or address in signatures or attestation["header"] != header:
            raise Halt("unexpected signer, duplicate or mismatched header")
        if not re.fullmatch("[a-f0-9]{128}", signature):
            raise Halt("invalid signature encoding")
        public = Ed25519PublicKey.from_public_bytes(bytes.fromhex(roster[address]))
        public.verify(bytes.fromhex(signature), polygon.payload(137, header).encode())
        signatures[address] = signature
    if len(signatures) != 2:
        raise Halt("need two independent attestations")
    return ",".join(f"{addr}:{sig}" for addr, sig in sorted(signatures.items()))


def scan(reader, probe=False):
    """Return facts, not attestations. A source probe is allowed before listing."""
    reader.check_deployment()
    report = {
        "chain": "gnoland-1",
        "policy": reader.policy(),
        "history": reader.history_counts(),
        "markets": {},
    }
    for name, market in MARKETS.items():
        state = market_state(reader, market)
        row = report["markets"][name] = {"id": market.id, "state": state}
        if state != "open" and not probe:
            continue
        sources, header = finalized(market)
        row["polygonBlock"] = header["blockNumber"]
        if not probe and not reported(sources, header, market):
            row["source"] = "unreported"
            continue
        yes, total, paths = verified_proof(sources, header, market)
        if probe:
            account, numerator, denominator = (nodes.split(",") for nodes in paths)
            for slot, path, expected in zip(
                polygon.proof_slots(market.condition), (numerator, denominator), (yes, total)
            ):
                if reader.verify_hex(header["stateRoot"], polygon.CTF, slot, account, path) != expected:
                    raise Halt("Gno and the local state verifier disagree")
        row.update(yes=yes, total=total, source="unreported" if not total else "reported")
        if total and state == "open":
            row["headerAccepted"] = accepted(reader, header)
    return report


# One message at a time, no attached collateral. Limits are per included attempt.
LIMITS = {"header": (80_000_000, 1_000_000), "payout": (700_000_000, 2_000_000)}


def send_once(action, subject, arguments, payer, approved, journal):
    """Claim the attempt before signing. An interrupted or ambiguous attempt stays locked."""
    if not ADDRESS.fullmatch(payer) or payer == OWNER:
        raise Halt("use a dedicated fee payer, not the deployer")
    wanted, deposit = LIMITS[action]
    fee = wanted // 1000
    if approved != fee + deposit:
        raise Halt(f"review the {action} cap: {fee + deposit} ugnot")
    realm, function = (
        ("stateoracle", "SubmitHeaderBundle")
        if action == "header"
        else ("payoutresolver", "ResolvePayoutFromStateOracle")
    )
    if str(journal) in ("", ":memory:"):
        raise Halt("use a persistent journal")
    executable = shutil.which("gnokey")
    if not executable:
        raise Halt("install the reviewed gnokey on PATH")
    command = [
        executable,
        "maketx",
        "call",
        "-chainid",
        "gnoland-1",
        "-remote",
        "https://rpc.gno.land:443",
        "-pkgpath",
        V3 + realm,
        "-func",
        function,
        "-gas-wanted",
        str(wanted),
        "-gas-fee",
        f"{fee}ugnot",
        "-max-deposit",
        f"{deposit}ugnot",
        "-simulate",
        "test",
        "-broadcast",
    ]
    for value in arguments:
        command.extend(["-args", str(value)])
    # No retry after a lost RPC response. Reconcile the tx and chain state first.
    with sqlite3.connect(journal) as db:
        db.execute(
            "CREATE TABLE IF NOT EXISTS attempts(action TEXT, subject TEXT, tx TEXT, PRIMARY KEY(action, subject))"
        )
        try:
            db.execute("INSERT INTO attempts(action,subject) VALUES (?,?)", (action, str(subject)))
        except sqlite3.IntegrityError:
            raise Halt("attempt already recorded; reconcile before retrying") from None
    # Inherit the operator's TTY and stderr. Do not read or store the wallet password.
    result = subprocess.run([*command, payer], text=True, stdout=subprocess.PIPE)
    match = re.search(r"^TX HASH:\s+(\S+)", result.stdout, re.M)
    if match:
        with db:
            db.execute(
                "UPDATE attempts SET tx=? WHERE action=? AND subject=?", (match[1], action, str(subject))
            )
    if result.returncode or not match:
        raise Halt("unconfirmed attempt; reconcile journal and chain before retrying")
    tx = match[1]
    if not re.fullmatch(r"[a-fA-F0-9]{64}", tx):
        tx = base64.b64decode(tx, validate=True).hex()
    return tx


def process(reader, args):
    reader.check_deployment()
    market = MARKETS[args.market]
    state = market_state(reader, market)
    if state != "open":
        raise Halt(f"not eligible for settlement: {state}")
    entries = json.loads(args.roster.read_text())
    roster = require_quorum(reader, entries)
    sources, header = finalized(market, args.block)
    yes, total, paths = verified_proof(sources, header, market)
    if total == 0:
        raise Halt("unreported payout, not NO")
    if reader.block_time() < header["timestamp"]:
        raise Halt("Polygon block is in the future relative to Gno")
    known = accepted(reader, header)
    if args.action == "payout":
        if not known:
            raise Halt("submit and verify the exact header before payout")
        subject = market.id
        arguments = [market.id, args.block, *paths]
    else:
        if known:
            raise Halt("header already accepted; do not sign again")
        if args.action == "attest":
            attest(header, roster, args.operator, args.seed_file, args.out)
            return
        attestations = [json.loads(path.read_text()) for path in args.attestations]
        subject = args.block
        arguments = [
            137,
            args.block,
            header["timestamp"],
            header["stateRoot"],
            bundle(header, roster, attestations),
        ]
    if args.payer in roster:
        raise Halt("the fee payer must not be an attesting operator")
    # Re-read after sourcing proofs. Both endpoints can be called by other fee payers.
    require_quorum(reader, entries)
    if market_state(reader, market) != "open" or accepted(reader, header) != known:
        raise Halt("chain state changed; review again")
    tx = send_once(args.action, subject, arguments, args.payer, args.approve_max_ugnot, args.journal)
    if args.action == "header":
        event = reader.tx_event(tx, "stateoracle", "HeaderSubmitted")
        if [event[k] for k in ("chainId", "blockNumber", "timestamp", "stateRoot")] != [
            str(v) for v in arguments[:4]
        ] or not accepted(reader, header):
            raise Halt("header not confirmed; reconcile")
    else:
        event = reader.tx_event(tx, "payoutresolver", "RoutedPayoutResolved")
        if (
            event["marketId"] != market.id
            or event["blockNumber"] != str(args.block)
            or reader.settlement(market.id) != (args.block, yes, total)
            or market_state(reader, market) != ("settled-yes" if yes == total else "settled-no")
        ):
            raise Halt("unexpected or missing settlement; reconcile")
    print(json.dumps({"confirmed": args.action, "subject": subject, "tx": tx}))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("audit", help="check initial roster and empty history before listing").add_argument(
        "--roster", type=Path, required=True
    )
    actions.add_parser("check", help="read the live registry, bindings and any due payouts")
    actions.add_parser("probe", help="also verify all three Polygon proofs, even before listing")
    actions.add_parser("watch", help="read-only check every five minutes; no signing or broadcast")
    for action in ("attest", "header", "payout"):
        cmd = actions.add_parser(
            action,
            help="sign one attestation"
            if action == "attest"
            else "broadcast one reviewed mainnet transaction",
        )
        cmd.add_argument("market", choices=MARKETS)
        cmd.add_argument("--block", required=True, type=int)
        cmd.add_argument("--roster", required=True, type=Path)
        if action == "attest":
            cmd.add_argument("--operator", required=True)
            cmd.add_argument("--seed-file", required=True, type=Path)
            cmd.add_argument("--out", required=True, type=Path)
        else:
            cmd.add_argument("--payer", required=True)
            cmd.add_argument("--approve-max-ugnot", required=True, type=int)
            cmd.add_argument("--journal", required=True, type=Path)
            if action == "header":
                cmd.add_argument("--attestations", nargs=2, type=Path, required=True)
    args = parser.parse_args(argv)
    reader = OracleReader()
    if args.action == "audit":
        print(json.dumps(audit(reader, json.loads(args.roster.read_text()))))
        return
    if args.action in ("check", "watch", "probe"):
        while True:
            print(json.dumps(scan(reader, probe=args.action == "probe")), flush=True)
            if args.action != "watch":
                return
            time.sleep(300)
    process(reader, args)


if __name__ == "__main__":
    try:
        main()
    except Halt as exc:
        sys.exit(f"Relayer halted: {exc}")
    except (ValueError, KeyError, TypeError, RuntimeError, OSError, sqlite3.Error, InvalidSignature) as exc:
        # RPC errors may contain provider credentials. Never print raw responses.
        sys.exit(
            f"Relayer halted: {type(exc).__name__}. Recheck bindings, providers, quorum, caps and journal."
        )
