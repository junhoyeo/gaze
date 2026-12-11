#!/usr/bin/env python3
"""Read the settled demo state back from a gnodev node and check it.

tools/demo_state_oracle.sh runs this after its three node transactions. The
script prints the market, resolver, and state oracle views, then exits non zero
unless the node holds exactly the state that the transactions produce:

1. three markets in r/gauge/pamm, all resolved, with the same ids and outcomes in
   r/gauge/resolver
2. one storage market, and two average markets on one range with opposite outcomes
3. one recorded average in r/gauge/stateoracle, with the same blocks and value as
   both average markets
4. a VerifyHex call that returns true for the live slot of the run

  python3 tools/demo_check_node.py <node rpc> <file with the VerifyHex expression>
"""

import ast
import base64
import json
import re
import sys
import urllib.parse
import urllib.request


def qeval(rpc, expression):
    """Evaluate an expression in the node and return the result text."""
    data = urllib.parse.quote(base64.b64encode(expression.encode()).decode())
    url = rpc + "/abci_query?path=%22vm/qeval%22&data=" + data
    with urllib.request.urlopen(url, timeout=60) as response:
        body = json.load(response)["result"]["response"]
    error = body.get("ResponseBase", {}).get("Error")
    raw = body.get("ResponseBase", {}).get("Data")
    if error or not raw:
        raise SystemExit("qeval failed for %s: %s" % (expression[:80], json.dumps(body)[:400]))
    return base64.b64decode(raw).decode(errors="replace")


def render(rpc, realm):
    text = qeval(rpc, 'gno.land/r/gauge/%s.Render("")' % realm)
    return ast.literal_eval(text[1 : text.rindex(" string)")])


def check(condition, message):
    if not condition:
        raise SystemExit("node check failed: " + message)


def main():
    rpc, verify_file = sys.argv[1], sys.argv[2]
    views = {}
    for realm in ["pamm", "resolver", "stateoracle"]:
        views[realm] = render(rpc, realm)
        print("\n".join("   " + line for line in views[realm].strip().splitlines()))
        print()

    pamm = views["pamm"]
    check(re.search(r"^markets: 3$", pamm, re.M), "r/gauge/pamm does not hold three markets")
    # The collateral realm and the resolver must agree on every market: the same
    # ids, every market resolved, and the same outcome on both sides.
    collateral = dict(re.findall(r"^  id: ([0-9a-f]{64})\n  status: resolved (true|false)$", pamm, re.M))
    check(len(collateral) == 3, "not every market in r/gauge/pamm is resolved")

    resolver = views["resolver"]
    outcomes = dict(re.findall(r"^## ([0-9a-f]{64})\n(?:- .*\n)*?- outcome: (true|false)$", resolver, re.M))
    check(outcomes == collateral,
          "r/gauge/pamm and r/gauge/resolver disagree: %s against %s" % (collateral, outcomes))

    storage = resolver.split("## Storage markets")[1].split("## Average markets")[0]
    averages = resolver.split("## Average markets")[1].split("## Payout markets")[0]
    storage_ids = re.findall(r"^### ([0-9a-f]{64})$", storage, re.M)
    check(len(storage_ids) == 1 and "- value: " in storage, "the storage market is not settled")
    average_ids = re.findall(r"^### ([0-9a-f]{64})$", averages, re.M)
    check(len(average_ids) == 2, "the resolver does not hold two average markets")
    check(sorted(storage_ids + average_ids) == sorted(collateral), "the bound markets are not the three markets")
    check(sorted(outcomes[i] for i in average_ids) == ["false", "true"],
          "the two average markets did not settle on opposite sides")

    # Both average markets read the one average that the state oracle recorded.
    ranges = set(re.findall(r"^- blocks: (\d+) to (\d+)$", averages, re.M))
    prices = set(re.findall(r"^- average: (\d+)$", averages, re.M))
    oracle = views["stateoracle"]
    check(re.search(r"^averages: 1$", oracle, re.M), "the state oracle does not hold one average")
    recorded = oracle.split("## Averages")[1]
    check(ranges == set(re.findall(r"^- blocks: (\d+) to (\d+)$", recorded, re.M)),
          "the average markets and the recorded average cover different blocks")
    check(prices == set(re.findall(r"^- average: (\d+)$", recorded, re.M)),
          "the average markets did not settle on the recorded average")

    answer = qeval(rpc, open(verify_file, encoding="utf-8").read())
    print("   VerifyHex -> " + answer.strip().replace("\n", " "))
    check(answer.strip().endswith("(true bool)"), "VerifyHex did not verify the live slot")
    print("   node state checked: 3 resolved markets, opposite average outcomes, 1 recorded average")


if __name__ == "__main__":
    main()
