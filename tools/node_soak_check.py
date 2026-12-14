#!/usr/bin/env python3
"""Wall-clock soak of one vault position on a local gnodev node.

tools/node_rollback_check.sh checks the paid entry points on a real node, but
its transactions all land within a minute, so they cannot reach the vault's
1800 second price window or the six hour withdrawal cooldown. The realm tests
reach both by advancing simulated time. This runner waits for them on a real
node and the real clock instead: gnodev makes an empty block every second
without transactions, so chain time follows this machine's clock, and nothing
else moves it.

One market runs through these phases:

  setup     A paid MsgCall of router.BootstrapMarket seeds the pool and
            schedules the close three days ahead; the signer is the resolver
            and may close early. One paid router.MintAndVault deposits YES
            shares for the signer itself more than 12 hours before the
            scheduled close, so the deposit starts a six hour cooldown. It is
            the signer's only deposit, so the cooldown starts once. A paid
            router.FundBudget adds an incentive budget. The pool is younger
            than the 1800 second window, so the vault offers nothing: the
            quotes show no vault shares, and a paid router.Buy is filled by
            the AMM alone while the vault keeps its shares.

  maturity  From 1800 chain seconds after the bootstrap, so `resume` must
            start before then: the reads of the offer in the last five
            minutes before it must include at least one, and all show
            nothing. The first read after it shows the price that the
            setup's reserves give and all but one deposited share. A paid router.Buy for exactly 50,000
            shares is filled by the vault alone, at the quote, and the sale
            proceeds become the signer's. The resolver closes the market
            early through pamm and resolves it YES. Before anything freezes
            the budget, the views preview the whole budget as the signer's
            reward, with L computed from the block times. FinalizeMarket pays
            the treasury nothing and keeps the deposit recorded; a repeat
            pays nothing. A claim and a withdrawal are included and refused.

  before-cooldown-end
            Five minutes before the cooldown ends: the same two calls are
            refused again, and both land before it ends.

  payout    From the end of the cooldown, six hours after the deposit. The
            reads in the last five minutes before it must include at least
            one, and all show the cooldown counting down to it; the read
            after it shows none left. The withdrawal pays the shares
            that PreviewVaultWithdrawal shows, and the claim pays the
            collateral that PositionOf shows: the sale proceeds plus the
            budget. A repeated claim and withdrawal are refused, a repeated
            FinalizeMarket pays nothing, and the router ends with what it
            held before the bootstrap.

Each phase starts only when the chain time of the node's latest block has
reached its gate. While waiting, the runner records a heartbeat every ten
minutes and stops when the node exits or makes no blocks. A read near a gate
that does not reach the node is recorded as a read error and is not counted.

Every transaction is a real transaction of gnodev's documented default
deployer, a public test identity whose mnemonic gnodev itself prints. The
runner recovers it into a temporary key home that it deletes on exit, and
writes no key into the run directory. It talks only to its own node on
127.0.0.1. This one identity is the signer, the buyer, the liquidity
provider, the resolver and the router's treasury, and every recipient
argument names it or defaults to it. The balance checks cannot tell these
roles apart, and the run does not check that the router pays the right
recipient when they are different accounts.

The run directory holds:

  state.json      the phases, the market and every value a later phase needs
  receipts.jsonl  one JSON line per check, view, transaction, heartbeat,
                  gate and other event, each with this machine's wall time
                  when it was written. A view adds the chain time that its
                  query read: the time of the node's latest block when it
                  ran. A transaction adds the wall time it was sent, the
                  height that included it and that block's time. When
                  gnokey's output has no height or no hash, as when its
                  simulation fails, the runner cannot verify inclusion: the
                  line is tx-not-included instead, unverified rather than a
                  proof that no block holds it, with gnokey's output and no
                  height, hash or cost. A
                  heartbeat or a gate adds the latest height and its chain
                  time. A check holds its label and its expected and
                  actual values, but no height or chain time of its own.
                  Share reads carry no height or chain time, and ugnot
                  balance reads are not recorded on their own: they appear
                  only as the values of the checks that compare them.
  gnodev.log      the node's output
  src/            the copy of p/, r/ and gnowork.toml that the node loaded,
                  fingerprinted in state.json
  runner.lock     held by `start` and `resume`, so a second runner exits

Usage, with GNOROOT pointing at a gnolang/gno checkout and gnodev and gnokey
on PATH:

  python3 tools/node_soak_check.py start  --dir DIR [--port 46119]
  python3 tools/node_soak_check.py resume --dir DIR
  python3 tools/node_soak_check.py status --dir DIR
  python3 tools/node_soak_check.py stop   --dir DIR

`start` refuses a directory that holds a run and a port in use. A start
refused for its port leaves only the empty lock, so a retry can use the same
directory. It starts gnodev in its own session, so the node outlives the
runner, runs the setup and exits; a failed setup stops the node. `resume`
first reads every view the later phases use and simulates the claim and the
withdrawal without sending them, then runs the remaining phases, waiting for
each gate, and stops the node at the end. It exits 0 only when every phase
passed with its exact number of checks. A phase interrupted while it waits
can be resumed. Once it has reached its gate, or a read before the gate has
shown a mismatch, an interruption ends the run, so that a restart cannot drop
what the phase saw. A transaction that did not end as required also ends it.
Such a run leaves the node running for inspection. `status` shows the node,
the chain time, the phases and the gates. `stop` stops the node.
"""

import argparse
import base64
import calendar
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PORT = 46119
CHAIN_ID = "dev"
# gnodev's default deployer (gno.land integration.DefaultAccount): a public test
# identity that every gnodev chain premines. It is not a secret.
DEPLOYER = "g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5"
MNEMONIC = ("source bonus chronic canvas draft south burst lottery vacant surface solve popular "
            "case indicate oppose farm nothing bullet exhibit title speed wink action roast")
EMPTY_BLOCK_SECONDS = 1

FEE = 1_000_000
# Gas wanted by every transaction and simulation. gnokey's simulation of the
# payout's withdrawal script used 103,604,462 gas. A gnodev block allows
# 10,000,000,000 gas. At this limit FEE pays 5 ugnot per 1000 gas, above the
# chain's starting gas price of 1 ugnot per 1000 gas.
GAS_WANTED = 200_000_000
SEED = 1_000_000
DEPOSIT = 100_000
BUDGET = 90_000
EARLY_BUY = 50_000
CLOSE_AFTER = 3 * 86400
# The buy after the window takes this many shares from the vault.
VAULT_FILL = 50_000
F = 10**36

# Waiting: heartbeat receipts, the reads just before a gate, the longest pause
# between blocks, and when the last refused calls are sent before the
# cooldown ends and by when they must land.
HEARTBEAT = 600
WATCH = 300
STALL = 120
PRE_GATE = 300
PRE_GATE_LATEST = 60

# Router and pool rules the run waits for (r/gauge/router, p/gauge/amm).
WINDOW = 1800
COOLDOWN = 6 * 3600
LATE_DEPOSIT_WINDOW = 12 * 3600
BPS = 10_000
MIN_SPREAD_BPS = 100
MAX_SPREAD_BPS = 500


def now_iso(t=None):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() if t is None else t))


def unix_of(rfc3339):
    """Whole Unix seconds of an RFC 3339 time, what time.Now().Unix() reads."""
    return calendar.timegm(time.strptime(rfc3339[:19], "%Y-%m-%dT%H:%M:%S"))


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def tree_digest(base):
    """sha256 over the sorted relative paths and contents of every file."""
    h = hashlib.sha256()
    for path in sorted(p for p in Path(base).rglob("*") if p.is_file()):
        h.update(str(path.relative_to(base)).encode() + b"\0" + sha256_file(path).encode() + b"\n")
    return h.hexdigest()


def parse_value(line):
    """Decode one printed Gno value: a uint256 as a decimal, else its text."""
    line = line.strip()
    limbs = re.findall(r"\((\d+) uint64\)", line)
    if "uint256" in line and len(limbs) == 4:
        return str(sum(int(v) << (64 * i) for i, v in enumerate(limbs)))
    m = re.match(r'^\("?(.*?)"? \S+\)$', line)
    if not m:
        raise ValueError("cannot read value: " + line[:200])
    return m.group(1)


def parse_events(line):
    """The typed events in gnokey's EVENTS line, or None when the line is
    missing or is not a JSON list of objects."""
    try:
        events = json.loads(line or "")
    except ValueError:
        return None
    if not isinstance(events, list) or not all(isinstance(e, dict) for e in events):
        return None
    return [e for e in events if e.get("type")]


def offer_price(yes_reserve, no_reserve):
    """The YES probability in basis points rounded up of a pool state, and the
    vault's YES offer when that state is the window's high: plus half the
    spread, capped at par (router.vaultOffer, router.buyPrice)."""
    high = -(-no_reserve * BPS // (no_reserve + yes_reserve))
    spread = MIN_SPREAD_BPS + abs(high - 5000) * (MAX_SPREAD_BPS - MIN_SPREAD_BPS) // 5000
    spread = max(MIN_SPREAD_BPS, min(MAX_SPREAD_BPS, spread))
    return high, min(high + spread // 2, BPS)


def addr_of(pkg_path):
    """The address the chain derives for a package path (chain.PackageAddress)."""
    charset = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

    def polymod(values):
        gen = [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
        chk = 1
        for v in values:
            top = chk >> 25
            chk = (chk & 0x1FFFFFF) << 5 ^ v
            for i in range(5):
                chk ^= gen[i] if (top >> i) & 1 else 0
        return chk

    data, acc, bits = [], 0, 0
    for byte in hashlib.sha256(("pkgPath:" + pkg_path).encode()).digest()[:20]:
        acc, bits = acc << 8 | byte, bits + 8
        while bits >= 5:
            bits -= 5
            data.append(acc >> bits & 31)
    if bits:
        data.append(acc << (5 - bits) & 31)
    hrp = "g"
    mod = polymod([ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp] + data + [0] * 6) ^ 1
    return hrp + "1" + "".join(charset[d] for d in data + [mod >> 5 * (5 - i) & 31 for i in range(6)])


ROUTER = addr_of("gno.land/r/gauge/router")
PAMM = addr_of("gno.land/r/gauge/pamm")
# The code this process runs, read once: the file may change while a run waits.
RUNNER_SHA256 = sha256_file(__file__)


class Stop(Exception):
    """A transaction that did not end as required, or a node that is gone."""


class Soak:
    def __init__(self, run_dir):
        self.dir = Path(run_dir).expanduser().resolve()
        self.state_path = self.dir / "state.json"
        self.receipts_path = self.dir / "receipts.jsonl"
        self.state = json.loads(self.state_path.read_text()) if self.state_path.exists() else {}
        self.keys = None
        self.phase = None
        self.checks = 0
        self.failures = 0

    # -- records ---------------------------------------------------------

    def save(self):
        tmp = self.state_path.with_suffix(".tmp")
        with open(tmp, "w") as f:
            json.dump(self.state, f, indent=2, sort_keys=True)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.state_path)

    def record(self, kind, **fields):
        entry = {"wall": now_iso(), "wall_unix": round(time.time(), 3), "phase": self.phase, "kind": kind}
        entry.update(fields)
        with open(self.receipts_path, "a") as f:
            f.write(json.dumps(entry, sort_keys=True) + "\n")
            f.flush()
            os.fsync(f.fileno())

    def say(self, text):
        # A closed terminal must not end a run; the receipts keep the record.
        try:
            print(text, flush=True)
        except OSError:
            pass

    def check(self, label, expected, got):
        """Compare two values as text. A missing value never matches."""
        self.checks += 1
        ok = expected is not None and got is not None and str(expected) != "" and str(expected) == str(got)
        if ok:
            self.say("   %s: %s (expected %s) ok" % (label, got, expected))
        else:
            self.failures += 1
            self.say("   MISMATCH %s: got %s, expected %s" % (label, got, expected))
        self.record("check", label=label, expected=str(expected), got=str(got), ok=ok)
        return ok

    def mark(self, status):
        self.state["phases"][self.phase]["status"] = status
        self.save()

    # -- node queries ----------------------------------------------------

    def get(self, path, timeout=30):
        with urllib.request.urlopen("http://127.0.0.1:%d%s" % (self.state["port"], path), timeout=timeout) as resp:
            return json.load(resp)

    def status(self):
        """The latest height and its block time, which every query reads."""
        info = self.get("/status")["result"]["sync_info"]
        return int(info["latest_block_height"]), unix_of(info["latest_block_time"])

    def block_time(self, height):
        header = self.get("/block?height=%d" % height)["result"]["block"]["header"]
        return unix_of(header["time"]), header["time"]

    def abci(self, path, data=""):
        query = "/abci_query?path=%s&data=%s" % (
            urllib.parse.quote('"%s"' % path), urllib.parse.quote(base64.b64encode(data.encode()).decode()))
        body = self.get(query, timeout=60)["result"]["response"]["ResponseBase"]
        if body.get("Error") or not body.get("Data"):
            raise Stop("query %s %s failed: %s" % (path, data[:160], json.dumps(body)[:400]))
        return base64.b64decode(body["Data"]).decode(errors="replace")

    def qeval(self, expr):
        return [parse_value(line) for line in self.abci("vm/qeval", expr).splitlines() if line.startswith("(")]

    def view(self, label, pkg, call, kinds):
        """Evaluate CALL in gno.land/r/gauge/PKG together with the package's
        nowUnix(), and record it. kinds has one letter per result: u for a
        *uint256.Uint, i for int64, b for bool, s for string, a for address.
        Returns the chain time the query read and the results joined by
        spaces."""
        names = ["v%d" % i for i in range(len(kinds))]
        types = {"u": "string", "i": "int64", "b": "bool", "s": "string", "a": "address"}
        results = [n + ".String()" if k == "u" else n for n, k in zip(names, kinds)]
        values = self.qeval("gno.land/r/gauge/%s.func() (int64, %s) { %s := %s; return nowUnix(), %s }()" % (
            pkg, ", ".join(types[k] for k in kinds), ", ".join(names), call, ", ".join(results)))
        t, text = int(values[0]), " ".join(values[1:])
        self.record("view", label=label, call="%s.%s" % (pkg, call), chain_time=t, values=text)
        return t, text

    def balance(self, addr):
        m = re.search(r"(\d+)ugnot", self.abci("bank/balances/" + addr))
        return int(m.group(1)) if m else 0

    def shares(self, addr, share_id):
        value = self.qeval('gno.land/r/gauge/shares.BalanceOf(address("%s"), "%s").String()' % (addr, share_id))[0]
        self.record("view", label="shares", call="shares.BalanceOf(%s, %s)" % (addr, share_id), values=value)
        return int(value)

    # -- transactions ----------------------------------------------------

    def tx(self, label, want, args, send=0):
        """Broadcast one transaction of the signer. want is "ok" or a text that
        the failure must contain. A failing transaction skips simulation, so it
        is included in a block and pays its fee. Without a height and a hash in
        gnokey's output, as when its simulation fails, the runner cannot verify
        inclusion: the attempt fails and is recorded as tx-not-included with
        that output, and the gas, storage and events it shows are not read as
        the chain's. A truncated output may hide a block, so the record means
        unverified, not proof that no block holds the transaction."""
        if self.state["phases"][self.phase]["status"] != "sending":
            self.mark("sending")
        kind, rest = args[0], args[1:]
        if send:
            rest = rest + ["-send", "%dugnot" % send]
        flags = ["-home", self.keys, "-remote", "127.0.0.1:%d" % self.state["port"], "-chainid", CHAIN_ID,
                 "-gas-fee", "%dugnot" % FEE, "-gas-wanted", str(GAS_WANTED), "-broadcast", "-insecure-password-stdin"]
        if want != "ok":
            flags += ["-simulate", "skip"]
        if kind == "run":
            cmd = ["gnokey", "maketx", "run"] + flags + ["deployer"] + rest
        else:
            cmd = ["gnokey", "maketx", kind] + rest + flags + ["deployer"]
        sent = time.time()
        proc = subprocess.run(cmd, input="\n", capture_output=True, text=True, timeout=180)
        out = proc.stdout + proc.stderr
        lines = out.splitlines()
        succeeded = "OK!" in [line.strip() for line in lines]
        command = " ".join("<temporary key home>" if a == self.keys else a for a in cmd)

        def field(pattern):
            # Line by line: gnokey leaves TX HASH empty when it reports no block, and the
            # next line, stderr's "Enter password.", is not its value.
            for line in lines:
                m = re.match(pattern, line)
                if m:
                    return m.group(1)
            return None

        height = int(field(r"^HEIGHT:\s*(\d+)") or 0)
        tx_hash = field(r"^TX HASH:\s*(\S+)")
        if not height or not tx_hash:
            self.record("tx-not-included", label=label, want=want, sent_unix=round(sent, 3), command=command, output=out)
            self.checks += 1
            self.failures += 1
            self.say("   MISMATCH %s: cannot verify inclusion (height %d, %s)" % (
                label, height, "hash " + tx_hash if tx_hash else "no hash"))
            self.say("\n".join("     " + line for line in lines[:40] if not line.startswith("    ")))
            raise Stop(label)
        # gnokey prints the events of every included transaction; a line that does not parse
        # fails the transaction instead of reading as no events.
        events_line = field(r"^EVENTS:\s*(.*)$")
        events = parse_events(events_line)
        results = []
        if succeeded:
            for line in lines:
                if line.strip() == "OK!":
                    break
                if line.startswith("("):
                    results.append(parse_value(line))
                elif kind == "run" and line.strip() and line.strip() != "Enter password.":
                    results.append(line.strip())
        receipt = {
            "label": label, "want": want, "succeeded": succeeded, "height": height,
            "hash": tx_hash, "gas_used": int(field(r"^GAS USED:\s*(\d+)") or 0),
            "storage_fee": int(field(r"^STORAGE FEE:\s*(\d+)ugnot") or 0),
            "storage_refund": int(field(r"^STORAGE REFUND:\s*(\d+)ugnot") or 0),
            "results": results, "error": field(r"^Data: (.*)$"), "sent_unix": round(sent, 3),
            "events": events, "command": command,
        }
        receipt["cost"] = FEE + receipt["storage_fee"] - receipt["storage_refund"]
        if events is None:
            receipt["events_line"] = events_line
        receipt["block_time"], receipt["block_time_rfc3339"] = self.block_time(height)
        self.record("tx", **receipt)
        self.checks += 1
        if events is not None and want == "ok" and succeeded:
            self.say("   %s: included at height %d, chain time %d, succeeded" % (label, height, receipt["block_time"]))
            return receipt
        if events is not None and want != "ok" and not succeeded and want in out:
            self.say("   %s: included at height %d, chain time %d, failed with \"%s\"" % (
                label, height, receipt["block_time"], want))
            return receipt
        self.failures += 1
        self.say("   MISMATCH %s: expected %s" % (label, "a JSON list of events" if events is None else
                                                  "success" if want == "ok" else "an included failure: " + want))
        self.say("\n".join("     " + line for line in lines[:40] if not line.startswith("    ")))
        raise Stop(label)

    def simulate(self, args):
        """Simulate a transaction of the signer without broadcasting it, and
        return gnokey's output."""
        flags = ["-home", self.keys, "-remote", "127.0.0.1:%d" % self.state["port"], "-chainid", CHAIN_ID,
                 "-gas-fee", "%dugnot" % FEE, "-gas-wanted", str(GAS_WANTED), "-broadcast", "-insecure-password-stdin",
                 "-simulate", "only"]
        if args[0] == "run":
            cmd = ["gnokey", "maketx", "run"] + flags + ["deployer"] + args[1:]
        else:
            cmd = ["gnokey", "maketx"] + args + flags + ["deployer"]
        proc = subprocess.run(cmd, input="\n", capture_output=True, text=True, timeout=180)
        out = proc.stdout + proc.stderr
        self.record("simulation", command=" ".join("<temporary key home>" if a == self.keys else a for a in cmd),
                    output=out[-2000:])
        return out

    def call(self, label, pkg, fn, fargs, send=0, want="ok"):
        args = ["call", "-pkgpath", "gno.land/r/gauge/" + pkg, "-func", fn]
        for a in fargs:
            args += ["-args", str(a)]
        return self.tx(label, want, args, send=send)

    @staticmethod
    def events(receipt, kind, pkg="gno.land/r/gauge/router"):
        return [e for e in receipt["events"] if e.get("type") == kind and e.get("pkg_path") == pkg]

    # -- node ------------------------------------------------------------

    def node_alive(self):
        node = self.state.get("node", {})
        if not node.get("pid"):
            return False
        try:
            os.kill(node["pid"], 0)
        except OSError:
            return False
        lstart = subprocess.run(["ps", "-o", "lstart=", "-p", str(node["pid"])], capture_output=True, text=True)
        return lstart.stdout.strip() == node["lstart"]

    def node_rss_kb(self):
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(self.state["node"]["pid"])],
                             capture_output=True, text=True).stdout.strip()
        return int(out) if out.isdigit() else None

    def require_node(self):
        if not self.node_alive():
            raise Stop("the run's node (pid %s) is not running, and its in-memory chain is gone"
                       % self.state.get("node", {}).get("pid"))
        first = self.get("/block?height=1")["result"]["block_meta"]["block_id"]["hash"]
        if first != self.state["node"]["block1_hash"]:
            raise Stop("the node on port %d is not the run's chain" % self.state["port"])

    def start_node(self, port):
        probe = socket.socket()
        in_use = probe.connect_ex(("127.0.0.1", port)) == 0
        probe.close()
        if in_use:
            raise SystemExit("port %d is already in use" % port)
        src = self.dir / "src"
        src.mkdir(parents=True)
        for name in ["p", "r"]:
            shutil.copytree(ROOT / name, src / name)
        shutil.copy2(ROOT / "gnowork.toml", src / "gnowork.toml")
        gnoroot = os.environ["GNOROOT"]

        def git(*a, cwd=ROOT):
            return subprocess.run(["git", "-C", str(cwd)] + list(a), capture_output=True, text=True).stdout.strip()

        self.state["source"] = {
            "repo": str(ROOT), "head": git("rev-parse", "HEAD"),
            "uncommitted": git("status", "--porcelain", "--", "p", "r", "gnowork.toml"),
            "tree_sha256": tree_digest(src),
            "gnoroot": gnoroot, "gnoroot_head": git("rev-parse", "HEAD", cwd=gnoroot),
            "gnoroot_uncommitted": bool(git("status", "--porcelain", cwd=gnoroot)),
            "gnodev": shutil.which("gnodev"), "gnodev_sha256": sha256_file(shutil.which("gnodev")),
            "gnokey": shutil.which("gnokey"), "gnokey_sha256": sha256_file(shutil.which("gnokey")),
        }
        home = self.dir / "gnodev-home"
        home.mkdir()
        cmd = ["gnodev", "local", "--no-web", "--no-watch", "-unsafe-api=false",
               "-empty-blocks", "-empty-blocks-interval", str(EMPTY_BLOCK_SECONDS),
               "-home", str(home), "-node-rpc-listener", "127.0.0.1:%d" % port, "."]
        log = open(self.dir / "gnodev.log", "ab")
        proc = subprocess.Popen(cmd, cwd=src, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                start_new_session=True)
        lstart = subprocess.run(["ps", "-o", "lstart=", "-p", str(proc.pid)], capture_output=True, text=True)
        self.state["port"] = port
        self.state["node"] = {"pid": proc.pid, "lstart": lstart.stdout.strip(), "command": " ".join(cmd),
                              "cwd": str(src), "log": str(self.dir / "gnodev.log"), "started": now_iso()}
        self.save()
        for _ in range(120):
            if proc.poll() is not None:
                raise Stop("gnodev exited; see %s" % (self.dir / "gnodev.log"))
            try:
                if self.status()[0] >= 1:
                    break
            except OSError:
                pass
            time.sleep(1)
        else:
            raise Stop("gnodev did not answer on port %d" % port)
        meta = self.get("/block?height=1")["result"]["block_meta"]
        self.state["node"]["block1_hash"] = meta["block_id"]["hash"]
        self.state["node"]["block1_time"] = meta["header"]["time"]
        self.save()
        self.record("node", event="started", pid=proc.pid, command=" ".join(cmd),
                    block1_hash=meta["block_id"]["hash"], rss_kb=self.node_rss_kb())

    def stop_node(self, why):
        if not self.node_alive():
            return
        pid = self.state["node"]["pid"]
        os.killpg(pid, signal.SIGTERM)
        for _ in range(50):
            if not self.node_alive():
                break
            time.sleep(0.2)
        else:
            os.killpg(pid, signal.SIGKILL)
        self.record("node", event="stopped", pid=pid, why=why)
        self.say("== node %d stopped: %s" % (pid, why))

    def lock(self):
        """Hold the run's lock while this process may send transactions, so
        two runners never act on one run."""
        self.lock_file = open(self.dir / "runner.lock", "w")
        try:
            fcntl.flock(self.lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise SystemExit("another runner holds %s" % (self.dir / "runner.lock"))

    def recover_key(self):
        self.keys = tempfile.mkdtemp(prefix="gaze-soak-keys-")
        subprocess.run(["gnokey", "add", "--recover", "--insecure-password-stdin", "-home", self.keys, "deployer"],
                       input=MNEMONIC + "\n\n\n", capture_output=True, text=True, check=True)

    def drop_key(self):
        if self.keys:
            shutil.rmtree(self.keys, ignore_errors=True)
            self.keys = None

    # -- views of the run's market ---------------------------------------

    @property
    def market(self):
        return self.state["market"]

    def vault(self, label):
        return self.view(label, "router", 'VaultState("%s")' % self.market["id"], "uuu")[1]

    def position(self, label, addr=DEPLOYER):
        return self.view(label, "router", 'PositionOf("%s", address("%s"))' % (self.market["id"], addr), "uuu")[1]

    def reward(self, label, addr=DEPLOYER):
        return self.view(label, "router", 'RewardOf("%s", address("%s"))' % (self.market["id"], addr), "uu")[1]

    def incentives(self, label):
        return self.view(label, "router", 'IncentiveState("%s")' % self.market["id"], "biuuu")[1]

    def check_cooldown(self, label):
        """Check that the signer's cooldown ends six hours after its one
        deposit, at the chain time of the query."""
        t, left = self.view(label, "router", 'WithdrawCooldownRemaining("%s", address("%s"))'
                            % (self.market["id"], DEPLOYER), "i")
        self.check("%s: cooldown left at chain time %d" % (label, t), max(self.market["cooldown_end"] - t, 0), left)

    def offer(self, label):
        """The vault's YES offer (router.GetLiquidityBreakdown): its price in
        basis points and the shares it offers, with the chain time read."""
        t, text = self.view(label, "router", 'func() (int64, string) { b := GetLiquidityBreakdown("%s", true); '
                            'return b.EffectiveBps, b.VaultDepth.String() }()' % self.market["id"], "is")
        return t, text

    def quote(self, label, collateral):
        """router.QuoteBootstrapBuy of YES for the collateral, and
        router.QuoteBuy, with the chain time read."""
        m = self.market["id"]
        t, text = self.view(label, "router", (
            'func() (string, string, string, string, string, string, string, string, string) {{ '
            'q := QuoteBootstrapBuy("{m}", true, zero().SetUint64({c})); '
            's, v := QuoteBuy("{m}", true, zero().SetUint64({c})); '
            'return q.Shares.String(), q.VaultShares.String(), q.VaultUsed.String(), q.AmmShares.String(), '
            'q.MintShares.String(), q.Remaining.String(), q.Source, s.String(), v.String() }}()'
        ).format(m=m, c=collateral), "sssssssss")
        keys = ["shares", "vault_shares", "vault_used", "amm_shares", "mint_shares", "remaining", "source",
                "quote_buy_shares", "quote_buy_vault"]
        out = dict(zip(keys, text.split(" ")))
        out["chain_time"] = t
        return out

    def reserves(self, label):
        t, text = self.view(label, "router", 'func() (string, string) {{ s := GetMarketSummary("{m}"); '
                            'return s.ReserveYes.String(), s.ReserveNo.String() }}()'.format(m=self.market["id"]), "ss")
        yes, no = map(int, text.split())
        return t, yes, no


# -- phases -------------------------------------------------------------------


def phase_setup(s):
    """The bootstrap, the one self deposit, the budget, and the checks before
    the window is ready."""
    _, t0 = s.status()
    close_at = t0 + CLOSE_AFTER
    s.say("== setup: chain time %d, scheduled close %d" % (t0, close_at))
    s.check("router treasury is the signer", DEPLOYER, s.view("treasury", "router", "Treasury()", "a")[1])

    router0, pamm0, signer0 = s.balance(ROUTER), s.balance(PAMM), s.balance(DEPLOYER)
    r = s.call("paid BootstrapMarket", "router", "BootstrapMarket",
               ["Wall-clock soak", DEPLOYER, close_at, "true", 30, SEED, DEPLOYER], send=SEED)
    s.state["market"] = {"id": r["results"][0], "no_id": r["results"][1], "close_scheduled": close_at,
                         "t_boot": r["block_time"], "router_before": router0, "pamm_before": pamm0}
    s.save()
    m = s.market
    s.say("   market %s, bootstrapped at chain time %d" % (m["id"], m["t_boot"]))
    s.check("pamm ugnot after the bootstrap", pamm0 + SEED, s.balance(PAMM))
    s.check("signer ugnot after the bootstrap", signer0 - SEED - r["cost"], s.balance(DEPLOYER))
    s.check("trading open and the scheduled close", "true %d" % close_at,
            s.view("market", "pamm", 'func() (bool, int64) {{ return TradingOpen("{m}"), GetMarket("{m}").Close }}()'
                   .format(m=m["id"]), "bi")[1])
    s.check("pool reserves of YES and NO", "%d %d" % (SEED, SEED), "%d %d" % s.reserves("reserves after the bootstrap")[1:])

    pamm1, signer1 = s.balance(PAMM), s.balance(DEPLOYER)
    r = s.call("paid MintAndVault depositing YES for the signer", "router", "MintAndVault",
               [m["id"], DEPOSIT, "false", DEPLOYER], send=DEPOSIT)
    m["t_deposit"] = r["block_time"]
    m["cooldown_end"] = r["block_time"] + COOLDOWN
    s.save()
    s.say("   deposit at chain time %d: the cooldown ends at chain time %d (%s)" % (
        m["t_deposit"], m["cooldown_end"], now_iso(m["cooldown_end"])))
    s.check("MintAndVault result", "%d %d" % (DEPOSIT, DEPOSIT), " ".join(r["results"]))
    s.check("VaultDeposit events for the signer", 1, len([e for e in s.events(r, "VaultDeposit")
                                                         if {"key": "user", "value": DEPLOYER} in e["attrs"]]))
    s.check("the deposit lands more than 12 hours before the scheduled close", "true",
            str(close_at - m["t_deposit"] > LATE_DEPOSIT_WINDOW).lower())
    s.check("vault YES, NO and budget", "%d 0 0" % DEPOSIT, s.vault("vault after the deposit"))
    s.check("signer's position", "%d 0 0" % DEPOSIT, s.position("position after the deposit"))
    s.check("router YES shares", DEPOSIT, s.shares(ROUTER, m["id"]))
    s.check("signer keeps the NO shares", DEPOSIT, s.shares(DEPLOYER, m["no_id"]))
    s.check("pamm ugnot after the deposit", pamm1 + DEPOSIT, s.balance(PAMM))
    s.check("signer ugnot after the deposit", signer1 - DEPOSIT - r["cost"], s.balance(DEPLOYER))
    s.check_cooldown("after the deposit")

    router1 = s.balance(ROUTER)
    r = s.call("paid FundBudget", "router", "FundBudget", [m["id"], BUDGET], send=BUDGET)
    m["t_budget"] = r["block_time"]
    s.save()
    s.check("router ugnot after FundBudget", router1 + BUDGET, s.balance(ROUTER))
    s.check("vault YES, NO and budget", "%d 0 %d" % (DEPOSIT, BUDGET), s.vault("vault after FundBudget"))
    s.check("incentive state while trading", "false 0 0 0 %d" % BUDGET, s.incentives("incentives while trading"))
    s.check("signer's reward while trading", "0 0", s.reward("reward while trading"))

    t, offer = s.offer("vault offer before the window")
    s.check("vault offer price and shares %d s after the bootstrap" % (t - m["t_boot"]), "0 0", offer)
    q = s.quote("quote before the window", EARLY_BUY)
    s.check("quote before the window: vault shares, mint shares, remaining, source", "0 0 0 amm",
            " ".join(q[k] for k in ["vault_shares", "mint_shares", "remaining", "source"]))
    s.check("QuoteBuy agrees", "%s 0" % q["shares"], "%s %s" % (q["quote_buy_shares"], q["quote_buy_vault"]))

    router2, pamm2, signer2 = s.balance(ROUTER), s.balance(PAMM), s.balance(DEPLOYER)
    yes_before = s.shares(DEPLOYER, m["id"])
    r = s.call("paid Buy of YES before the window is ready", "router", "Buy",
               [m["id"], "true", EARLY_BUY, q["shares"], DEPLOYER], send=EARLY_BUY)
    m["t_early_buy"] = r["block_time"]
    s.save()
    s.check("Buy output and source", "%s amm" % q["shares"], " ".join(r["results"]))
    s.check("the Buy lands before the window is ready", "true", str(m["t_early_buy"] < m["t_boot"] + WINDOW).lower())
    s.check("vault YES, NO and budget after the Buy", "%d 0 %d" % (DEPOSIT, BUDGET), s.vault("vault after the early Buy"))
    s.check("router YES shares after the Buy", DEPOSIT, s.shares(ROUTER, m["id"]))
    s.check("router ugnot after the Buy", router2, s.balance(ROUTER))
    s.check("pamm ugnot after the Buy", pamm2 + EARLY_BUY, s.balance(PAMM))
    s.check("signer YES shares after the Buy", yes_before + int(q["shares"]), s.shares(DEPLOYER, m["id"]))
    s.check("signer ugnot after the Buy", signer2 - EARLY_BUY - r["cost"], s.balance(DEPLOYER))

    _, yes_r, no_r = s.reserves("reserves after the early Buy")
    high, price = offer_price(yes_r, no_r)
    m.update({"reserves_after_early_buy": [yes_r, no_r], "expected_high_bps": high, "expected_offer_bps": price,
              "window_ready_at": m["t_boot"] + WINDOW})
    s.save()
    s.say("   reserves YES %d, NO %d: YES high %d bps, expected offer %d bps from chain time %d" % (
        yes_r, no_r, high, price, m["window_ready_at"]))
    s.check("the least reserve covers an offer of all but one deposited share", "true",
            str(min(yes_r, no_r) >= DEPOSIT - 1).lower())
    t, offer = s.offer("vault offer after the early Buy")
    s.check("vault offer price and shares %d s after the bootstrap" % (t - m["t_boot"]), "0 0", offer)
    s.check_cooldown("at the end of the setup")


def withdraw_script(s):
    """The MsgRun file that withdraws the signer's YES deposit. The amount is a
    *uint256.Uint, which a MsgCall cannot pass. The ephemeral realm of a
    MsgRun has the signer's address, so the router sees the signer as its
    caller."""
    path = s.dir / "scripts" / "withdraw" / "withdraw.gno"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("""package main

import (
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/router"
)

func main(cur realm) {
	shares, collateral := router.WithdrawFromVault(cross(cur), "%s", true, uint256.NewUint(%d), address(""))
	println(shares.String(), collateral.String())
}
""" % (s.market["id"], DEPOSIT - VAULT_FILL))
    return str(path)


def wait_until(s, gate, what, watch=None):
    """Wait until the chain time of the node's latest block reaches gate. In the
    last WATCH seconds before it, call watch() on every poll. Record a
    heartbeat every HEARTBEAT seconds. Stop when the node exits, makes no
    block for STALL seconds while this machine is awake, or is still before
    the gate 15 minutes after this machine's clock passed it. At the gate,
    mark the phase checking before returning: the reads it made and the
    checks that follow exist only in this process, so `resume` must not run
    the phase again. A watch() read that does not reach the node is
    recorded and counts as no read; any other error in watch() marks the
    phase checking and ends the wait."""
    s.say("== waiting for chain time %d (%s): %s" % (gate, now_iso(gate), what))
    last_height, last_change, last_wall, last_beat, late_since = None, time.time(), time.time(), 0.0, None
    errors = failed_reads = 0
    while True:
        if not s.node_alive():
            raise Stop("the node exited while waiting for %s" % what)
        try:
            height, t = s.status()
            errors = 0
        except OSError as e:
            errors += 1
            if errors > 12:
                raise Stop("the node did not answer for a minute: %s" % e)
            time.sleep(5)
            continue
        wall = time.time()
        if wall - last_wall > 60:
            # This machine slept: no block was due, and blocks resume with its clock.
            last_change = wall
        last_wall = wall
        if height != last_height:
            last_height, last_change = height, wall
        elif wall - last_change > STALL:
            raise Stop("the node made no block for %d s at height %d" % (wall - last_change, height))
        if wall - last_beat >= HEARTBEAT:
            last_beat = wall
            rss = s.node_rss_kb()
            s.record("heartbeat", height=height, chain_time=t, lag=round(wall - t, 3), rss_kb=rss, gate=gate)
            s.say("   %s height %d, chain time %d, %d s before the gate, node rss %s KB" % (
                now_iso(wall), height, t, gate - t, rss))
        if watch and t >= gate - WATCH:
            try:
                watch()
            except OSError as e:
                failed_reads += 1
                s.record("read-error", gate=gate, height=height, chain_time=t, error="%s: %s" % (type(e).__name__, e))
                s.say("   a read near the gate failed at chain time %d: %s" % (t, e))
            except Exception:
                s.mark("checking")
                raise
        if t >= gate:
            s.mark("checking")
            s.record("gate", gate=gate, what=what, height=height, chain_time=t, failed_reads=failed_reads)
            return t
        if wall > gate + 900:
            if late_since is not None and wall - late_since > 60:
                raise Stop("chain time %d is before the gate %d although this machine's clock passed it at %s"
                           % (t, gate, now_iso(gate)))
            late_since = late_since or wall
        time.sleep(5 if t >= gate - WATCH else min(30, max(1, gate - WATCH - t)))


def refusals(s, when):
    """A claim and a withdrawal before the cooldown ends: both are included,
    fail, and change nothing but the signer's two flat fees."""
    m = s.market
    router0, signer0 = s.balance(ROUTER), s.balance(DEPLOYER)
    claim = s.call("ClaimProceeds " + when, "router", "ClaimProceeds", [m["id"], DEPLOYER],
                   want="WITHDRAWAL_TOO_SOON")
    withdraw = s.tx("WithdrawFromVault " + when, "WITHDRAWAL_TOO_SOON", ["run", withdraw_script(s)])
    s.check("router ugnot after the refused calls", router0, s.balance(ROUTER))
    s.check("router YES shares after the refused calls", DEPOSIT - VAULT_FILL, s.shares(ROUTER, m["id"]))
    s.check("signer ugnot after the refused calls: two flat fees", signer0 - 2 * FEE, s.balance(DEPLOYER))
    s.check("signer's position after the refused calls", "%d 0 %d" % (DEPOSIT - VAULT_FILL, m["claim_total"]),
            s.position("position after the refused calls"))
    s.check_cooldown("after the refused calls " + when)
    return claim, withdraw


def phase_maturity(s):
    """The offer once the window is ready, a buy that the vault fills, the
    early close by the resolver, resolution, finalization with the deposit
    still recorded, and refused calls before the cooldown ends."""
    m = s.market
    gate = m["window_ready_at"]
    early = []

    def watch():
        t, offer = s.offer("vault offer near the window")
        if t < gate:
            early.append(offer)
            if offer != "0 0":
                # A resumed phase would not see this read, so it must not resume.
                s.mark("checking")

    wait_until(s, gate, "the pool's 1800 second window", watch)
    s.check("the vault offers nothing in %d reads, at least one, within %d s before chain time %d"
            % (len(early), WATCH, gate), "true", str(bool(early) and all(o == "0 0" for o in early)).lower())
    t, offer = s.offer("vault offer once the window is ready")
    s.check("vault offer price and shares at chain time %d, %d s after the bootstrap" % (t, t - m["t_boot"]),
            "%d %d" % (m["expected_offer_bps"], DEPOSIT - 1), offer)
    # The fill uses the offer the node shows, so that a mismatch above is reported and the run
    # still reaches the payout. An offer that has not appeared yet is read again for a while.
    deadline = time.time() + 300
    while offer.split()[0] == "0" and time.time() < deadline:
        time.sleep(5)
        t, offer = s.offer("vault offer read again after the window")
    price = int(offer.split()[0])
    if price == 0:
        raise Stop("the vault offers nothing 300 s after its window is ready")
    # VAULT_FILL is a multiple of BPS, so this collateral buys exactly VAULT_FILL shares at the
    # offer and its invoice is exactly the collateral: nothing is left for the AMM or the mint.
    cost = VAULT_FILL * price // BPS
    m["offer_bps"] = price
    q = s.quote("quote of the vault fill", cost)
    s.check("quote: shares, vault shares, vault collateral, AMM, mint, remaining, source",
            "%d %d %d 0 0 0 otc" % (VAULT_FILL, VAULT_FILL, cost),
            " ".join(q[k] for k in ["shares", "vault_shares", "vault_used", "amm_shares", "mint_shares",
                                    "remaining", "source"]))
    s.check("QuoteBuy agrees", "%d %d" % (VAULT_FILL, VAULT_FILL),
            "%s %s" % (q["quote_buy_shares"], q["quote_buy_vault"]))

    router0, pamm0, signer0 = s.balance(ROUTER), s.balance(PAMM), s.balance(DEPLOYER)
    yes0 = s.shares(DEPLOYER, m["id"])
    r = s.call("paid Buy of YES filled by the vault", "router", "Buy",
               [m["id"], "true", cost, VAULT_FILL, DEPLOYER], send=cost)
    m["t_fill"], m["fill_cost"] = r["block_time"], cost
    m["claim_total"] = cost + BUDGET
    s.save()
    s.check("Buy output and source", "%d otc" % VAULT_FILL, " ".join(r["results"]))
    s.check("the fill lands once the window is ready", "true", str(m["t_fill"] >= gate).lower())
    s.check("vault YES, NO and budget after the fill", "%d 0 %d" % (DEPOSIT - VAULT_FILL, BUDGET),
            s.vault("vault after the fill"))
    s.check("router YES shares after the fill", DEPOSIT - VAULT_FILL, s.shares(ROUTER, m["id"]))
    s.check("signer YES shares after the fill", yes0 + VAULT_FILL, s.shares(DEPLOYER, m["id"]))
    s.check("router ugnot after the fill", router0 + cost, s.balance(ROUTER))
    s.check("pamm ugnot after the fill", pamm0, s.balance(PAMM))
    s.check("signer ugnot after the fill", signer0 - cost - r["cost"], s.balance(DEPLOYER))
    s.check("signer's position: shares left and sale proceeds", "%d 0 %d" % (DEPOSIT - VAULT_FILL, cost),
            s.position("position after the fill"))
    t, offer = s.offer("vault offer after the fill")
    s.check("vault offer after the fill", "%d %d" % (price, DEPOSIT - VAULT_FILL - 1), offer)
    s.check_cooldown("after the fill")

    r = s.call("pamm.CloseMarket by the resolver", "pamm", "CloseMarket", [m["id"]])
    m["t_close"] = r["block_time"]
    # The side held DEPOSIT shares from the deposit to the fill and the rest from the fill to the
    # close. DEPOSIT divides 10^36, so P after the fill is exact and the signer's score is L.
    l_yes = DEPOSIT * F * (m["t_fill"] - m["t_deposit"]) + (DEPOSIT - VAULT_FILL) * F * (m["t_close"] - m["t_fill"])
    m["l_yes"] = str(l_yes)
    s.save()
    s.say("   deposit %d, fill %d, close %d: L of the YES side %d" % (m["t_deposit"], m["t_fill"], m["t_close"], l_yes))
    s.check("trading open and the close", "false %d" % m["t_close"],
            s.view("market after the close", "pamm",
                   'func() (bool, int64) {{ return TradingOpen("{m}"), GetMarket("{m}").Close }}()'.format(m=m["id"]),
                   "bi")[1])
    t, offer = s.offer("vault offer after the close")
    s.check("vault offer after the close", "0 0", offer)
    s.check_cooldown("after the early close")
    s.check("L of the YES and the NO side", "%d 0" % l_yes,
            s.view("exposure after the close", "router", 'ExposureOf("%s")' % m["id"], "uu")[1])
    s.check("signer's score", "%d 0" % l_yes,
            s.view("score after the close", "router", 'ScoreOf("%s", address("%s"))' % (m["id"], DEPLOYER), "uu")[1])
    s.check("signer's reward before any freeze: the whole budget", "%d 0" % BUDGET, s.reward("reward after the close"))
    s.check("signer's position before any freeze", "%d 0 %d" % (DEPOSIT - VAULT_FILL, m["claim_total"]),
            s.position("position after the close"))
    s.check("incentive state before any freeze", "false 0 0 0 %d" % BUDGET, s.incentives("incentives after the close"))
    s.check("budget before any freeze", BUDGET,
            s.view("budget after the close", "router", 'BudgetOf("%s")' % m["id"], "u")[1])

    r = s.call("pamm.Resolve YES by the resolver", "pamm", "Resolve", [m["id"], "true"])
    m["t_resolve"] = r["block_time"]
    s.save()
    s.check("resolved, outcome YES", "true true",
            s.view("resolution", "pamm", 'ResolvedOf("%s")' % m["id"], "bb")[1])

    router1, signer1 = s.balance(ROUTER), s.balance(DEPLOYER)
    r = s.call("FinalizeMarket with the deposit recorded", "router", "FinalizeMarket", [m["id"]])
    m["t_finalize"] = r["block_time"]
    s.save()
    s.check("FinalizeMarket paid to the treasury", 0, r["results"][0])
    s.check("MarketFinalized events", 1, len(s.events(r, "MarketFinalized")))
    s.check("finalized", "true", s.view("finalized", "router", 'IsFinalized("%s")' % m["id"], "b")[1])
    s.check("router ugnot after FinalizeMarket", router1, s.balance(ROUTER))
    s.check("treasury ugnot after FinalizeMarket", signer1 - r["cost"], s.balance(DEPLOYER))
    frozen, price_bps, pot_yes, pot_no, unallocated = s.incentives("incentives after FinalizeMarket").split()
    m["lifetime_price_bps"] = int(price_bps)
    s.save()
    s.check("incentive state after the freeze: frozen, YES pot, NO pot, unallocated", "true %d 0 0" % BUDGET,
            " ".join([frozen, pot_yes, pot_no, unallocated]))
    s.check("lifetime YES price %s bps lies between the pool's prices 5000 and %d" % (price_bps, m["expected_high_bps"]),
            "true", str(5000 <= int(price_bps) <= m["expected_high_bps"]).lower())
    s.check("signer's position after FinalizeMarket", "%d 0 %d" % (DEPOSIT - VAULT_FILL, m["claim_total"]),
            s.position("position after FinalizeMarket"))
    s.check("the signer's deposit stays recorded", "true",
            s.view("deposit after FinalizeMarket", "router",
                   'HasYesDeposit("%s", address("%s"))' % (m["id"], DEPLOYER), "b")[1])
    s.check("vault YES, NO and budget after FinalizeMarket", "%d 0 0" % (DEPOSIT - VAULT_FILL),
            s.vault("vault after FinalizeMarket"))
    s.check_cooldown("after FinalizeMarket")

    router2 = s.balance(ROUTER)
    r = s.call("repeated FinalizeMarket", "router", "FinalizeMarket", [m["id"]])
    s.check("repeated FinalizeMarket paid", 0, r["results"][0])
    s.check("MarketFinalized events of the repeat", 0, len(s.events(r, "MarketFinalized")))
    s.check("router ugnot after the repeat", router2, s.balance(ROUTER))

    refusals(s, "after finalization")


def phase_before_cooldown_end(s):
    """The same refused calls a few minutes before the cooldown ends."""
    m = s.market
    t = wait_until(s, m["cooldown_end"] - PRE_GATE, "the refused calls shortly before the cooldown ends")
    on_time = t < m["cooldown_end"] - PRE_GATE_LATEST
    s.check("the phase acts at chain time %d, at least %d s before the cooldown ends" % (t, PRE_GATE_LATEST),
            "true", str(on_time).lower())
    if not on_time:
        # A refused call sent now could land after the cooldown; the phase fails on its count.
        return
    claim, withdraw = refusals(s, "shortly before the cooldown ends")
    s.check("both refused calls land before the cooldown ends", "true",
            str(max(claim["block_time"], withdraw["block_time"]) < m["cooldown_end"]).lower())


def phase_payout(s):
    """The withdrawal and the claim once the cooldown has ended, each paying
    exactly its preview, and no second payout."""
    m = s.market
    gate = m["cooldown_end"]
    seen = []

    def watch():
        t, left = s.view("cooldown near its end", "router",
                         'WithdrawCooldownRemaining("%s", address("%s"))' % (m["id"], DEPLOYER), "i")
        seen.append((t, int(left)))
        if t < gate and int(left) != gate - t:
            # A resumed phase would not see this read, so it must not resume.
            s.mark("checking")

    wait_until(s, gate, "the end of the six hour cooldown", watch)
    before = [(t, left) for t, left in seen if t < gate]
    s.check("cooldown left equals the seconds to chain time %d in %d reads, at least one, before it"
            % (gate, len(before)), "true", str(bool(before) and all(left == gate - t for t, left in before)).lower())
    t, left = s.view("cooldown at its end", "router",
                     'WithdrawCooldownRemaining("%s", address("%s"))' % (m["id"], DEPLOYER), "i")
    s.check("cooldown left at chain time %d" % t, 0, left)

    shares_left, total = DEPOSIT - VAULT_FILL, m["claim_total"]
    s.check("signer's position before the payout", "%d 0 %d" % (shares_left, total), s.position("position before the payout"))
    s.check("withdrawal preview", "%d 0" % shares_left,
            s.view("withdrawal preview", "router", 'PreviewVaultWithdrawal("%s", address("%s"), true, zero().SetUint64(%d))'
                   % (m["id"], DEPLOYER, shares_left), "uu")[1])
    s.check("signer's reward before the payout", "%d 0" % BUDGET, s.reward("reward before the payout"))
    s.check("claimable in the full position view", total,
            s.view("full position before the payout", "router",
                   'GetUserFullPosition("%s", address("%s")).Claimable' % (m["id"], DEPLOYER), "u")[1])

    router0, signer0 = s.balance(ROUTER), s.balance(DEPLOYER)
    yes0 = s.shares(DEPLOYER, m["id"])
    r = s.tx("WithdrawFromVault of every share after the cooldown", "ok", ["run", withdraw_script(s)])
    m["t_withdraw"] = r["block_time"]
    s.save()
    s.check("withdrawal output: shares and collateral moved to pending", "%d %d" % (shares_left, total),
            r["results"][0] if r["results"] else None)
    s.check("VaultWithdraw events", 1, len(s.events(r, "VaultWithdraw")))
    s.check("signer YES shares after the withdrawal", yes0 + shares_left, s.shares(DEPLOYER, m["id"]))
    s.check("router YES shares after the withdrawal", 0, s.shares(ROUTER, m["id"]))
    s.check("vault YES, NO and budget after the withdrawal", "0 0 0", s.vault("vault after the withdrawal"))
    s.check("the deposit is removed", "false",
            s.view("deposit after the withdrawal", "router",
                   'HasYesDeposit("%s", address("%s"))' % (m["id"], DEPLOYER), "b")[1])
    s.check("signer's position after the withdrawal", "0 0 %d" % total, s.position("position after the withdrawal"))
    s.check("router ugnot after the withdrawal", router0, s.balance(ROUTER))
    s.check("signer ugnot after the withdrawal", signer0 - r["cost"], s.balance(DEPLOYER))

    router1, signer1 = s.balance(ROUTER), s.balance(DEPLOYER)
    r = s.call("ClaimProceeds after the cooldown", "router", "ClaimProceeds", [m["id"], DEPLOYER])
    m["t_claim"] = r["block_time"]
    s.save()
    s.check("claimed", total, r["results"][0])
    s.check("ProceedsClaimed amount", total, ",".join(a["value"] for e in s.events(r, "ProceedsClaimed")
                                                      for a in e["attrs"] if a["key"] == "amount"))
    s.check("router ugnot after the claim", router1 - total, s.balance(ROUTER))
    s.check("signer ugnot after the claim", signer1 + total - r["cost"], s.balance(DEPLOYER))
    s.check("signer's position after the claim", "0 0 0", s.position("position after the claim"))
    s.check("signer's reward after the claim", "0 0", s.reward("reward after the claim"))

    router2, signer2 = s.balance(ROUTER), s.balance(DEPLOYER)
    s.call("repeated ClaimProceeds", "router", "ClaimProceeds", [m["id"], DEPLOYER], want="nothing to claim")
    s.tx("repeated WithdrawFromVault", "no vault deposit on this side", ["run", withdraw_script(s)])
    s.check("router ugnot after the repeated calls", router2, s.balance(ROUTER))
    s.check("signer ugnot after the repeated calls: two flat fees", signer2 - 2 * FEE, s.balance(DEPLOYER))
    r = s.call("FinalizeMarket after the payout", "router", "FinalizeMarket", [m["id"]])
    s.check("FinalizeMarket after the payout paid", 0, r["results"][0])
    s.check("MarketFinalized events after the payout", 0, len(s.events(r, "MarketFinalized")))
    s.check("router ugnot after the market: what it held before the bootstrap", m["router_before"], s.balance(ROUTER))
    s.check("router YES and NO shares after the market", "0 0",
            "%d %d" % (s.shares(ROUTER, m["id"]), s.shares(ROUTER, m["no_id"])))


# Each phase: its name, its function, and the number of checks it runs. Every
# check runs unconditionally, so a phase with another count skipped or repeated
# some of them.
PHASES = [
    ("setup", phase_setup, 37),
    ("maturity", phase_maturity, 51),
    ("before-cooldown-end", phase_before_cooldown_end, 9),
    ("payout", phase_payout, 32),
]


def run_phase(s, name, fn, expected):
    s.phase = name
    s.checks = s.failures = 0
    s.state.setdefault("phases", {})[name] = {
        "status": "waiting", "started": now_iso(), "runner_sha256": RUNNER_SHA256}
    s.save()
    s.record("phase", event="started", runner_sha256=RUNNER_SHA256)
    stopped = False
    try:
        fn(s)
    except Stop as e:
        s.say("   stopped: %s" % e)
        s.failures += 1
        stopped = True
    entry = s.state["phases"][name]
    entry.update({"checks": s.checks, "failures": s.failures, "finished": now_iso()})
    if s.checks != expected:
        s.say("   %d checks ran, expected %d" % (s.checks, expected))
    if stopped:
        entry["status"] = "stopped"
    else:
        entry["status"] = "passed" if s.failures == 0 and s.checks == expected else "failed"
    s.save()
    s.record("phase", event=entry["status"], checks=s.checks, failures=s.failures, expected=expected)
    s.say("== phase %s %s: %d checks, %d mismatches" % (name, entry["status"], s.checks, s.failures))
    return entry["status"] == "passed"


def preflight(s):
    """Read every view the later phases use, and simulate the claim and the
    withdrawal script without sending them, so that a broken query or script
    shows at the start of `resume` rather than at a gate hours later."""
    s.phase = "preflight"
    m = s.market
    height, t = s.status()
    s.say("== preflight at height %d, chain time %d (%s)" % (height, t, now_iso(t)))
    t, left = s.view("preflight cooldown", "router", 'WithdrawCooldownRemaining("%s", address("%s"))'
                     % (m["id"], DEPLOYER), "i")
    if int(left) != max(m["cooldown_end"] - t, 0):
        raise Stop("the signer's cooldown does not end at chain time %d: %s s left at %d" % (m["cooldown_end"], left, t))
    s.offer("preflight offer")
    s.quote("preflight quote", VAULT_FILL * m["expected_offer_bps"] // BPS)
    s.reserves("preflight reserves")
    s.vault("preflight vault")
    s.position("preflight position")
    s.reward("preflight reward")
    s.incentives("preflight incentives")
    s.view("preflight exposure", "router", 'ExposureOf("%s")' % m["id"], "uu")
    s.view("preflight score", "router", 'ScoreOf("%s", address("%s"))' % (m["id"], DEPLOYER), "uu")
    s.view("preflight budget", "router", 'BudgetOf("%s")' % m["id"], "u")
    s.view("preflight finalized", "router", 'IsFinalized("%s")' % m["id"], "b")
    s.view("preflight full position", "router",
           'GetUserFullPosition("%s", address("%s")).Claimable' % (m["id"], DEPLOYER), "u")
    s.view("preflight market", "pamm",
           'func() (bool, int64) {{ return TradingOpen("{m}"), GetMarket("{m}").Close }}()'.format(m=m["id"]), "bi")
    s.view("preflight resolution", "pamm", 'ResolvedOf("%s")' % m["id"], "bb")
    if s.view("preflight deposit", "router", 'HasYesDeposit("%s", address("%s"))' % (m["id"], DEPLOYER), "b")[1] == "true":
        s.view("preflight withdrawal preview", "router", 'PreviewVaultWithdrawal("%s", address("%s"), true, '
               'zero().SetUint64(%d))' % (m["id"], DEPLOYER, DEPOSIT - VAULT_FILL), "uu")
    s.shares(ROUTER, m["id"])
    s.balance(ROUTER)
    for label, args in [("claim", ["call", "-pkgpath", "gno.land/r/gauge/router", "-func", "ClaimProceeds",
                                   "-args", m["id"], "-args", DEPLOYER]),
                        ("withdrawal script", ["run", withdraw_script(s)])]:
        out = s.simulate(args)
        if not any(text in out for text in ["OK!", "WITHDRAWAL_TOO_SOON", "nothing to claim",
                                            "no vault deposit on this side"]):
            raise Stop("the simulated %s did not run: %s" % (label, out[-600:]))
        s.say("   simulated %s: %s" % (label, "succeeds" if "OK!" in out else out.split("Data: ")[-1].splitlines()[0]))


def finish(s):
    phases = s.state["phases"]
    statuses = [phases.get(name, {}).get("status") for name, _, _ in PHASES]
    if not all(status in ("passed", "failed") for status in statuses):
        s.say("FAIL: the soak stopped (%s). The node is left running for inspection; stop it with "
              "`python3 tools/node_soak_check.py stop --dir %s`" % (", ".join(
                  "%s %s" % (name, phases.get(name, {}).get("status", "pending")) for name, _, _ in PHASES), s.dir))
        sys.exit(1)
    total = sum(phases[name]["checks"] for name, _, _ in PHASES)
    expected = sum(count for _, _, count in PHASES)
    s.stop_node("the soak finished")
    s.state["finished"] = now_iso()
    s.state["result"] = "pass" if all(status == "passed" for status in statuses) and total == expected else "fail"
    s.save()
    if s.state["result"] != "pass":
        s.say("FAIL: %s; %d checks ran, expected %d" % (", ".join(
            "%s %s" % (name, phases[name]["status"]) for name, _, _ in PHASES), total, expected))
        sys.exit(1)
    m = s.market
    s.say("PASS: %d checks over %d chain seconds. The vault offered nothing before its 1800 second window and "
          "filled a buy after it; the six hour cooldown that the one deposit started refused the claim and the "
          "withdrawal until chain time %d; then the withdrawal paid %d shares and the claim %d ugnot, as previewed, "
          "and repeated calls paid nothing" % (total, m["t_claim"] - m["t_boot"], m["cooldown_end"],
                                               DEPOSIT - VAULT_FILL, m["claim_total"]))


def cmd_resume(args):
    s = Soak(args.dir)
    if not s.state.get("phases"):
        raise SystemExit("%s holds no started run" % s.dir)
    s.lock()
    s.state = json.loads(s.state_path.read_text())
    pending = []
    for name, fn, expected in PHASES:
        status = s.state["phases"].get(name, {}).get("status")
        if status not in (None, "waiting", "passed", "failed"):
            raise SystemExit("phase %s is %s, so the run cannot continue; see %s" % (name, status, s.receipts_path))
        if status not in ("passed", "failed"):
            pending.append((name, fn, expected))
    s.require_node()
    s.record("resume", runner_sha256=RUNNER_SHA256, pid=os.getpid(), pending=[name for name, _, _ in pending])
    s.recover_key()
    try:
        try:
            preflight(s)
        except Stop as e:
            s.say("FAIL: preflight: %s. Nothing was sent, and the node keeps running." % e)
            sys.exit(1)
        for name, fn, expected in pending:
            run_phase(s, name, fn, expected)
            if s.state["phases"][name]["status"] == "stopped":
                break
    finally:
        s.drop_key()
    finish(s)


def print_gates(s):
    m = s.state.get("market", {})
    for key in ["t_boot", "t_deposit", "window_ready_at", "t_fill", "t_close", "t_finalize", "cooldown_end",
                "t_withdraw", "t_claim", "close_scheduled"]:
        if key in m:
            s.say("   %-16s chain time %d  (%s)" % (key, m[key], now_iso(m[key])))


def cmd_start(args):
    s = Soak(args.dir)
    # A start that found its port in use leaves only its empty lock file, which a retry may reuse.
    if s.dir.exists() and any(p.name != "runner.lock" or p.stat().st_size for p in s.dir.iterdir()):
        raise SystemExit("%s already holds a run; choose a new directory" % s.dir)
    for tool in ["gnodev", "gnokey"]:
        if not shutil.which(tool):
            raise SystemExit("%s is not on PATH" % tool)
    if not os.environ.get("GNOROOT"):
        raise SystemExit("set GNOROOT to a gnolang/gno checkout")
    s.dir.mkdir(parents=True, exist_ok=True)
    s.lock()
    s.state = {"created": now_iso(), "runner": str(Path(__file__).resolve())}
    s.say("== starting gnodev on 127.0.0.1:%d for %s" % (args.port, s.dir))
    try:
        s.start_node(args.port)
        s.recover_key()
        name, fn, expected = PHASES[0]
        ok = run_phase(s, name, fn, expected)
    except BaseException:
        s.stop_node("the start did not finish")
        raise
    finally:
        s.drop_key()
    if not ok:
        s.stop_node("the %s phase failed" % name)
        sys.exit(1)
    s.say("== node pid %d keeps running on port %d" % (s.state["node"]["pid"], s.state["port"]))
    print_gates(s)
    s.say("== next: python3 tools/node_soak_check.py resume --dir %s" % s.dir)


def cmd_status(args):
    s = Soak(args.dir)
    if not s.state:
        raise SystemExit("%s holds no run" % s.dir)
    s.say("run %s" % s.dir)
    s.say("source %s, tree %s" % (s.state["source"]["head"], s.state["source"]["tree_sha256"]))
    alive = s.node_alive()
    s.say("node pid %s on port %s: %s" % (s.state["node"]["pid"], s.state["port"], "running" if alive else "not running"))
    if alive:
        height, t = s.status()
        s.say("   height %d, chain time %d (%s), wall %s, rss %s KB" % (height, t, now_iso(t), now_iso(), s.node_rss_kb()))
    for name, _, expected in PHASES:
        entry = s.state.get("phases", {}).get(name)
        s.say("phase %-10s %s" % (name, "%(status)s, %(checks)s checks, %(failures)s mismatches" % entry
                                   if entry and "checks" in entry else (entry or {}).get("status", "pending")))
    print_gates(s)


def cmd_stop(args):
    s = Soak(args.dir)
    s.stop_node("stop requested")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("start")
    p.add_argument("--dir", required=True)
    p.add_argument("--port", type=int, default=DEFAULT_PORT)
    for name in ["resume", "status", "stop"]:
        sub.add_parser(name).add_argument("--dir", required=True)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    {"start": cmd_start, "resume": cmd_resume, "status": cmd_status, "stop": cmd_stop}[args.command](args)


if __name__ == "__main__":
    main()
