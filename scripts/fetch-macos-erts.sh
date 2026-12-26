#!/usr/bin/env bash
# Fetches the Erlang runtime for the Intel macOS binary: the build mise would
# install on such a Mac, by the URL and checksum in mise.lock.
# Usage, from the repo root: scripts/fetch-macos-erts.sh OUT.tar.gz
set -euo pipefail

entry=$(sed -n '/^\[tools\.erlang\."platforms\.macos-x64"\]/,/^$/p' mise.lock)
url=$(sed -n 's/^url = "\(.*\)"/\1/p' <<<"$entry")
sum=$(sed -n 's/^checksum = "sha256:\(.*\)"/\1/p' <<<"$entry")
work=$(mktemp -d)
curl -fsSL --retry 3 -o "$work/download.tar.gz" "$url"
echo "$sum  $work/download.tar.gz" | shasum -a 256 -c -
# Burrito looks for the libraries one folder down.
mkdir "$work/otp"
tar -xzf "$work/download.tar.gz" -C "$work/otp"
mkdir -p "$(dirname "$1")"
tar -czf "$1" -C "$work" otp
