#!/bin/bash
set +x
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
script_dir=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
root=${CI_PRIMARY_REPOSITORY_PATH:?Cloud source repository is required}
cd "$root"
case "${CI_GIT_REF:-}" in
    refs/heads/release-candidates/*)
        release_stage=preflight
        python3 "$script_dir/cloud-upload.py" validate-preflight-env >/dev/null
        ;;
    refs/tags/v0.1.*)
        release_stage=distribution
        python3 "$script_dir/cloud-upload.py" validate-env >/dev/null
        python3 "$script_dir/cloud-upload.py" validate-reservation
        printf 'Distribution reservation verified; full native tests ran before this tag\n'
        ;;
    *) printf 'Unexpected Cloud source reference\n' >&2; exit 1 ;;
esac
python3 "$script_dir/cloud-upload.py" validate-toolchain
test "$(uname -m)" = arm64 || { printf 'Release requires an arm64 Cloud worker\n' >&2; exit 1; }
python3 "$script_dir/cloud-upload.py" trust-pinned-plugin
export MACOSX_DEPLOYMENT_TARGET=26.0

# Provision the reviewed Rust helper toolchain and stage the locked binary in
# worker-private build storage. RUSTUP_HOME/CARGO_HOME keep registry and
# toolchain state off the worker's home directory; no shell profile is sourced.
rust_root="$root/build/rust-observe/cloud"
for directory in "$root/build" "$root/build/rust-observe" "$rust_root" \
                 "$rust_root/rustup" "$rust_root/cargo"; do
    if test -e "$directory" || test -L "$directory"; then
        test -d "$directory" && test ! -L "$directory" && test -O "$directory" \
            || { printf 'Unsafe Rust build directory: %s\n' "$directory" >&2; exit 1; }
    else
        mkdir -m 700 "$directory"
    fi
done
export RUSTUP_HOME="$rust_root/rustup"
export CARGO_HOME="$rust_root/cargo"
# Never inherit a dist mirror or toolchain override on a clean Cloud worker.
unset RUSTUP_DIST_SERVER RUSTUP_UPDATE_ROOT RUSTUP_TOOLCHAIN
rustup_url='https://static.rust-lang.org/rustup/archive/1.29.3/aarch64-apple-darwin/rustup-init'
rustup_sha='63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f'
rustup_bootstrap="$rust_root/rustup-init"
if test -e "$rustup_bootstrap" || test -L "$rustup_bootstrap"; then
    test -f "$rustup_bootstrap" && test ! -L "$rustup_bootstrap" && test -O "$rustup_bootstrap" \
        || { printf 'Unsafe rustup bootstrap path\n' >&2; exit 1; }
    /bin/rm -f "$rustup_bootstrap"
fi
if test -e "$rust_root/bin" || test -L "$rust_root/bin"; then
    test -d "$rust_root/bin" && test ! -L "$rust_root/bin" && test -O "$rust_root/bin" \
        || { printf 'Unsafe rustup bin directory\n' >&2; exit 1; }
else
    mkdir -m 700 "$rust_root/bin"
fi
/usr/bin/curl --fail --location --silent --show-error --proto '=https' --tlsv1.2 \
    --output "$rustup_bootstrap" "$rustup_url" \
    || { printf 'rustup bootstrap download failed\n' >&2; exit 1; }
test -f "$rustup_bootstrap" && test ! -L "$rustup_bootstrap" \
    || { printf 'unsafe rustup bootstrap: %s\n' "$rustup_bootstrap" >&2; exit 1; }
actual_sha=$(/usr/bin/shasum -a 256 "$rustup_bootstrap" | /usr/bin/awk '{print $1}')
test "$actual_sha" = "$rustup_sha" \
    || { printf 'rustup bootstrap checksum mismatch\n' >&2; exit 1; }
case "$(/usr/bin/file -b "$rustup_bootstrap")" in
    *'Mach-O'*arm64*) ;;
    *) printf 'rustup bootstrap is not an arm64 executable\n' >&2; exit 1 ;;
esac
rustup_bin="$rust_root/bin/rustup"
if test -e "$rustup_bin" || test -L "$rustup_bin"; then
    test -f "$rustup_bin" && test ! -L "$rustup_bin" && test -O "$rustup_bin" \
        || { printf 'Unsafe rustup executable: %s\n' "$rustup_bin" >&2; exit 1; }
    /bin/rm -f "$rustup_bin"
fi
/bin/cp -P "$rustup_bootstrap" "$rustup_bin"
chmod 700 "$rustup_bin"
/bin/rm -f "$rustup_bootstrap"
rustup_version=$("$rustup_bin" --version | /usr/bin/awk 'NR == 1 {print $2}')
test "$rustup_version" = 1.29.3 || { printf 'Unexpected rustup version: %s\n' "$rustup_version" >&2; exit 1; }
"$rustup_bin" toolchain install 1.100.1 --profile minimal \
    --component rustfmt --component clippy --no-self-update
"$rustup_bin" target add aarch64-apple-darwin --toolchain 1.100.1
rust_version=$("$rustup_bin" run 1.100.1 rustc --version | /usr/bin/cut -d' ' -f2)
test "$rust_version" = 1.100.1 || { printf 'Unexpected pinned Rust version: %s\n' "$rust_version" >&2; exit 1; }
rust_host=$("$rustup_bin" run 1.100.1 rustc -vV | /usr/bin/sed -n 's/^host: //p')
test "$rust_host" = aarch64-apple-darwin || { printf 'Unexpected Rust host: %s\n' "$rust_host" >&2; exit 1; }
/bin/bash "$root/scripts/app/build-observe-helper.sh" \
    --repository "$root" --output "$rust_root/muxhaven-observe"

if test "$release_stage" = distribution; then exit 0; fi
# Performance-tool fixtures exercise macOS process/machine metadata; keep them
# with native preflight rather than the Linux portable gate.
python3 -B -m unittest discover -s scripts/performance/tests -v
# Cloud owns all Swift execution. The package suite includes the GUI model
# tests that cannot execute on the Linux orchestration runner.
xcrun swift build --package-path "$root" --arch arm64
xcrun swift build --package-path "$root" --arch arm64 -c release
# The pinned Rust helper and its shared-fixture tests execute natively here.
# `rustup run` selects the toolchain for Cargo but leaves PATH system-only and
# installs no shims, so Cargo cannot resolve rustc/rustdoc (doc tests) by name.
# Resolve both through the verified rustup and pin the absolute paths.
(
    cd "$root/rust"
    pinned_tool() {
        local name=$1 path version
        path=$("$rustup_bin" which --toolchain 1.100.1 "$name") \
            || { printf 'Unable to resolve the pinned %s\n' "$name" >&2; exit 1; }
        case "$path" in
            "$RUSTUP_HOME"/toolchains/1.100.1-aarch64-apple-darwin/bin/"$name") ;;
            *) printf 'Unexpected pinned %s path: %s\n' "$name" "$path" >&2; exit 1 ;;
        esac
        test -f "$path" && test -x "$path" && test ! -L "$path" \
            || { printf 'Unsafe pinned %s: %s\n' "$name" "$path" >&2; exit 1; }
        version=$("$path" --version | /usr/bin/cut -d' ' -f2)
        test "$version" = 1.100.1 \
            || { printf 'Unexpected pinned %s version: %s\n' "$name" "$version" >&2; exit 1; }
        printf '%s' "$path"
    }
    toolchain_rustc=$(pinned_tool rustc)
    toolchain_rustdoc=$(pinned_tool rustdoc)
    RUSTC="$toolchain_rustc" RUSTDOC="$toolchain_rustdoc" \
        "$rustup_bin" run 1.100.1 cargo test --locked --workspace
)
# Timing-sensitive process fixtures must not contend with unrelated suites.
# Keep every test and its internal concurrency; serialize only test scheduling.
python3 "$script_dir/native-test-watchdog.py" \
  --hard-timeout 1200 --sample-after 120 --silence-timeout 300 -- \
  xcrun swift test --package-path "$root" --arch arm64 --no-parallel
printf 'Cloud package build and tests completed\n'
# The required Cloud BUILD compiles the committed native application project in
# Release through MuxHavenRelease, after these package tests have succeeded.
