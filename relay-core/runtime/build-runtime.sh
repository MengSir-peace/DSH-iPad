#!/bin/bash
# Packs what a sandbox runs into one archive: Node, dsh, the relay core, the bridge, and a fake model
# for tests. Usage: build-runtime.sh <node dir> <dsh app dir with node_modules> <out.tar.gz>
# Put it in the drive's bucket and name it in <prefix>/runtime/manifest.json (see ../SOLO.md).
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"; CORE="$(cd "$HERE/.." && pwd)"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/relay-runtime.XXXXXX")"; trap 'rm -rf "$STAGE"' EXIT
cp -a "$1" "$STAGE/node"
mkdir -p "$STAGE/app" "$STAGE/relay-core"
cp -a "$2/node_modules" "$2/package.json" "$STAGE/app/"
cp -a "$CORE/bin" "$CORE/lib" "$CORE/plugin" "$STAGE/relay-core/"
cp "$HERE/bridge.py" "$HERE/mock-llm.mjs" "$STAGE/"
"$STAGE/node/bin/node" "$STAGE/app/node_modules/.bin/dsh" --version > "$STAGE/DSH_VERSION"
tar -czf "$3" -C "$STAGE" .
echo "$3 $(du -h "$3" | cut -f1) dsh $(cat "$STAGE/DSH_VERSION")"
