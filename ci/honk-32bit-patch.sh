#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Patch the pinned honk sources for 32-bit targets (armv7).
#
# Upstream builds and tests only x86_64/aarch64, so its compile-time layout
# assertions assume 64-bit pointers. PacketRouteSlot is Option<Box<...>>: 8
# bytes on a 64-bit target, 4 bytes on a 32-bit one. The assertion's intent is
# "one pointer wide", so compare against size_of::<usize>() instead of a
# literal 8. Runs only against the pinned checkout, which is dead code on
# 64-bit and is never needed there.
#
# A tree without the assertion is not an error: either it was already patched
# or upstream rewrote the struct.
#
# Usage: honk-32bit-patch.sh <honk-source-root>
set -euo pipefail

if [ "$#" -ne 1 ]; then
	echo 'usage: honk-32bit-patch.sh <honk-source-root>' >&2
	exit 1
fi
source_root=$1

python3 - "$source_root" <<'PYEOF'
import pathlib
import sys

source_root = pathlib.Path(sys.argv[1])
crates = source_root / "crates"
if not crates.is_dir():
    raise SystemExit(f"the honk source tree {source_root} does not contain crates/")

old = "const _: () = assert!(size_of::<PacketRouteSlot>() == 8);"
new = "const _: () = assert!(size_of::<PacketRouteSlot>() == size_of::<usize>());"
patched = []
for path in sorted(crates.rglob("*.rs")):
    text = path.read_text()
    if old not in text:
        continue
    path.write_text(text.replace(old, new))
    patched.append(str(path.relative_to(source_root)))

if patched:
    print("relaxed the 64-bit PacketRouteSlot size assertion in " + ", ".join(patched))
else:
    print("no 64-bit PacketRouteSlot size assertion left in the honk sources; nothing to patch")
PYEOF
