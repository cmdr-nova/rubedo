#!/usr/bin/env bash
# Runs inside the Ubuntu 22.04 build container (see build.sh).
set -euo pipefail
trap 'echo "inside.sh:$LINENO: \`$BASH_COMMAND\` failed with exit $?" >&2' ERR
: "${ALBEDO_VERSION:?}"
OTP_VERSION=29.1.1
GLEAM_URL=https://github.com/gleam-lang/gleam/releases/download/v1.19.0/gleam-v1.19.0-x86_64-unknown-linux-musl.tar.gz
REBAR3_URL=https://github.com/erlang/rebar3/releases/download/3.27.1/rebar3
GO_URL=https://go.dev/dl/go1.27.3.linux-amd64.tar.gz
NODE_URL=https://nodejs.org/dist/v24.21.0/node-v24.21.0-linux-x64.tar.xz
PYTHON_URL='https://github.com/astral-sh/python-build-standalone/releases/download/20261026/cpython-3.14.10%2B20261026-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz'
RUSTUP_URL=https://static.rust-lang.org/rustup/archive/1.28.2/x86_64-unknown-linux-gnu/rustup-init
RUST_VERSION=1.96.0
IROH_TARGET=x86_64-unknown-linux-musl
RG_URL=https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/ripgrep-15.2.0-x86_64-unknown-linux-musl.tar.gz
NFPM_URL=https://github.com/goreleaser/nfpm/releases/download/v2.48.0/nfpm_2.48.0_Linux_x86_64.tar.gz
# The AppImage runtime: a static ELF the squashfs is appended to. Assembling the
# image by hand never executes an AppImage, which hosts that hand AppImages to a
# binfmt_misc interpreter (NixOS) cannot do inside the container.
RUNTIME_URL=https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64
OTP_URL=https://github.com/erlang/otp/releases/download/OTP-$OTP_VERSION/otp_src_$OTP_VERSION.tar.gz
# The OTP applications the daemon calls into (static imports of every shipped
# module), plus asn1, which public_key needs, and sasl for its boot scripts.
OTP_APPS="erts kernel stdlib compiler crypto public_key asn1 ssl inets runtime_tools syntax_tools sasl"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  build-essential autoconf libncurses-dev libssl-dev perl curl ca-certificates \
  xz-utils zstd file git squashfs-tools zlib1g-dev musl-tools clang llvm pkg-config >/dev/null

mkdir -p /cache/dl
fetch() {
  local name="${2:-$(basename "${1%%\?*}")}"
  name="${name//%2B/+}"
  if [ ! -s "/cache/dl/$name" ]; then
    curl -fsSL --retry 3 -o "/cache/dl/$name.part" "$1"
    mv "/cache/dl/$name.part" "/cache/dl/$name"
  fi
  echo "/cache/dl/$name"
}

# --- Erlang/OTP, compiled once and cached. Nothing it builds may need a host
# library beyond glibc: OpenSSL is linked into crypto, libstdc++ and libgcc
# (the JIT is C++) into the emulator, and termcap, which only the interactive
# shell uses, is left out (NixOS, for one, has no libtinfo where ld.so looks).
# Bump OTP_BUILD when the configure flags change, so the cache recompiles.
OTP_BUILD=2
otp="/cache/otp-$OTP_VERSION-b$OTP_BUILD"
if [ ! -x "$otp/bin/erl" ]; then
  rm -rf /tmp/otp && mkdir /tmp/otp
  tar -xzf "$(fetch "$OTP_URL")" -C /tmp/otp --strip-components=1
  (cd /tmp/otp &&
    ./configure --prefix="$otp" --with-ssl --disable-dynamic-ssl-lib \
      --without-wx --without-javac --without-odbc --without-jinterface \
      --without-debugger --without-observer --without-et --without-megaco \
      --without-diameter --without-snmp --without-termcap \
      LDFLAGS="-static-libstdc++ -static-libgcc" >/tmp/otp-configure.log &&
    make -j"$(nproc)" >/tmp/otp-make.log 2>&1 &&
    make install >/tmp/otp-install.log 2>&1) || {
    tail -n 60 /tmp/otp-configure.log /tmp/otp-make.log /tmp/otp-install.log 2>/dev/null
    exit 1
  }
fi
export PATH="$otp/bin:$PATH"

# --- build tools
mkdir -p /tools/bin
tar -xzf "$(fetch "$GLEAM_URL")" -C /tools/bin
install -m 755 "$(fetch "$REBAR3_URL")" /tools/bin/rebar3
tar -xzf "$(fetch "$GO_URL")" -C /tools
tar -xJf "$(fetch "$NODE_URL")" -C /tools && mv /tools/node-v* /tools/node
tar -xzf "$(fetch "$NFPM_URL")" -C /tools/bin nfpm
export PATH="/tools/bin:/tools/go/bin:/tools/node/bin:$PATH"
export HOME=/tmp/home GOPATH=/cache/gopath GOCACHE=/cache/gocache npm_config_cache=/cache/npm
mkdir -p "$HOME"
# Compile the companion for musl so the relocated tree needs no Rust runtime.
export CARGO_HOME=/cache/cargo RUSTUP_HOME=/cache/rustup
export PATH="$CARGO_HOME/bin:$PATH"
if [ ! -x "$CARGO_HOME/bin/rustup" ]; then
  install -m 755 "$(fetch "$RUSTUP_URL")" /tmp/rustup-init
  /tmp/rustup-init -y --no-modify-path --default-toolchain none
fi
# wasm32 builds the web client's pairing bindings.
rustup toolchain install "$RUST_VERSION" --profile minimal --target "$IROH_TARGET" --target wasm32-unknown-unknown

mkdir -p /work/src && tar -xf /work/src.tar -C /work/src
cd /work/src

# --- the install tree, identical for the AppImage and the packages:
#   bin/albedo (CLI), bin/rg, bin/albedo-daemon (sets PATH, runs the shipment)
#   lib/albedo/ (the sealed daemon shipment), erlang/, python/, web/
# bin/albedo-daemon beside lib/albedo/albedo is the layout the CLI looks for a
# build seal in, so packaged installs boot from a standby.
tree=/work/tree
rm -rf "$tree" && mkdir -p "$tree/bin" "$tree/lib"

(cd apps/albedo && gleam export erlang-shipment) >/tmp/gleam.log 2>&1 || {
  tail -n 60 /tmp/gleam.log
  exit 1
}
cp -RL apps/albedo/build/erlang-shipment "$tree/lib/albedo"
rm -f "$tree/lib/albedo/albedo/priv/python/package.nix"
install -m 755 /work/release/albedo-daemon "$tree/bin/albedo-daemon"
# The opt-in iMessage helper owns its SDK dependencies and Node runtime.
mkdir -p "$tree/lib/photon"
cp tools/photon/{package.json,package-lock.json,bridge.mjs,markdown.mjs,normalize-heic.py,normalize-photo.js,spectrum.mjs,albedo-photon} "$tree/lib/photon/"
npm ci --prefix "$tree/lib/photon" --omit=dev --ignore-scripts --no-audit --no-fund
install -m 755 /tools/node/bin/node "$tree/lib/photon/node"
install -m 644 /tools/node/LICENSE "$tree/lib/photon/LICENSE.node"
cp -L "$(gcc -print-file-name=libstdc++.so.6)" "$(gcc -print-file-name=libgcc_s.so.1)" "$(gcc -print-file-name=libz.so.1)" "$tree/lib/photon/"
cat >"$tree/bin/albedo-photon" <<'EOF'
#!/bin/sh
root="$(dirname "$(readlink -f "$0")")/../lib/photon"
PATH="$root/../../python/bin:$PATH" LD_LIBRARY_PATH="$root${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" exec "$root/node" "$root/albedo-photon" "$@"
EOF
chmod +x "$tree/bin/albedo-photon"

mkdir -p "$tree/erlang/lib/erlang/lib"
cp -R "$otp/lib/erlang/bin" "$otp/lib/erlang/releases" "$tree/erlang/lib/erlang/"
cp -R "$otp"/lib/erlang/erts-* "$tree/erlang/lib/erlang/"
for a in $OTP_APPS; do
  for d in "$otp"/lib/erlang/lib/"$a"-*; do
    mkdir -p "$tree/erlang/lib/erlang/lib/$(basename "$d")"
    for sub in ebin priv; do
      [ -d "$d/$sub" ] && cp -R "$d/$sub" "$tree/erlang/lib/erlang/lib/$(basename "$d")/"
    done
  done
done
rm -rf "$tree"/erlang/lib/erlang/erts-*/{include,lib,src,doc,man}
# OTP's erl finds its root from its own location (find_rootdir), so the moved
# tree runs from wherever it is installed or mounted.

tar -xzf "$(fetch "$PYTHON_URL")" -C "$tree"
py="$tree/python/lib/python3.14"
rm -rf "$py"/{test,idlelib,tkinter,turtledemo,ensurepip} "$py"/config-3.14-* \
  "$tree"/python/lib/{tcl,tk,itcl,thread}* "$py"/lib-dynload/_tkinter*
find "$py" -name tests -type d -prune -exec rm -rf {} +

# Install the same locked dependencies as SSH and Nix kernels into the
# relocatable interpreter that all four non-Nix package formats carry.
curl -fsSL --retry 3 https://github.com/astral-sh/uv/releases/latest/download/uv-x86_64-unknown-linux-musl.tar.gz |
  tar -xzOf - uv-x86_64-unknown-linux-musl/uv >/tools/bin/uv
chmod +x /tools/bin/uv
uv export --project python --locked --no-dev --no-emit-project --python "$tree/python/bin/python3" --output-file /tmp/kernel-requirements.txt >/dev/null
uv pip install --system --python "$tree/python/bin/python3" --require-hashes --no-deps -r /tmp/kernel-requirements.txt

# The Photon converter imports its private wheels from beside its script.
uv pip install --python "$tree/python/bin/python3" --target "$tree/lib/photon" \
  --only-binary :all: --require-hashes --no-deps -r tools/photon/linux-requirements.txt
LD_LIBRARY_PATH="$tree/lib/photon" "$tree/python/bin/python3" -Es "$tree/lib/photon/normalize-heic.py" \
  e2e/fixtures/photon/rotated.heic /tmp/photon-rotated.jpg

cargo +"$RUST_VERSION" build --release --locked --manifest-path native/iroh/Cargo.toml \
  --target "$IROH_TARGET" --target-dir /cache/iroh-target --bin albedo-iroh
install -m 755 "/cache/iroh-target/$IROH_TARGET/release/albedo-iroh" "$tree/bin/albedo-iroh"

CGO_ENABLED=0 go -C cli build -trimpath -ldflags "-s -w" -o "$tree/bin/" ./cmd/albedo...

# The web client's pairing bindings. wasm-bindgen's CLI must be the version
# Cargo.lock pins for the crate, so it is read from there. Naming the output in
# ALBEDO_IROH_WEB makes the web build fail without the bindings instead of
# shipping a client that cannot pair from a static host.
WASM_BINDGEN_VERSION="$(sed -n '/^name = "wasm-bindgen"$/{n;s/^version = "\(.*\)"$/\1/p;}' native/iroh/Cargo.lock)"
test -n "$WASM_BINDGEN_VERSION"
if [ "$(wasm-bindgen --version 2>/dev/null)" != "wasm-bindgen $WASM_BINDGEN_VERSION" ]; then
  cargo +"$RUST_VERSION" install --locked --force --version "$WASM_BINDGEN_VERSION" wasm-bindgen-cli
fi
rm -rf /tmp/iroh-web
RUSTUP_TOOLCHAIN="$RUST_VERSION" CARGO_TARGET_DIR=/cache/iroh-target bash native/iroh/build-web.sh /tmp/iroh-web
export ALBEDO_IROH_WEB=/tmp/iroh-web
(cd web && npm ci --no-audit --no-fund >/tmp/npm.log 2>&1 && npm run build >>/tmp/npm.log 2>&1) ||
  {
    tail -n 40 /tmp/npm.log
    exit 1
  }
cp -R web/dist "$tree/web"
compgen -G "$tree/web/assets/albedo_iroh_bg-*.wasm" >/dev/null || {
  echo "the web client was built without its pairing bindings"
  exit 1
}
tar -xzf "$(fetch "$RG_URL")" -C /tmp && cp /tmp/ripgrep-*/rg "$tree/bin/rg"

# Installed and mounted trees are read-only: compile Python once, hash-checked
# because packaging may reset mtimes. Then seal the daemon app, last, since
# sealing hashes the finished tree.
"$tree/python/bin/python3" -m compileall -q -j0 --invalidation-mode checked-hash \
  "$py" "$tree/lib/albedo/albedo/priv/python" >/dev/null || true
ALBEDO_BUILD_APP="$tree/lib/albedo/albedo" erl +S 2:2 -pa "$tree"/lib/albedo/*/ebin -noshell \
  -eval 'application:ensure_all_started(crypto), {ok, nil} = albedo@lifecycle@build_identity:seal_build(unicode:characters_to_binary(os:getenv("ALBEDO_BUILD_APP"))), halt().'
test -s "$tree/lib/albedo/albedo/.build-digest-v2"

# --- every bundled ELF may need only glibc, or a library the tree itself ships
bundled_libs="$(find "$tree" -name '*.so*' -printf '%f\n' | sort -u)"
bad="$(find "$tree" -type f -exec sh -c 'file -b "$1" | grep -q "^ELF" && readelf -d "$1" 2>/dev/null |
  sed -n "s/.*Shared library: \[\(.*\)\]/\1/p" | sed "s|.*/||" |
  grep -vE "^(libc|libm|libmvec|libdl|libpthread|librt|libutil|ld-linux-x86-64)\.so" |
  grep -vxF "$2" | sed "s|^|$1: |"' _ {} "$bundled_libs" \;)"
if [ -n "$bad" ]; then
  echo "bundled binaries need host libraries beyond glibc:"
  echo "$bad"
  exit 1
fi

# --- AppImage: the tree plus AppRun, desktop entry and icon
app=/work/AppDir
rm -rf "$app" && cp -a "$tree" "$app"
sed "s|@VERSION@|$ALBEDO_VERSION|" /work/release/appimage/AppRun >"$app/AppRun"
chmod 755 "$app/AppRun"
cp /work/release/appimage/albedo.desktop /work/release/appimage/albedo.svg "$app/"
ln -s albedo.svg "$app/.DirIcon"
out="/out/$ALBEDO_VERSION"
rm -rf "$out" && mkdir -p "$out"
target="$out/albedo-$ALBEDO_VERSION-x86_64.AppImage"
mksquashfs "$app" /tmp/payload.squashfs -root-owned -noappend -comp zstd \
  -Xcompression-level 19 -b 1M -quiet -no-progress
cat "$(fetch "$RUNTIME_URL")" /tmp/payload.squashfs >"$target.part"
chmod 755 "$target.part" && mv "$target.part" "$target"

# --- deb, rpm and Arch packages: the tree under /usr/lib/albedo
maintainer="${PACKAGE_MAINTAINER:-nekomimi.pet <meowskulls@nekomimi.pet>}"
sed -e "s|@VERSION@|$ALBEDO_VERSION|" -e "s|@MAINTAINER@|$maintainer|" \
  -e "s|@TREE@|$tree|" -e "s|@LAUNCHER@|/work/release/packages/albedo|" \
  -e "s|@RESTART_WEB@|/work/release/packages/restart-web.sh|" \
  /work/release/packages/nfpm.yaml >/tmp/nfpm.yaml
for packager in deb rpm archlinux; do
  nfpm package --config /tmp/nfpm.yaml --packager "$packager" --target "$out/" >/dev/null
done
du -h "$out"/*
