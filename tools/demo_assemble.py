#!/usr/bin/env python3
"""Assemble the fixtures of one live demo run.

tools/demo_state_oracle.sh fetches two captures with tools/fetch_eth_proof.py and
calls this script with its work directory. The script writes two things:

1. live/fixtures_test.gno, the fixture file of the throwaway test package that
   `gno test ./live` runs.
2. One Gno run script per node transaction under <work>/node. Each script is a
   file of tools/demo_node with the fixture declarations it needs appended, so that
   `gnokey maketx run` can send it as one file.

  python3 tools/demo_assemble.py <work>
"""

import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def declarations(path):
    """Return the type block and the var block of a generated fixture file."""
    text = open(path, encoding="utf-8").read()
    body = text[text.index("\npackage ") + 1 :]
    body = body[body.index("\n") + 1 :].strip()
    index = body.index("\nvar ")
    head = body[:index]
    # The comment that names the first variable belongs to the var block.
    comment = head.rfind("\n// ")
    return head[:comment].rstrip(), body[comment + 1 :].rstrip()


def main():
    work = sys.argv[1]
    snapshot_type, polygon = declarations(os.path.join(work, "polygon.gno"))
    _, pair = declarations(os.path.join(work, "pair.gno"))

    header = "// Fixtures of one demo run, written by tools/demo_assemble.py.\n\npackage live"
    with open(os.path.join(ROOT, "live", "fixtures_test.gno"), "w", encoding="utf-8") as handle:
        handle.write("\n\n".join([header, snapshot_type, polygon, pair]) + "\n")

    fixtures = {
        "headers_and_storage.gno": [snapshot_type, polygon, pair],
        "average_from_proofs.gno": [snapshot_type, pair],
        "average_from_record.gno": [],
    }
    os.makedirs(os.path.join(work, "node"), exist_ok=True)
    for name, parts in fixtures.items():
        source = open(os.path.join(ROOT, "tools", "demo_node", name), encoding="utf-8").read().rstrip()
        with open(os.path.join(work, "node", name), "w", encoding="utf-8") as handle:
            handle.write("\n\n".join([source] + parts) + "\n")


if __name__ == "__main__":
    main()
