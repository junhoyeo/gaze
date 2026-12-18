"""Offline EIP-1186 verifier for fixed-width Ethereum state and storage tries.

Mirrors p/gaze/mpt. The caller must independently authenticate the state root.
"""

from __future__ import annotations

import re

from Crypto.Hash import keccak


def _hash(data: bytes) -> bytes:
    return keccak.new(digest_bits=256, data=data).digest()


def _hex(text: str, size: int, *, slot=False) -> bytes:
    if not isinstance(text, str) or len(text) > 2 + 2 * size or not re.fullmatch(r"0x[0-9a-fA-F]+", text):
        raise ValueError("invalid proof hex")
    digits = text[2:]
    return bytes.fromhex(digits.zfill(2 * size) if slot else digits)


def _rlp(data: bytes):
    """Decode exactly one canonical RLP item; only short nodes can be nested."""

    def read(start, limit):
        if start >= limit:
            raise ValueError("missing RLP item")
        tag = data[start]
        if tag < 0x80:
            return data[start : start + 1], start + 1
        is_list = tag >= 0xC0
        size = tag - (0xC0 if is_list else 0x80)
        pos = start + 1
        if size > 55:
            end = pos + size - 55
            if end > limit or data[pos] == 0:
                raise ValueError("invalid RLP length")
            size = int.from_bytes(data[pos:end], "big")
            if size <= 55:
                raise ValueError("noncanonical long RLP")
            pos = end
        end = pos + size
        if end > limit:
            raise ValueError("truncated RLP")
        if not is_list:
            if size == 1 and data[pos] < 0x80:
                raise ValueError("noncanonical RLP byte")
            return data[pos:end], end
        if start and end - start >= 32:
            raise ValueError("oversized embedded node")
        fields = []
        while pos < end:
            item, pos = read(pos, end)
            fields.append(item)
        return fields, end

    item, end = read(0, len(data))
    if end != len(data):
        raise ValueError("trailing RLP data")
    return item


def _reference(child):
    if isinstance(child, list):
        return len(child) in (2, 17)
    return len(child) == 32


def _walk(root: bytes, key: bytes, proof: list[str]) -> bytes | None:
    # A 64-nibble key consumes at least one nibble per nonterminal node.
    if not isinstance(proof, list) or len(proof) > 65:
        raise ValueError("invalid trie proof list")
    if not proof and root == _hash(b"\x80"):
        return None
    path = _hash(key).hex()
    node = root
    index = 0
    after_extension = False
    value = None
    while True:
        if isinstance(node, bytes):
            if index == len(proof):
                raise ValueError("incomplete trie proof")
            # Largest branch: 16 references, empty value and RLP header.
            raw = _hex(proof[index], 16 * 33 + 1 + 3)
            if _hash(raw) != node or (index and len(raw) < 32):
                raise ValueError("invalid trie node hash reference")
            index += 1
            node = _rlp(raw)
        if not isinstance(node, list) or (after_extension and len(node) != 17):
            raise ValueError("invalid trie node")
        if len(node) == 17:
            # Fixed-length secure keys cannot end at a branch.
            children = [child for child in node[:16] if child != b""]
            if not path or node[16] != b"" or len(children) < 2 or not all(map(_reference, children)):
                raise ValueError("invalid trie branch")
            node = node[int(path[0], 16)]
            if node == b"":
                break
            path = path[1:]
            after_extension = False
            continue
        if len(node) != 2 or not isinstance(node[0], bytes) or not node[0]:
            raise ValueError("invalid short trie node")
        encoded, child = node
        flag, padding = divmod(encoded[0], 16)
        if flag > 3 or (not flag & 1 and padding):
            raise ValueError("invalid compact trie path")
        prefix = encoded.hex()[1 if flag & 1 else 2 :]
        if flag & 2:
            if len(prefix) != len(path) or not isinstance(child, bytes) or not child:
                raise ValueError("invalid trie leaf")
            if path == prefix:
                value = child
            break
        if not prefix or len(prefix) >= len(path) or not _reference(child):
            raise ValueError("invalid trie extension")
        if not path.startswith(prefix):
            break
        path = path[len(prefix) :]
        node = child
        after_extension = True
    if index != len(proof):
        raise ValueError("unused trie proof nodes")
    return value


def _uint(data, width):
    if not isinstance(data, bytes) or len(data) > width or data.startswith(b"\x00"):
        raise ValueError("invalid unsigned trie integer")
    return int.from_bytes(data, "big")


def verify_storage(
    root: str, contract: str, slot: str, account_nodes: list[str], storage_nodes: list[str]
) -> int:
    """Require a present account. Only a proven missing storage slot returns zero."""
    state_root = _hex(root, 32)
    address = _hex(contract, 20)
    key = _hex(slot, 32, slot=True)
    if len(state_root) != 32 or len(address) != 20:
        raise ValueError("wrong state root or contract length")
    raw = _walk(state_root, address, account_nodes)
    if raw is None:
        raise ValueError("contract account absent")
    account = _rlp(raw)
    if (
        not isinstance(account, list)
        or len(account) != 4
        or not all(isinstance(field, bytes) for field in account)
        or len(account[2]) != 32
        or len(account[3]) != 32
    ):
        raise ValueError("invalid account record")
    _uint(account[0], 8)
    _uint(account[1], 32)
    stored = _walk(account[2], key, storage_nodes)
    if stored is None:
        return 0
    value = _uint(_rlp(stored), 32)
    if not value:
        raise ValueError("explicit zero storage leaf")
    return value
