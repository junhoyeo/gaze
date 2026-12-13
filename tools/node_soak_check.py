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

The node keeps running after the setup, and the market waits on it for the
later phases, which start only when the chain time that the node reports has
reached their gate.

Every transaction is a real transaction of gnodev's documented default
deployer, a public test identity whose mnemonic gnodev itself prints. The
runner recovers it into a temporary key home that it deletes on exit, and
writes no key into the run directory. It talks only to its own node on
127.0.0.1.

The run directory holds:

  state.json      the phases, the market and every value a later phase needs
  receipts.jsonl  one timestamped JSON line per check, transaction and
                  observation, with the height and the chain time it read
  gnodev.log      the node's output
  src/            the copy of p/, r/ and gnowork.toml that the node loaded,
                  fingerprinted in state.json

Usage, with GNOROOT pointing at a gnolang/gno checkout and gnodev and gnokey
on PATH:

  python3 tools/node_soak_check.py start  --dir DIR [--port 46119]
  python3 tools/node_soak_check.py status --dir DIR
  python3 tools/node_soak_check.py stop   --dir DIR

`start` refuses a directory that holds a run and a port in use. It starts
gnodev in its own session, so the node outlives the runner, runs the setup
and exits. `status` shows the node, the chain time, the phases and the gates.
`stop` stops the node. A failed check stops the node and exits non-zero.
"""

import argparse
import base64
import calendar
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
SEED = 1_000_000
DEPOSIT = 100_000
BUDGET = 90_000
EARLY_BUY = 50_000
CLOSE_AFTER = 3 * 86400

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
        print(text, flush=True)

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
        is included in a block and pays its fee."""
        if self.state["phases"][self.phase]["status"] != "sending":
            self.mark("sending")
        kind, rest = args[0], args[1:]
        if send:
            rest = rest + ["-send", "%dugnot" % send]
        flags = ["-home", self.keys, "-remote", "127.0.0.1:%d" % self.state["port"], "-chainid", CHAIN_ID,
                 "-gas-fee", "%dugnot" % FEE, "-gas-wanted", "100000000", "-broadcast", "-insecure-password-stdin"]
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

        def field(pattern):
            m = re.search(pattern, out, re.M)
            return m.group(1) if m else None

        height = int(field(r"^HEIGHT:\s*(\d+)") or 0)
        try:
            events = json.loads(field(r"^EVENTS:\s*(.*)$") or "[]")
        except ValueError:
            events = []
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
            "hash": field(r"^TX HASH:\s*(\S+)"), "gas_used": int(field(r"^GAS USED:\s*(\d+)") or 0),
            "storage_fee": int(field(r"^STORAGE FEE:\s*(\d+)ugnot") or 0),
            "storage_refund": int(field(r"^STORAGE REFUND:\s*(\d+)ugnot") or 0),
            "results": results, "error": field(r"^Data: (.*)$"), "sent_unix": round(sent, 3),
            "events": [e for e in events if e.get("type")],
            "command": " ".join("<temporary key home>" if a == self.keys else a for a in cmd),
        }
        receipt["cost"] = FEE + receipt["storage_fee"] - receipt["storage_refund"]
        if height:
            receipt["block_time"], receipt["block_time_rfc3339"] = self.block_time(height)
        self.record("tx", **receipt)
        self.checks += 1
        if want == "ok" and succeeded:
            self.say("   %s: included at height %d, chain time %d, succeeded" % (label, height, receipt["block_time"]))
            return receipt
        if want != "ok" and not succeeded and height and want in out:
            self.say("   %s: included at height %d, chain time %d, failed with \"%s\"" % (
                label, height, receipt["block_time"], want))
            return receipt
        self.failures += 1
        self.say("   MISMATCH %s: expected %s" % (label, "success" if want == "ok" else "an included failure: " + want))
        self.say("\n".join("     " + line for line in lines[:40] if not line.startswith("    ")))
        raise Stop(label)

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


# Each phase: its name, its function, and the number of checks it runs. Every
# check runs unconditionally, so a phase with another count skipped or repeated
# some of them.
PHASES = [
    ("setup", phase_setup, 37),
]


def run_phase(s, name, fn, expected):
    s.phase = name
    s.checks = s.failures = 0
    s.state.setdefault("phases", {})[name] = {
        "status": "waiting", "started": now_iso(), "runner_sha256": sha256_file(__file__)}
    s.save()
    s.record("phase", event="started", runner_sha256=sha256_file(__file__))
    try:
        fn(s)
    except Stop as e:
        s.say("   stopped: %s" % e)
        s.failures += 1
    entry = s.state["phases"][name]
    entry.update({"checks": s.checks, "failures": s.failures, "finished": now_iso()})
    if s.failures == 0 and s.checks != expected:
        s.say("   %d checks ran, expected %d" % (s.checks, expected))
    entry["status"] = "passed" if s.failures == 0 and s.checks == expected else "failed"
    s.save()
    s.record("phase", event=entry["status"], checks=s.checks, failures=s.failures, expected=expected)
    s.say("== phase %s %s: %d checks, %d mismatches" % (name, entry["status"], s.checks, s.failures))
    return entry["status"] == "passed"


def print_gates(s):
    m = s.state.get("market", {})
    for key in ["t_boot", "t_deposit", "window_ready_at", "cooldown_end", "close_scheduled"]:
        if key in m:
            s.say("   %-16s chain time %d  (%s)" % (key, m[key], now_iso(m[key])))


def cmd_start(args):
    s = Soak(args.dir)
    if s.state_path.exists() or (s.dir.exists() and any(s.dir.iterdir())):
        raise SystemExit("%s already holds a run; choose a new directory" % s.dir)
    for tool in ["gnodev", "gnokey"]:
        if not shutil.which(tool):
            raise SystemExit("%s is not on PATH" % tool)
    if not os.environ.get("GNOROOT"):
        raise SystemExit("set GNOROOT to a gnolang/gno checkout")
    s.dir.mkdir(parents=True, exist_ok=True)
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
    for name in ["status", "stop"]:
        sub.add_parser(name).add_argument("--dir", required=True)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    {"start": cmd_start, "status": cmd_status, "stop": cmd_stop}[args.command](args)


if __name__ == "__main__":
    main()
