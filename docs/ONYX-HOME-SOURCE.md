# Onyx market directory source

[`r/gaze/home`](../r/gaze/home) contains the source and tests for the
[Gaze directory on Onyx](https://onyx.testnets.gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/home).
This is a source recovery, not a new deployment.

The repository uses its unversioned realm paths so the directory builds and
runs against the `pamm` and `router` modules in this workspace. On `onyx-1`,
the directory uses the v2 versions of those dependencies. All paths below
have the prefix `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/`.

| Role | Workspace module | Onyx module |
| --- | --- | --- |
| Directory | `gaze/home` | `gaze/v2/home` |
| Market registry | `gaze/pamm` | `gaze/v2/pamm` |
| Market summaries | `gaze/router` | `gaze/v2/router` |

## Source parity

On 2026-12-17, the read-only `vm/qfile` query listed `gnomod.toml` and
`home.gno` for the Onyx directory. The deployed `home.gno` matched the
recovered file byte for byte after changing the two imports above. Its SHA-256
was `9a924c4ddc0a37924522a40130837598100f001850a376acacf178b905e96f92`.
The deployed `gnomod.toml` used the v2 module path and included the chain's
`[addpkg]` metadata (recorded height `1886260`, creator
`g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl`, and `max_deposit = "5000000ugnot"`).
That metadata is not part of the workspace manifest. `home_test.gno` came
from the original workspace source; it was not published to Onyx.

Verify the production file from the repository root with Bash, `curl`, and
Python 3. This query does not require a wallet or send a transaction.

```bash
realm=gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v2/home
diff -u \
  <(sed 's,/gaze/pamm",/gaze/v2/pamm",; s,/gaze/router",/gaze/v2/router",' r/gaze/home/home.gno) \
  <(curl -fsSG https://rpc.onyx.testnets.gno.land/abci_query \
    --data-urlencode 'path="vm/qfile"' \
    --data-urlencode "data=0x$(printf '%s' "$realm/home.gno" | xxd -p -c 256)" \
    | python3 -c 'import base64, json, sys; r = json.load(sys.stdin)["result"]["response"]["ResponseBase"]; sys.stdout.buffer.write(base64.b64decode(r["Data"], validate=True))')
```

The local tests cover the empty state, market prices and liquidity after a
buy, closed-market filtering, title escaping, and decimal formatting. With
the pinned Gno toolchain on `PATH` and `GNOROOT` set, run
`gno test ./r/gaze/home -v`.
