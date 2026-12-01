#!/bin/bash
# Build the pinned Rust observation helper with the reviewed Cargo inputs.
#
# This is the single local/Cloud build entry. It never installs or selects a
# toolchain: callers provide an isolated, pre-provisioned 1.100.1 toolchain via
# RUSTUP_HOME (or the test-only MUXHAVEN_RUST_TOOLCHAIN override). Cargo output
# lives under build/rust-observe so it cannot mingle with Swift products or
# participate in the Host build-key inputs.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
fail() { printf 'Refusing %s\n' "$*" >&2; exit 1; }
test ! -L "${BASH_SOURCE[0]}" || fail 'a symlinked observation-helper build script'
repository=
output=
while (($#)); do
    case "$1" in
        --repository) (($# >= 2)) || fail 'a missing --repository value'; repository=$2; shift 2 ;;
        --output) (($# >= 2)) || fail 'a missing --output value'; output=$2; shift 2 ;;
        *) fail "unknown observation-helper build option: $1" ;;
    esac
done
test -n "$repository" && test -n "$output" || fail 'to provide --repository and --output'
case "$repository" in /*) ;; *) fail "relative repository: $repository" ;; esac
case "$output" in /*) ;; *) fail "relative helper output: $output" ;; esac
case "/$output/" in */../*|*/./*) fail "noncanonical helper output: $output" ;; esac
test -d "$repository" && test ! -L "$repository" || fail "unsafe repository: $repository"
repository=$(cd -P "$repository" && pwd -P)
workspace="$repository/rust"
toolchain_file="$workspace/rust-toolchain.toml"
lockfile="$workspace/Cargo.lock"
test -f "$toolchain_file" && test ! -L "$toolchain_file" || fail 'the pinned Rust toolchain file is missing'
test -f "$lockfile" && test ! -L "$lockfile" || fail 'the locked Rust workspace is missing'
/usr/bin/grep -qx 'channel = "1.100.1"' "$toolchain_file" \
    || fail 'the Rust toolchain channel is not the reviewed 1.100.1 pin'
/usr/bin/grep -qx 'targets = \["aarch64-apple-darwin"\]' "$toolchain_file" \
    || fail 'the Rust toolchain target is not the reviewed arm64 pin'

toolchain=
if test -n "${MUXHAVEN_RUST_TOOLCHAIN:-}"; then
    case "$MUXHAVEN_RUST_TOOLCHAIN" in /*) ;; *) fail 'a relative MUXHAVEN_RUST_TOOLCHAIN path' ;; esac
    toolchain=$MUXHAVEN_RUST_TOOLCHAIN
else
    rustup_home=${RUSTUP_HOME:-${HOME:?HOME is required to locate the Rust toolchain}/.rustup}
    case "$rustup_home" in /*) ;; *) fail "relative RUSTUP_HOME: $rustup_home" ;; esac
    toolchain="$rustup_home/toolchains/1.100.1-aarch64-apple-darwin"
fi
test -d "$toolchain" && test ! -L "$toolchain" || fail "the pinned Rust toolchain is not installed: $toolchain"
toolchain=$(cd -P "$toolchain" && pwd -P)
cargo="$toolchain/bin/cargo"
rustc="$toolchain/bin/rustc"
test -f "$cargo" && test -x "$cargo" && test ! -L "$cargo" || fail "a missing pinned Cargo: $cargo"
test -f "$rustc" && test -x "$rustc" && test ! -L "$rustc" || fail "a missing pinned rustc: $rustc"
version=$("$rustc" --version) || fail 'to read the pinned Rust compiler version'
case "$version" in
    'rustc 1.100.1 '*) ;;
    *) fail "an unexpected Rust compiler version: $version" ;;
esac
host=$("$rustc" -vV | /usr/bin/sed -n 's/^host: //p')
test "$host" = aarch64-apple-darwin || fail "an unexpected Rust compiler host: $host"

cargo_home=${CARGO_HOME:-${HOME:?HOME is required for Cargo state}/.cargo}
case "$cargo_home" in /*) ;; *) fail "relative CARGO_HOME: $cargo_home" ;; esac
if test -e "$cargo_home" || test -L "$cargo_home"; then
    test -d "$cargo_home" && test ! -L "$cargo_home" || fail "unsafe CARGO_HOME: $cargo_home"
else
    mkdir -m 700 "$cargo_home"
fi
build_root="$repository/build/rust-observe"
cargo_target="$build_root/cargo-target"
for directory in "$repository/build" "$build_root" "$cargo_target"; do
    if test -e "$directory" || test -L "$directory"; then
        test -d "$directory" && test ! -L "$directory" && test -O "$directory" \
            || fail "unsafe Rust build directory: $directory"
    else
        mkdir -m 700 "$directory"
    fi
done
output_parent=$(dirname "$output")
if test -e "$output_parent" || test -L "$output_parent"; then
    test -d "$output_parent" && test ! -L "$output_parent" && test -O "$output_parent" \
        || fail "unsafe helper output directory: $output_parent"
else
    mkdir -p -m 700 "$output_parent"
fi
if test -e "$output" || test -L "$output"; then
    test -f "$output" && test ! -L "$output" && test -O "$output" \
        || fail "unsafe existing helper output: $output"
fi

clang=$(/usr/bin/xcrun --find clang) || fail 'to locate the Apple C compiler'
test -x "$clang" || fail 'a missing Apple C compiler'
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path) || fail 'to locate the macOS SDK'
sdk=$(cd -P "$sdk" && pwd -P) || fail "to resolve the macOS SDK: $sdk"
test -d "$sdk" || fail "a missing macOS SDK: $sdk"

# Keep the pinned toolchain and Cargo registry isolated from caller PATHs.
(
    cd "$workspace"
    env \
        CARGO_HOME="$cargo_home" \
        CARGO_TARGET_DIR="$cargo_target" \
        RUSTC="$rustc" \
        CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="$clang" \
        CARGO_PROFILE_RELEASE_STRIP=none \
        CC="$clang" \
        CXX="$clang++" \
        SDKROOT="$sdk" \
        MACOSX_DEPLOYMENT_TARGET=26.0 \
        "$cargo" build --locked --release --target aarch64-apple-darwin
) || fail 'to build the locked Rust observation helper'
built="$cargo_target/aarch64-apple-darwin/release/muxhaven-observe"
test -f "$built" && test -x "$built" && test ! -L "$built" || fail 'a missing Rust observation helper'
/usr/bin/python3 "$repository/scripts/app/check-observe-helper.py" "$built" \
    --minimum-os 26.0 || fail 'the Rust observation helper violates its binary contract'
temporary=$(mktemp "$output_parent/.muxhaven-observe.XXXXXXXX")
trap '/bin/rm -f "$temporary"' EXIT
/bin/cp -P "$built" "$temporary"
chmod 755 "$temporary"
/bin/mv -f "$temporary" "$output"
trap - EXIT
printf 'Built %s\n' "$output"
