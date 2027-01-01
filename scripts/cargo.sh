#!/bin/bash
# Runs cargo for the usage bridge, from any folder:
#   scripts/cargo.sh test
# It uses the cargo on PATH or in ~/.cargo, else a project-local toolchain in
# .tools/rust. With RUST_BOOTSTRAP=1 a missing toolchain is downloaded there first,
# through a rustup-init whose checksum is pinned here; nothing outside this folder
# changes. The Rust version is the one in bridge/rust-toolchain.toml.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
tools="$repo/.tools/rust"
rustup_version="1.29.4"

# A cargo that comes without rustup cannot follow rust-toolchain.toml, so its rustc
# has to be new enough by itself. Cargo checks that (rust-version in Cargo.toml).
if command -v cargo >/dev/null 2>&1; then
  cargo="$(command -v cargo)"
elif [ -x "${CARGO_HOME:-$HOME/.cargo}/bin/cargo" ]; then
  cargo="${CARGO_HOME:-$HOME/.cargo}/bin/cargo"
else
  export RUSTUP_HOME="$tools/rustup" CARGO_HOME="$tools/cargo"
  cargo="$CARGO_HOME/bin/cargo"
  if [ ! -x "$cargo" ]; then
    if [ "${RUST_BOOTSTRAP:-0}" != "1" ]; then
      echo "Rust was not found. Install it from https://rustup.rs, or run this again with" >&2
      echo "RUST_BOOTSTRAP=1 to download a copy into .tools/rust." >&2
      exit 1
    fi
    case "$(uname -s)-$(uname -m)" in
      Darwin-arm64) target="aarch64-apple-darwin"; expected="217d1f3386b158fa54c14e234bf59b060abfb955d511e2603e94ace0467796f8" ;;
      Darwin-x86_64) target="x86_64-apple-darwin"; expected="f97e49b1b02ec47930267463c8f1167971e1cef8b664ef98eabb891cdd420d40" ;;
      *) echo "No pinned Rust installer for this system. Install Rust from https://rustup.rs." >&2; exit 1 ;;
    esac
    mkdir -p "$tools"
    installer="$tools/rustup-init"
    curl --fail --silent --show-error --location --proto '=https' \
      --output "$installer" "https://static.rust-lang.org/rustup/archive/$rustup_version/$target/rustup-init"
    actual="$(shasum -a 256 "$installer" | cut -d ' ' -f 1)"
    if [ "$actual" != "$expected" ]; then
      rm -f "$installer"
      echo "The downloaded Rust installer does not match its pinned checksum." >&2
      exit 1
    fi
    chmod +x "$installer"
    "$installer" -y --no-modify-path --profile minimal --default-toolchain none >&2
    rm -f "$installer"
  fi
fi

# rustup picks the toolchain by the current folder.
cd "$repo/bridge"
exec "$cargo" "$@"
