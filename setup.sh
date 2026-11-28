#!/usr/bin/env bash
# Fetches the pinned test/build dependencies into lib/ (gitignored), checking
# each tarball's sha256. UvRouter itself imports only Permit2's
# ISignatureTransfer interface; forge-std and Permit2's full source (with its
# solmate dependency) are for the tests.
#
#   ./setup.sh [LIB_DIR]     # default: ./lib next to this script
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
lib="${1:-$here/lib}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fetch() { # name url sha256 dest
    local name=$1 url=$2 sum=$3 dest=$4
    curl -sSfL -o "$tmp/$name.tgz" "$url"
    echo "$sum  $tmp/$name.tgz" | sha256sum -c --quiet
    mkdir -p "$tmp/$name" && tar xzf "$tmp/$name.tgz" -C "$tmp/$name" --strip-components=1
    rm -rf "$dest" && mkdir -p "$(dirname "$dest")" && mv "$tmp/$name" "$dest"
}

fetch forge-std https://github.com/foundry-rs/forge-std/archive/refs/tags/v1.9.7.tar.gz \
    45157353ab49eab01d294565866731e599b32401757229689ee459aa26b7ee94 "$lib/forge-std"
# Uniswap Permit2 source (tests only; the fork tests use the deployed 0x000000000022D473...).
fetch permit2 https://github.com/Uniswap/permit2/archive/cc56ad0f3439c502c246fc5cfcc3db92bb8b7219.tar.gz \
    1f0da63e66c69fa85f2a68af7f598aca8f3354f87e7703aa3abe6522685e9f04 "$lib/permit2"
fetch solmate https://github.com/transmissions11/solmate/archive/89365b880c4f3c786bdd453d4b8e8fe410344a69.tar.gz \
    8a823fec83181106fdae58528f20203b7563aceaf077fc317f01ae18a229f235 "$lib/permit2/lib/solmate"
# Keep only sources.
rm -rf "$lib/forge-std/test" "$lib/permit2/test" "$lib/permit2/audits" "$lib/permit2/.forge-snapshots" \
    "$lib/permit2/.github" "$lib/permit2/script" "$lib/permit2/lib/solmate/src/test" \
    "$lib/permit2/lib/forge-std" "$lib/permit2/lib/forge-gas-snapshot" "$lib/permit2/lib/openzeppelin-contracts"
echo "lib/ ready: $lib"
