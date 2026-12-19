#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Cross-compile the pinned honk-core for every OpenWrt architecture we publish.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/ci/pins.env"
if test "$(uname -s)" != Linux || test "$(uname -m)" != x86_64; then
	echo 'The pinned Honk core build requires Linux x86_64.' >&2
	exit 1
fi
CACHE_DIR=${HONK_CACHE_DIR:-"$ROOT/artifacts/cache"}
WORK_DIR=${HONK_WORK_DIR:-"$ROOT/.cache/core-work"}
CARGO_HOME=${CARGO_HOME:-"$ROOT/.cache/cargo"}
export CARGO_HOME
mkdir -p "$CACHE_DIR" "$WORK_DIR" "$CARGO_HOME/bin"

for tool in git rustup cargo zig sha256sum tar readelf curl zstd rg file python3; do
	command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
done
test "$(zig version)" = "$ZIG_VERSION" || { echo "Expected Zig $ZIG_VERSION." >&2; exit 1; }

# OpenWrt ARCH -> Rust target. arm_cortex-a7 / arm_cortex-a9 share armv7; the
# OpenWrt ARCH name is what honk/Makefile keys on, so keep it as the map key.
# NOTE: i686 is intentionally omitted: aya-obj 0.3.0/0.4.0 ship pre-generated
# Linux bindings for x86_64/aarch64/arm(v7)/mips*/riscv64/s390x/loongarch64
# but not for 32-bit x86, so the generated module is empty (E0432).
# Architectures to build. The release pipeline sets one per matrix leg so the
# three cross-compiles run in parallel; a plain local run still does all three.
CORE_ARCHS=${CORE_ARCHS:-"x86_64 aarch64 armv7"}

declare -A TARGETS=(
	[x86_64]="x86_64-unknown-linux-musl"
	[aarch64]="aarch64-unknown-linux-musl"
	[armv7]="armv7-unknown-linux-musleabihf"
)
# zig spells 32-bit targets differently: armv7 -> arm.
declare -A ZIG_TARGETS=(
	[x86_64]="x86_64-linux-musl"
	[aarch64]="aarch64-linux-musl"
	[armv7]="arm-linux-musleabihf"
)

# Every architecture this script can build has to be in the maps below. An
# unknown name would otherwise produce an empty rust target and fail much
# later with a linker error that says nothing about the mapping.
for a in $CORE_ARCHS; do
	case "$a" in
		x86_64|aarch64|armv7) ;;
		*)
			echo "Unsupported core architecture: $a" >&2
			exit 1
			;;
	esac
done

rm -rf "$WORK_DIR/source"
git clone --quiet "$CORE_REPOSITORY" "$WORK_DIR/source"
git -C "$WORK_DIR/source" checkout --quiet "$CORE_COMMIT"
test "$(git -C "$WORK_DIR/source" rev-parse HEAD)" = "$CORE_COMMIT"
test -f "$WORK_DIR/source/Cargo.lock"

# Both toolchains are read back from the pinned upstream checkout instead of
# being pinned here: honk-core builds with the workspace stable toolchain and
# the eBPF object with the nightly that crates/honk-ebpf pins. Upstream moves
# those pins on its own schedule (PR #333 moved the eBPF nightly from
# 2026-07-20 to 2026-10-20), and a local pin silently rots into a build that
# cannot compile the eBPF object at all.
channel_of() {
	sed -n 's/^channel = "\([^"]*\)"/\1/p' "$1" | head -n 1
}
TOOLCHAIN=$(channel_of "$WORK_DIR/source/rust-toolchain.toml")
EBPF_TOOLCHAIN=$(channel_of "$WORK_DIR/source/crates/honk-ebpf/rust-toolchain.toml")
test -n "$TOOLCHAIN"
test -n "$EBPF_TOOLCHAIN"
rustup toolchain install "$TOOLCHAIN" --profile minimal --component rust-src
# rust-src is not optional: the eBPF object is compiled with -Zbuild-std=core,
# which needs the nightly's standard library sources. A nightly installed
# without it fails inside build.rs with "Cargo.lock does not exist".
rustup toolchain install "$EBPF_TOOLCHAIN" --profile minimal --component rust-src --component llvm-tools
# Only the architectures this invocation actually builds. The release pipeline
# runs one architecture per matrix leg, and installing musl std for the other
# two on every leg is pure download time.
# rustup target add downloads a ~30MB rust-std component. Twice it exited 1
# after a few seconds with nothing on stdout or stderr, which left the CI log
# without a single line naming the cause. Retry a few times and, when every
# attempt fails, print the last output: a silent exit is not diagnosable from
# the workflow log alone.
for a in $CORE_ARCHS; do
	target="${TARGETS[$a]}"
	ok=0
	for attempt in 1 2 3 4 5; do
		if out=$(rustup target add --toolchain "$TOOLCHAIN" "$target" 2>&1); then
			ok=1
			break
		fi
		echo "rustup target add $target failed (attempt $attempt): ${out:-<no output>}" >&2
		sleep $((attempt * 10))
	done
	test "$ok" = 1 || { echo "cannot install the $target standard library" >&2; exit 1; }
done
rg -q '^clash-api\s*=' "$WORK_DIR/source/crates/honk-core/Cargo.toml"
rg -q '^ebpf\s*=' "$WORK_DIR/source/crates/honk-core/Cargo.toml"
rg -q '^native-api\s*=' "$WORK_DIR/source/crates/honk-core/Cargo.toml"
# The Zig cross wrappers are ours (ci/zigcc, ci/zigcxx, ci/zig-bindgen-env),
# not the pinned checkout's: upstream PR #547 deleted ci/zig* from honk and
# moved its own musl builds into an Alpine container, which left every pinned
# build failing at the old `test -x .../source/ci/zigcc` with no output at all.
test -x "$ROOT/ci/zigcc"
test -x "$ROOT/ci/zigcxx"
test -x "$ROOT/ci/zig-bindgen-env"

BPF_LINKER_TGZ="$WORK_DIR/bpf-linker.tar.zst"
BPF_LINKER_URL="https://github.com/aya-rs/bpf-linker/releases/download/v$BPF_LINKER_VERSION/bpf-linker-x86_64-unknown-linux-musl.tar.zst"
curl -fL --retry 5 --retry-delay 10 --retry-all-errors "$BPF_LINKER_URL" -o "$BPF_LINKER_TGZ"
test "$(sha256sum "$BPF_LINKER_TGZ" | cut -d' ' -f1)" = "$BPF_LINKER_SHA256"
zstd -dc "$BPF_LINKER_TGZ" | tar -xf - -C "$CARGO_HOME/bin"
chmod +x "$CARGO_HOME/bin/bpf-linker"
export PATH="$CARGO_HOME/bin:$PATH"
BPF_LINKER_REPORTED_VERSION=$("$CARGO_HOME/bin/bpf-linker" --version)
case "$BPF_LINKER_REPORTED_VERSION" in
	"bpf-linker $BPF_LINKER_VERSION"|"bpf-linker 0.0.0") ;;
	*) echo "Unexpected bpf-linker self-reported version: $BPF_LINKER_REPORTED_VERSION" >&2; exit 1 ;;
esac

# The eBPF object is target-independent; build it once and let build.rs reuse
# it. Upstream's build.rs only reuses an object that carries a sidecar naming
# the toolchain it was built with, so write that sidecar as well — otherwise
# every honk-core build recompiles the object from scratch. --locked is not
# used here on purpose: upstream builds the very same object without it, so a
# stale crates/honk-ebpf/Cargo.lock must not fail a build upstream calls green.
cd "$WORK_DIR/source/crates/honk-ebpf"
cargo +"$EBPF_TOOLCHAIN" build --release -Zbuild-std=core --target bpfel-unknown-none
readelf -S target/bpfel-unknown-none/release/honk-ebpf | rg -q '\.BTF'
printf '%s' "$EBPF_TOOLCHAIN" > target/bpfel-unknown-none/release/honk-ebpf.toolchain

# Doona stays on disk (/usr/share/doona) and is served by luci-app-honk, so the
# core only needs the native-api backend, not the embedded UI (native-ui).
FEATURES='clash-api,ebpf,rprx,native-api'

cd "$WORK_DIR/source"
rm -rf "$WORK_DIR/stage"
STAGE_MK="$ROOT/honk/generated-stage.mk"
{
	echo "# Generated by ci/build-core.sh; do not commit."
	echo "PKG_SOURCE_URL:=https://github.com/szwjp/luci-app-honk/releases/download/${HONK_SOURCE_TAG:-staging}/"
} > "$STAGE_MK"

# aya exhaustively destructures libc::timespec, which breaks when musl32_time64
# changes the struct layout on 32-bit targets (extra padding fields). One-line
# fix to the vendored source; harmless on 64-bit.
#
# The aya version is read from the upstream lock file instead of being written
# down here: upstream moves aya on its own schedule, and a pinned version broke
# the daily release job with a bare "exit 2" and no explanation, because the
# failing `ls` inside a command substitution aborted the script before it
# could print the reason.
if ! cargo +"$TOOLCHAIN" fetch --locked --target x86_64-unknown-linux-musl; then
	echo "cargo fetch failed; the vendored aya patch cannot be applied" >&2
	exit 1
fi
bash "$ROOT/ci/aya-patch.sh" "$CARGO_HOME" "$WORK_DIR/source/Cargo.lock"

# honk builds zero-valued libc::timespec literals in more than one module;
# with musl32_time64 the struct has a private padding field, so the literal
# has to start from zeroed(). The patcher scans the tree rather than a path
# because upstream moved the pattern between pins (see the script).
bash "$ROOT/ci/honk-timespec-patch.sh" "$WORK_DIR/source"
# Upstream's compile-time layout assertions assume 64-bit pointers; on armv7
# they have to be expressed in pointer-width terms (see the script).
bash "$ROOT/ci/honk-32bit-patch.sh" "$WORK_DIR/source"

for arch in $CORE_ARCHS; do
	target="${TARGETS[$arch]}"
	zig_target="${ZIG_TARGETS[$arch]}"
	lupper=$(printf '%s' "$target" | tr 'a-z-' 'A-Z_')

	export ZIGCC_TARGET="$zig_target"
	eval "export CC_${target//-/_}=\$ROOT/ci/zigcc"
	eval "export CXX_${target//-/_}=\$ROOT/ci/zigcxx"
	eval "export CARGO_TARGET_${lupper}_LINKER=\$ROOT/ci/zigcc"
	# 32-bit musl: Rust's libc defaults time_t to i32 (c_long) unless the
	# musl32_time64 cfg is set, but zig's musl headers (musl >= 1.2.0) use
	# 64-bit time_t, so bindgen sees i64. Force the cfg to align libc's
	# time_t with the actual C library, otherwise boring-sys bindings
	# mismatch libc types (E0308 in boring/src/x509/verify.rs).
	extra_rustflags=""
	case "$arch" in
		armv7) extra_rustflags=" --cfg musl32_time64" ;;
	esac
	eval "export CARGO_TARGET_${lupper}_RUSTFLAGS='-C link-self-contained=no${extra_rustflags}'"
	BINDGEN_EXTRA_CLANG_ARGS=$("$ROOT/ci/zig-bindgen-env" "$zig_target")
	export BINDGEN_EXTRA_CLANG_ARGS

	cargo +"$TOOLCHAIN" build --locked --release -p honk-core \
		--no-default-features --features "$FEATURES" --target "$target"

	bin="target/$target/release/honk-core"
	test -x "$bin"
	file "$bin" | rg -q 'ELF'

	stage="$WORK_DIR/stage/honk-core-$CORE_COMMIT-$arch"
	mkdir -p "$stage"
	install -m 0755 "$bin" "$stage/honk-core"
	cp LICENSE README.md "$stage/"

	archive="honk-core-$CORE_COMMIT-$arch.tar.gz"
	tar --sort=name --mtime='UTC 2026-01-01' --owner=0 --group=0 --numeric-owner \
		-czf "$CACHE_DIR/$archive" -C "$WORK_DIR/stage" "honk-core-$CORE_COMMIT-$arch"
	sha=$(sha256sum "$CACHE_DIR/$archive" | cut -d' ' -f1)

	# Per-architecture variables for honk/Makefile.
	printf 'HONK_ASSET_%s:=%s\n' "$(printf '%s' "$arch" | tr 'a-z' 'A-Z')" "$archive" >> "$STAGE_MK"
	printf 'HONK_HASH_%s:=%s\n' "$(printf '%s' "$arch" | tr 'a-z' 'A-Z')" "$sha" >> "$STAGE_MK"
done

CORE_VERSION=$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$WORK_DIR/source/Cargo.toml" | head -n 1)
test -n "$CORE_VERSION"
cat > "$ROOT/honk/generated-provenance.json" <<EOF
{
  "core": {
    "repository": "$CORE_REPOSITORY",
    "commit": "$CORE_COMMIT",
    "version": "$CORE_VERSION",
    "features": "$FEATURES",
    "architectures": ["x86_64", "aarch64", "armv7"]
  },
  "bpf_linker": {
    "release_version": "$BPF_LINKER_VERSION",
    "reported_version": "$BPF_LINKER_REPORTED_VERSION",
    "sha256": "$BPF_LINKER_SHA256"
  }
}
EOF

printf 'Core archives written to %s\n' "$CACHE_DIR"
for a in $CORE_ARCHS; do
	ls -1 "$CACHE_DIR"/honk-core-"$CORE_COMMIT"-"$a".tar.gz
done
