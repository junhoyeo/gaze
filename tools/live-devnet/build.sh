#!/usr/bin/env bash
# Build all three binaries from one immutable source revision.
set -euo pipefail
gaze_root="$(cd "$(dirname "$0")/../.." && pwd)"
gaze_build="${GAZE_BUILD_DIR:-$gaze_root/build/live}"
gaze_revision="$(cat "$gaze_root/.gno-version")"
gaze_source="${GNO_SOURCE:-$gaze_build/gno}"
mkdir -p "$gaze_build/bin"
if [[ ! -d "$gaze_source/.git" ]]; then
  if [[ -e "$gaze_source" ]]; then
    echo "GNO_SOURCE must be a Git checkout of $gaze_revision" >&2
    exit 1
  fi
  git clone --filter=blob:none --no-checkout https://github.com/gnolang/gno.git "$gaze_source"
  git -C "$gaze_source" fetch --depth=1 origin "$gaze_revision"
  git -C "$gaze_source" checkout --detach "$gaze_revision"
fi
test "$(git -C "$gaze_source" rev-parse HEAD)" = "$gaze_revision"
git -C "$gaze_source" diff --quiet
git -C "$gaze_source" diff --cached --quiet
test -z "$(git -C "$gaze_source" status --porcelain --untracked-files=normal)"
if [[ "$(go env GOVERSION)" != "go1.25.9" ]]; then
  echo "This toolchain is pinned to Go 1.25.9; install it before building." >&2
  exit 1
fi
CGO_ENABLED=0 GOTOOLCHAIN=local go -C "$gaze_source" build -mod=readonly -trimpath -o "$gaze_build/bin/gno" ./gnovm/cmd/gno
CGO_ENABLED=0 GOTOOLCHAIN=local go -C "$gaze_source" build -mod=readonly -trimpath -o "$gaze_build/bin/gnokey" ./gno.land/cmd/gnokey
CGO_ENABLED=0 GOTOOLCHAIN=local go -C "$gaze_source/contribs/gnodev" build -mod=readonly -trimpath -o "$gaze_build/bin/gnodev" .
python3 - "$gaze_build" "$gaze_source" "$gaze_revision" <<'PY'
import hashlib, json, pathlib, sys
out, source, revision = sys.argv[1:]
root = pathlib.Path(out).resolve()
binaries = {name: hashlib.sha256((root/'bin'/name).read_bytes()).hexdigest() for name in ('gno','gnodev','gnokey')}
(root/'toolchain.json').write_text(json.dumps({'schemaVersion':1,'gnoRevision':revision,'goVersion':'go1.25.9','source':str(pathlib.Path(source).resolve()),'binaries':binaries},indent=2)+'\n')
print(root/'toolchain.json')
PY
