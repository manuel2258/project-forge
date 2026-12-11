#!/usr/bin/env bash
# The Windows build of the worker: `nix build .#worker-windows`, and its zip and checksum copied
# into `$FORGE_OUT/windows-worker/`, which the command declares as `windows-worker/*` so that they
# land on the ticket (`docs/design/worker-windows.md` § The release's build). It is the build a release
# carries in the platform image, so what a person tests on the PC is what ships.
#
# Exit 0: built. 1: the build failed (nix says why). 2: the machine has no nix, which is the
# machine and not the change.
set -euo pipefail
cd "$FORGE_CHECKOUT"

if ! command -v nix > /dev/null 2>&1; then
  echo "the build cannot run on this machine: no nix" >&2
  echo "this is the machine, not the change — nothing was built" >&2
  exit 2
fi

out=$(nix build .#worker-windows --no-link --print-out-paths | tail -1)
[ -d "$out" ] || {
  echo "nix built no directory: '$out'" >&2
  exit 1
}

mkdir -p "$FORGE_OUT/windows-worker"
cp "$out"/forge-worker-windows-*.zip "$out/SHA256SUMS" "$FORGE_OUT/windows-worker/"
echo "==> $(cat "$out/SHA256SUMS")"
