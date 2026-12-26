#!/bin/sh
# Builds the Erlang runtime for the linux binaries. Run as root in an Alpine
# container of the target architecture, from the repo root:
#   scripts/build-linux-erts.sh OUT.tar.gz
# mise compiles the Erlang version in mise.lock against musl. OpenSSL and the
# C++ library are linked in, so the result needs only musl. The archive holds
# otp/ and musl-runtime.so, which mix.exs hands to Burrito.
set -eu

mise_version=v2026.12.14
repo=$PWD
mkdir -p "$(dirname "$1")"
archive=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
out=$(mktemp -d)

apk add --no-cache autoconf bash build-base curl git linux-headers ncurses-dev \
  openssl-dev openssl-libs-static patchelf perl tar
curl -fsSL https://mise.run | MISE_VERSION=$mise_version MISE_INSTALL_PATH=/usr/local/bin/mise sh

# Only Erlang is needed here, not the hooks and other tools in mise.toml. On
# Alpine mise looks for a lock entry marked compile = "true", so our musl entry
# is copied under that mark. mise then checks the source against its checksum.
version=$(sed -n '/^\[\[tools\.erlang\]\]/,/^version/s/^version = "\(.*\)"/\1/p' "$repo/mise.lock" | sort -u)
work=$(mktemp -d)
cd "$work"
printf '[settings]\nexperimental = true\nlockfile = true\n[tools]\nerlang = "%s"\n' "$version" >mise.toml
{
  printf '[[tools.erlang]]\nversion = "%s"\nbackend = "core:erlang"\n\n' "$version"
  printf '[tools.erlang.options]\ncompile = "true"\n\n'
  sed -n '/^\[tools\.erlang\."platforms\.linux-.*-musl"\]/,/^$/p' "$repo/mise.lock"
} >mise.lock
export MISE_TRUSTED_CONFIG_PATHS="$work" MISE_YES=1
# No JIT, as in Burrito's own runtimes: with it the x86_64 binary crashes under
# Rosetta, so in amd64 containers on Apple silicon.
export KERL_CONFIGURE_OPTIONS="--disable-jit --without-javac --without-jinterface --without-wx --without-odbc --without-termcap --without-megaco --with-ssl=/usr --disable-dynamic-ssl-lib"
export LDFLAGS="-static-libstdc++ -static-libgcc"
mise install --locked erlang
cp -R "$(mise where erlang)" "$out/otp"

# The binaries bring their own musl, which Burrito writes to this path.
cp /lib/ld-musl-*.so.1 "$out/musl-runtime.so"
interpreter=/tmp/libc-musl-$(sha256sum "$out/musl-runtime.so" | cut -d' ' -f1).so
find "$out/otp" -type f -perm -100 | while read -r file; do
  if patchelf --print-interpreter "$file" >/dev/null 2>&1; then
    patchelf --set-interpreter "$interpreter" "$file"
  fi
done
tar -czf "$archive" -C "$out" otp musl-runtime.so
echo "built Erlang $version in $archive"
