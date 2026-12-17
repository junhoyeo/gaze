#!/usr/bin/env python3
"""Owner-gated preparation of finalized Polygon headers and Gaze payout proofs.

No network writes happen unless --broadcast is explicitly supplied. A signer is
never registered automatically and its private key is never included in evidence.
"""
import argparse
import http.client
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path

ORACLE = "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
CTF = "0x4D97DCd97eC945f40cF65F87097ACe5EA0476045"
HEX32 = re.compile(r"0x[0-9a-fA-F]{64}\Z")
LOOPBACK_HOSTS = ("127.0.0.1", "localhost")
URL_FORBIDDEN = re.compile(r"[\x00-\x20\x7f\\]")
HEX_QUANTITY = re.compile(r"0x[0-9a-fA-F]+\Z")
HEX_NODE = re.compile(r"0x(?:[0-9a-fA-F]{2})*\Z")
MARKET = re.compile(r"[0-9a-fA-F]{64}\Z")


def check_rpc_url(url):
    """Validate a source RPC URL and return (scheme, host, port).

    Every message here is URL-free: provider URLs usually carry API keys. The host
    checked here must be the host urllib connects to, so anything urllib would
    rewrite (userinfo, percent-escapes) is refused instead of normalised.
    """
    if not isinstance(url, str) or URL_FORBIDDEN.search(url):
        raise ValueError("source RPC URL is malformed")
    try:
        parts = urllib.parse.urlsplit(url)
        netloc = parts.netloc
    except ValueError:
        raise ValueError("source RPC URL is malformed") from None
    if parts.scheme not in ("https", "http"):
        raise ValueError("source RPC must be HTTPS (loopback HTTP with an explicit port is allowed)")
    if "@" in netloc:
        raise ValueError("source RPC URL must not contain user:password@ credentials "
                         "(put the provider key in the URL path or query)")
    if "%" in netloc:
        raise ValueError("source RPC URL host must not contain percent-escapes")
    try:
        host, port = parts.hostname, parts.port
    except ValueError:
        raise ValueError("source RPC URL is malformed") from None
    if not host:
        raise ValueError("source RPC URL has no host")
    if parts.scheme == "https":
        return parts.scheme, host, port or 443
    if host in LOOPBACK_HOSTS and port is not None:
        return parts.scheme, host, port
    raise ValueError("source RPC must be HTTPS (loopback HTTP with an explicit port is allowed)")


class RefuseDowngradeRedirect(urllib.request.HTTPRedirectHandler):
    """Follow redirects only to destinations the RPC URL policy would accept directly."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        target = urllib.parse.urljoin(req.full_url, newurl)
        if urllib.parse.urlsplit(req.full_url).scheme == "https" \
                and urllib.parse.urlsplit(target).scheme != "https":
            raise ValueError("source RPC redirected from HTTPS to a non-HTTPS URL; refusing")
        check_rpc_url(target)
        return super().redirect_request(req, fp, code, msg, headers, target)


OPENER = urllib.request.build_opener(RefuseDowngradeRedirect)


def rpc(url, method, params):
    check_rpc_url(url)
    request = urllib.request.Request(
        url, data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
        headers={"Content-Type": "application/json"})
    try:
        with OPENER.open(request, timeout=25) as response:
            raw = response.read()
    except http.client.HTTPException as error:
        # Not an OSError, and its text can echo the URL (InvalidURL), so report the type only.
        raise ValueError("RPC %s transport error: %s" % (method, type(error).__name__)) from None
    try:
        body = json.loads(raw)
    except (ValueError, RecursionError):
        raise ValueError("RPC %s returned a response that is not valid JSON" % method) from None
    if not isinstance(body, dict):
        raise ValueError("RPC %s returned a malformed JSON-RPC response" % method)
    if body.get("error") or "result" not in body or body["result"] is None:
        raise ValueError("RPC %s failed: %s" % (method, body.get("error", "missing result")))
    return body["result"]


def hex_int(value, what):
    if not isinstance(value, str) or not HEX_QUANTITY.fullmatch(value):
        raise ValueError("malformed %s in RPC response (expected a 0x-prefixed hex string)" % what)
    return int(value, 16)


def hex_nodes(value, what):
    if not isinstance(value, list) or not all(
            isinstance(node, str) and HEX_NODE.fullmatch(node) for node in value):
        raise ValueError("malformed %s in RPC response (expected a list of 0x-prefixed hex nodes)" % what)
    return value


def check_header(block):
    if not isinstance(block, dict):
        raise ValueError("invalid block")
    try:
        height = hex_int(block["number"], "block number")
        timestamp = hex_int(block["timestamp"], "block timestamp")
        root = block["stateRoot"].lower()
        block_hash = block["hash"].lower()
    except (KeyError, ValueError, TypeError, AttributeError) as error:
        raise ValueError("invalid source header fields") from error
    if height < 1 or timestamp < 1 or not HEX32.fullmatch(root) or not HEX32.fullmatch(block_hash):
        raise ValueError("invalid finalized header")
    return {"blockNumber": height, "timestamp": timestamp, "stateRoot": root, "blockHash": block_hash}


def provider_identity(url):
    """Canonical operator identity: the host, plus the port for loopback nodes."""
    scheme, host, port = check_rpc_url(url)
    host = host.rstrip(".")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        try:  # legacy inet_aton spellings such as 2130706433 or 0x7f.1
            address = ipaddress.IPv4Address(socket.inet_aton(host))
        except (OSError, ValueError):
            address = None
    if address is not None:
        mapped = getattr(address, "ipv4_mapped", None)
        host = (mapped or address).compressed
    else:
        try:
            host = host.encode("idna").decode("ascii").lower()
        except UnicodeError:
            raise ValueError("source RPC URL is malformed") from None
    if host == "localhost":
        host = "127.0.0.1"
    return (host, port) if host in ("127.0.0.1", "::1") else (host,)


def finalized_pair(primary, secondary, chain_id, block_number=None):
    if provider_identity(primary) == provider_identity(secondary):
        raise ValueError("independent source RPC providers are required (same host)")
    for url in (primary, secondary):
        if hex_int(rpc(url, "eth_chainId", []), "chain id") != chain_id:
            raise ValueError("source chain id mismatch")
    finalized = [check_header(rpc(url, "eth_getBlockByNumber", ["finalized", False]))
                 for url in (primary, secondary)]
    common_finalized = min(entry["blockNumber"] for entry in finalized)
    height = common_finalized if block_number is None else block_number
    if height < 1:
        raise ValueError("source block number must be positive")
    if height > common_finalized:
        raise ValueError("requested source block is not finalized by both RPC nodes")
    a, b = [check_header(rpc(url, "eth_getBlockByNumber", [hex(height), False]))
            for url in (primary, secondary)]
    if a != b or a["blockNumber"] != height:
        raise ValueError("independent RPC nodes disagree on canonical finalized header")
    # If a provider's finality response is already at the selected height,
    # its exact-height re-read must match that response too.
    for tip, exact in zip(finalized, (a, b)):
        if tip["blockNumber"] == height and tip != exact:
            raise ValueError("RPC finalized tag disagrees with exact-height header")
    return a


def payload(chain_id, header):
    return "%d|%d|%d|%s" % (
        chain_id, header["blockNumber"], header["timestamp"], header["stateRoot"])


def signer(seed_file):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from cryptography.hazmat.primitives import serialization
    path = Path(seed_file)
    if os.name != "nt" and path.stat().st_mode & 0o077:
        raise ValueError("signer seed file must be private (chmod 600)")
    seed = bytes.fromhex(path.read_text(encoding="ascii").strip())
    if len(seed) != 32:
        raise ValueError("seed must be 32 bytes encoded as hex")
    key = Ed25519PrivateKey.from_private_bytes(seed)
    pub = key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw).hex()
    return key, pub


def new_key(path):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from cryptography.hazmat.primitives import serialization
    key = Ed25519PrivateKey.generate()
    seed = key.private_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PrivateFormat.Raw,
        encryption_algorithm=serialization.NoEncryption())
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as handle:
        handle.write(seed.hex() + "\n")
    return key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw).hex()


def call_command(realm, function, args, settings):
    cmd = ["gnokey", "maketx", "call", "-pkgpath", realm, "-func", function]
    for argument in args:
        cmd.extend(["-args", str(argument)])
    cmd.extend(["-home", os.path.expanduser(settings.key_home), "-remote", settings.onyx_rpc,
                "-chainid", settings.onyx_chain, "-gas-fee", settings.gas_fee,
                "-gas-wanted", settings.gas_wanted, "-max-deposit", settings.max_deposit,
                "-broadcast", settings.key_name or "YOUR_GNOKEY_ACCOUNT"])
    return cmd


def proof_slots(condition_id):
    try:
        from Crypto.Hash import keccak
    except ImportError as error:
        raise RuntimeError("payout proofs require pycryptodome") from error
    if not HEX32.fullmatch(condition_id):
        raise ValueError("condition id must be a 32-byte 0x-prefixed hex value")
    def digest(raw):
        obj = keccak.new(digest_bits=256)
        obj.update(raw)
        return obj.digest()
    condition = bytes.fromhex(condition_id[2:])
    numerator = digest(digest(condition + bytes(31) + b"\x03"))
    denominator = digest(condition + bytes(31) + b"\x04")
    return "0x" + numerator.hex(), "0x" + denominator.hex()


def storage_entries(proof):
    if not isinstance(proof, dict):
        raise ValueError("malformed eth_getProof response (expected an object)")
    entries = proof.get("storageProof", [])
    if not isinstance(entries, list) or not all(
            isinstance(entry, dict) and isinstance(entry.get("key"), str) for entry in entries):
        raise ValueError("malformed storageProof in eth_getProof response")
    by_key = {entry["key"].lower(): entry for entry in entries}
    if len(by_key) != len(entries):
        raise ValueError("missing or duplicated payout slot in proof")
    return by_key


def proof_evidence(primary, secondary, header, condition_id, contract):
    if contract.lower() != CTF.lower():
        raise ValueError("only immutable legacy Polygon ConditionalTokens is supported")
    numerator, denominator = proof_slots(condition_id)
    block_tag = hex(header["blockNumber"])
    slots = [numerator, denominator]
    responses = [rpc(url, "eth_getProof", [contract, slots, block_tag])
                 for url in (primary, secondary)]
    values = []
    for url, proof in zip((primary, secondary), responses):
        by_key = storage_entries(proof)
        if len(by_key) != 2 or set(by_key) != set(slots):
            raise ValueError("missing or duplicated payout slot in proof")
        observed = []
        for slot in slots:
            value = hex_int(by_key[slot].get("value"), "storage proof value")
            at = hex_int(rpc(url, "eth_getStorageAt", [contract, slot, block_tag]),
                         "eth_getStorageAt result")
            if value != at:
                raise ValueError("eth_getProof and eth_getStorageAt disagree")
            observed.append(value)
        values.append(observed)
    if values[0] != values[1]:
        raise ValueError("independent payout RPC nodes disagree")
    yes, total = values[0]
    if total == 0:
        raise ValueError("source payout not reported (zero denominator); never infer NO")
    if yes > total:
        raise ValueError("YES numerator exceeds reported denominator")
    proof = responses[0]
    address = proof.get("address")
    if not isinstance(address, str) or address.lower() != contract.lower():
        raise ValueError("invalid or missing ConditionalTokens account proof")
    account_proof = hex_nodes(proof.get("accountProof"), "account proof")
    if not account_proof:
        raise ValueError("invalid or missing ConditionalTokens account proof")
    by_key = storage_entries(proof)
    storage_proofs = {slot: hex_nodes(by_key[slot].get("proof"), "storage proof") for slot in slots}
    for slot in slots:
        if not storage_proofs[slot]:
            raise ValueError("missing storage proof nodes")
    return {
        "contract": contract, "conditionId": condition_id, "blockNumber": header["blockNumber"],
        "numeratorSlot": numerator, "denominatorSlot": denominator,
        "yesNumerator": yes, "denominator": total,
        "accountProof": ",".join(account_proof),
        "numeratorProof": ",".join(storage_proofs[numerator]),
        "denominatorProof": ",".join(storage_proofs[denominator]),
    }


def write_evidence(path, record):
    path = Path(path)
    with path.open("x", encoding="utf-8") as handle:
        json.dump(record, handle, indent=2)
        handle.write("\n")


def rpc_url_from_env(parser, name):
    value = os.environ.get(name, "").strip()
    if not value:
        parser.error("environment variable %s is not set or empty" % name)
    return value


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("command", choices=["keygen", "header", "payout"])
    parser.add_argument("--primary-rpc-env", metavar="NAME",
                        help="name of the environment variable holding the first Polygon RPC URL "
                             "(URLs carry API keys, so they are never accepted on the command line)")
    parser.add_argument("--secondary-rpc-env", metavar="NAME",
                        help="name of the environment variable holding the second, independently "
                             "operated Polygon RPC URL")
    parser.add_argument("--seed-file")
    parser.add_argument("--out", required=True)
    parser.add_argument("--source-chain", type=int, default=137)
    parser.add_argument("--block-number", type=int,
                        help="exact finalized Polygon height (required for payout)")
    parser.add_argument("--relayer-address",
                        help="owner-registered Gno relayer address; recorded in the evidence only. "
                             "SubmitHeader authorizes the transaction sender (the --key-name account), "
                             "so confirm that account's address equals this value before broadcasting")
    parser.add_argument("--condition-id")
    parser.add_argument("--market-id")
    parser.add_argument("--min-block", type=int)
    parser.add_argument("--resolver-realm", help="exact deployed resolver realm path")
    parser.add_argument("--onyx-rpc", default="https://rpc.onyx.testnets.gno.land")
    parser.add_argument("--onyx-chain", default="onyx-1")
    parser.add_argument("--key-home", default="~/.config/gno")
    parser.add_argument("--key-name", help="gnokey account approved to broadcast")
    parser.add_argument("--gas-fee", default="1000000ugnot")
    parser.add_argument("--gas-wanted", default="1000000000")
    parser.add_argument("--max-deposit", default="0ugnot")
    parser.add_argument("--broadcast", action="store_true")
    parser.add_argument("--owner-approved", action="store_true", help="confirm the relayer was approved by the oracle owner")
    args = parser.parse_args(argv)
    if args.command == "keygen":
        if args.broadcast:
            parser.error("keygen cannot broadcast")
        pub = new_key(args.out)
        print("public key (owner must register manually):", pub)
        return 0
    if not args.primary_rpc_env or not args.secondary_rpc_env:
        parser.error("two independent source RPCs are required (--primary-rpc-env, --secondary-rpc-env)")
    primary_rpc, secondary_rpc = [rpc_url_from_env(parser, name) for name in
                                  (args.primary_rpc_env, args.secondary_rpc_env)]
    if args.source_chain != 137:
        parser.error("this relayer currently supports only Polygon legacy CTF (137)")
    if args.block_number is not None and args.block_number < 1:
        parser.error("--block-number must be positive")
    if args.command == "payout":
        if args.broadcast:
            parser.error("payout broadcasts must be reviewed and submitted manually after the header is on-chain")
        if args.block_number is None:
            parser.error("payout needs --block-number matching the submitted Onyx header")
    if args.broadcast and (not args.owner_approved or not args.key_name):
        parser.error("broadcast requires --owner-approved and --key-name")
    if args.broadcast and args.block_number is None:
        parser.error("--broadcast requires --block-number set to the height of the reviewed artifact")
    header = finalized_pair(primary_rpc, secondary_rpc, args.source_chain,
                            block_number=args.block_number)
    record = {"sourceChain": args.source_chain, "finality": "finalized", "header": header}
    if args.command == "header":
        if not args.seed_file:
            parser.error("header needs --seed-file")
        if not args.relayer_address:
            parser.error("header needs --relayer-address")
        key, pub = signer(args.seed_file)
        message = payload(args.source_chain, header)
        signature = key.sign(message.encode()).hex()
        key.public_key().verify(bytes.fromhex(signature), message.encode())
        record.update({"relayerAddress": args.relayer_address, "publicKey": pub,
                       "signedPayload": message, "signature": signature})
        command = call_command(ORACLE, "SubmitHeader", [
            args.source_chain, header["blockNumber"], header["timestamp"],
            header["stateRoot"], signature], args)
    else:
        if not args.market_id or not MARKET.fullmatch(args.market_id):
            parser.error("payout needs --market-id (64 hexadecimal characters)")
        if not args.condition_id or not args.resolver_realm or args.min_block is None:
            parser.error("payout needs --condition-id, --resolver-realm and --min-block")
        if header["blockNumber"] < args.min_block:
            raise ValueError("finalized proof is below the market's minimum source block")
        proof = proof_evidence(primary_rpc, secondary_rpc, header, args.condition_id, CTF)
        record["payout"] = proof
        command = call_command(args.resolver_realm, "ResolvePayoutFromStateOracle", [
            args.market_id, header["blockNumber"], proof["accountProof"],
            proof["numeratorProof"], proof["denominatorProof"]], args)
    record["broadcastCommand"] = command
    write_evidence(args.out, record)
    print("Evidence written:", args.out)
    print("Broadcast disabled by default. Verify owner registration, header inclusion and the exact market binding.")
    if args.broadcast:
        if not args.onyx_chain == "onyx-1" or not args.onyx_rpc.startswith("https://"):
            raise ValueError("public broadcast requires the pinned Onyx network and HTTPS")
        if not args.relayer_address.startswith("g1"):
            raise ValueError("relayer address must be canonical")
        print("Broadcasting the finalized signed header with the approved gnokey account.")
        subprocess.run(command, check=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError, OSError) as error:
        print("relayer: " + str(error), file=sys.stderr)
        sys.exit(1)
