#!/usr/bin/env bash
#
# build.sh — build + .deb packaging of RustingStrata (Vulkan) for MI50-on-RPi5.
#
# Usage:
#   ./build.sh              build (x86 -> arm64 cross by default; native on aarch64)
#   ./build.sh --deb        build + assemble rustingstrata-vulkan_<ver>_arm64.deb
#   ./build.sh --clean      remove build artifacts (build/sysroot is kept)
#
# Options:
#   --tag REF       tag to build (default: latest release)
#   --print-latest  resolve the latest release tag, print it, exit
#   --native        force a native build
#   --jobs N        parallelism (default: half of the cores, keeps the machine usable)
#   --out DIR       artifact directory (default: build/out)
#   --reuse         reuse an existing clone (skip fetch)
#
# Env: REF, REPO, VER, SYSROOT, CPU, DEB_KEYRING_DIR
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$HERE/build"
SYSROOT_DIR="${SYSROOT:-$HERE/build/sysroot}"

REF="${REF:-latest}"
NATIVE=0
DEB=0
CLEAN=0
REUSE=0
PRINT_LATEST=0
JOBS=""
OUT_DIR_OPT=""

die()  { echo "error: $*" >&2; exit 1; }
note() { echo "==> $*"; }

usage() { awk 'NR<3{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "${BASH_SOURCE[0]}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --deb)          DEB=1 ;;
    --native)       NATIVE=1 ;;
    --clean)        CLEAN=1 ;;
    --reuse)        REUSE=1 ;;
    --print-latest) PRINT_LATEST=1 ;;
    --tag)          REF="${2:?--tag needs REF}"; shift ;;
    --jobs)         JOBS="${2:?--jobs needs N}"; shift ;;
    --out)          OUT_DIR_OPT="${2:?--out needs DIR}"; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

REPO="${REPO:-https://github.com/RustingStudio/RustingStrata}"
DOCS_URL="https://github.com/kotowski-app/rustingstrata-vulkan-rpi5-mi50"
SRC="$BUILD_DIR/src"
OUT_DIR="$BUILD_DIR/out"
PKG="rustingstrata-vulkan"
BIN=rustingstrata
[ -n "$OUT_DIR_OPT" ] && OUT_DIR="$OUT_DIR_OPT"

if [ "$CLEAN" = 1 ]; then
  rm -rf "$SRC" "$OUT_DIR"
  note "cleaned build artifacts (sysroot kept: rm -rf $SYSROOT_DIR to drop it)"
  exit 0
fi

resolve_latest_tag() {
  curl -fsSL "https://api.github.com/repos/${REPO#https://github.com/}/releases/latest" \
    | sed -n 's/.*"tag_name": "\([^"]*\)".*/\1/p' | head -1
}

if [ "$PRINT_LATEST" = 1 ]; then
  TAG="$(resolve_latest_tag)"
  [ -n "$TAG" ] || die "could not resolve the latest release tag (GitHub API reachable?)"
  echo "$TAG"
  exit 0
fi

if [ "$REF" = "latest" ]; then
  REF="$(resolve_latest_tag)"
  [ -n "$REF" ] || die "could not resolve the latest release tag; pin explicitly: REF=v1.8.2 ./build.sh"
  note "tracking latest release: $REF"
fi

CROSS=1
[ "$(uname -m)" = "aarch64" ] && CROSS=0
[ "$NATIVE" = 1 ] && CROSS=0

if [ "$CROSS" = 1 ]; then ARCH=arm64; else ARCH="$(dpkg --print-architecture)"; fi

# Pi 5 = Cortex-A76 (ARMv8.2-A); CPU=<t> overrides, CPU= disables
if [ -z "${CPU+x}" ]; then
  if [ "$CROSS" = 1 ]; then CPU=cortex-a76; else CPU=native; fi
fi

note "preflight ($([ "$CROSS" = 1 ] && echo "cross: x86 -> arm64" || echo "native"))"
for t in git cargo file; do
  command -v "$t" >/dev/null 2>&1 || die "$t not found — sudo apt install $t"
done
if [ "$CROSS" = 1 ]; then
  command -v rustup >/dev/null 2>&1 || die "rustup not found — https://rustup.rs"
  rustup target list --installed 2>/dev/null | grep -qx aarch64-unknown-linux-gnu \
    || die "aarch64 target missing — rustup target add aarch64-unknown-linux-gnu"
  command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 \
    || die "cross linker not found — sudo apt install gcc-aarch64-linux-gnu"
  [ -e /usr/aarch64-linux-gnu/lib/libc.so ] \
    || die "cross libc not found — sudo apt install libc6-dev-arm64-cross"
  command -v mmdebstrap >/dev/null 2>&1 \
    || die "mmdebstrap not found (needed for the arm64 sysroot) — sudo apt install mmdebstrap"
fi

VER="${VER:-${REF#v}}"

if [ "$DEB" = 1 ]; then
  command -v dpkg-deb >/dev/null 2>&1 || die "dpkg-deb not found"
  case "$VER" in
    [0-9]*) ;;
    *) die "--deb needs a version starting with a digit: a release tag (v1.8.8), or REF=<branch> with VER=1.8.8-pr562" ;;
  esac
fi

if [ "$REUSE" = 1 ] && [ -d "$SRC/.git" ]; then
  note "reusing existing clone: $SRC"
else
  note "cloning $REPO @ $REF (shallow)"
  rm -rf "$SRC"
  mkdir -p "$BUILD_DIR"
  git clone --depth 1 --branch "$REF" "$REPO" "$SRC"
fi
note "source: $REF @ $(git -C "$SRC" rev-parse --short HEAD)"

# upstream ships .cargo/config.toml with a local-dev target-cpu=native; ours governs
rm -rf "$SRC/.cargo"

RUSTFLAGS_STR=""
[ -n "$CPU" ] && RUSTFLAGS_STR="-C target-cpu=$CPU"

if [ "$CROSS" = 1 ]; then
  if [ -d "$SYSROOT_DIR/usr" ]; then
    note "reusing sysroot: $SYSROOT_DIR"
  else
    note "creating arm64 trixie sysroot (mmdebstrap; first time only)"
    # host lacks Debian archive keys; vendored trixie keys (initial apt-get only)
    KEYRING_ARGS=()
    DEB_KEYRING_DIR="${DEB_KEYRING_DIR:-$HERE/debkeys}"
    [ -d "$DEB_KEYRING_DIR" ] && KEYRING_ARGS=( "--keyring=$DEB_KEYRING_DIR" )
    sudo mmdebstrap --architectures=arm64 \
      --include=libc6-dev,libvulkan-dev \
      --components=main \
      "${KEYRING_ARGS[@]}" \
      trixie "$SYSROOT_DIR"
  fi
  [ -d "$SYSROOT_DIR/usr" ] || die "sysroot creation failed ($SYSROOT_DIR)"
  # link against trixie target libs; --sysroot makes ld resolve the absolute paths
  # inside Debian's libc linker scripts (they only exist in a real arm64 rootfs)
  RUSTFLAGS_STR="${RUSTFLAGS_STR:+$RUSTFLAGS_STR }-L native=$SYSROOT_DIR/usr/lib/aarch64-linux-gnu -C link-args=--sysroot=$SYSROOT_DIR"
  BIN_PATH="$SRC/target/aarch64-unknown-linux-gnu/release/$BIN"
  CARGO=( cargo build --release --target aarch64-unknown-linux-gnu )
else
  BIN_PATH="$SRC/target/release/$BIN"
  CARGO=( cargo build --release )
fi

if [ -z "$JOBS" ]; then
  NPROC=$(nproc)
  JOBS=$(( NPROC / 2 )); [ "$JOBS" -lt 1 ] && JOBS=1
fi
note "building (-j$JOBS${CPU:+, target-cpu=$CPU})"
CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc \
RUSTFLAGS="$RUSTFLAGS_STR" \
"${CARGO[@]}" --jobs "$JOBS" --manifest-path "$SRC/Cargo.toml"

# verified against v1.8.2: [[bin]] rustingstrata; no [features] — default build includes Vulkan
[ -f "$BIN_PATH" ] || die "binary $BIN not found at $BIN_PATH — upstream layout/feature set differs (check Cargo.toml [[bin]]/features)"
if [ "$CROSS" = 1 ]; then
  file "$BIN_PATH" | grep -q "ARM aarch64" || die "built binary is not arm64: $(file "$BIN_PATH")"
fi

note "staging to $OUT_DIR"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/stage"
install -D -m 0755 "$BIN_PATH" "$OUT_DIR/stage/usr/bin/$BIN"
install -D -m 0644 "$HERE/rustingstrata.service" "$OUT_DIR/stage/lib/systemd/system/rustingstrata.service"
install -D -m 0644 "$HERE/rustingstrata.sysusers" "$OUT_DIR/stage/usr/lib/sysusers.d/rustingstrata.conf"
install -D -m 0644 "$HERE/models.toml"           "$OUT_DIR/stage/etc/rustingstrata/models.toml"
# upstream license: distributed copies must carry the license + attribution
install -D -m 0644 "$SRC/LICENSE.md"             "$OUT_DIR/stage/usr/share/doc/$PKG/LICENSE.md"
install -D -m 0644 "$SRC/LICENSE.md"             "$OUT_DIR/stage/usr/share/doc/$PKG/copyright"

echo "$REF"  > "$OUT_DIR/VERSION"
git -C "$SRC" rev-parse HEAD > "$OUT_DIR/COMMIT"
tar -C "$OUT_DIR/stage" -czf "$OUT_DIR/${PKG}_${VER}_${ARCH}.tar.gz" usr etc lib

if [ "$DEB" = 1 ]; then
  note "assembling deb"
  DEBDIR="$OUT_DIR/deb"
  rm -rf "$DEBDIR"; cp -a "$OUT_DIR/stage" "$DEBDIR"
  mkdir -p "$DEBDIR/DEBIAN"

  # Vulkan is dlopen'd (no DT_NEEDED), so deps are explicit; assert DT_NEEDED stays covered
  READELF=readelf
  [ "$CROSS" = 1 ] && READELF=aarch64-linux-gnu-readelf
  for lib in $("$READELF" -d "$DEBDIR/usr/bin/$BIN" \
                 | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | sort -u); do
    case "$lib" in
      libgcc_s.so.1|libm.so.6|libc.so.6|ld-linux-aarch64.so.1|ld-linux.so.2) ;;
      *) die "unexpected DT_NEEDED $lib in $BIN — update the explicit Depends" ;;
    esac
  done
  DEPS="libc6, libgcc-s1, libvulkan1"

  DEBVER="$VER"
  case "$DEBVER" in *-*) ;; *) DEBVER="$VER-1" ;; esac

  cat > "$DEBDIR/DEBIAN/control" <<EOF
Package: $PKG
Version: $DEBVER
Architecture: $ARCH
Maintainer: Kotowski <323534251+kotowski-app@users.noreply.github.com>
Depends: $DEPS, systemd
Section: science
Priority: optional
Homepage: $DOCS_URL
Description: Vulkan RustingStrata engine ($ARCH build)
 Uses RustingStrata by Vasyl Trefilov.
 Docs: $DOCS_URL
EOF
  echo "/etc/rustingstrata/models.toml" > "$DEBDIR/DEBIAN/conffiles"
  cat > "$DEBDIR/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
systemd-sysusers /usr/lib/sysusers.d/rustingstrata.conf || systemd-sysusers
install -d -m 0755 -o rustingstrata -g rustingstrata /var/lib/rustingstrata
if [ -d /run/systemd/system ]; then
  systemctl daemon-reload || true
  deb-systemd-invoke try-restart rustingstrata.service >/dev/null || true
fi
EOF
  cat > "$DEBDIR/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e
case "$1" in
  remove|deconfigure|failed-upgrade)
    if [ -d /run/systemd/system ]; then
      systemctl disable --now rustingstrata.service 2>/dev/null || true
    fi
    ;;
esac
EOF
  cat > "$DEBDIR/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
case "$1" in
  remove|purge|disappear)
    if [ -d /run/systemd/system ]; then
      systemctl daemon-reload 2>/dev/null || true
    fi
    ;;
esac
if [ "$1" = "purge" ]; then
  [ -L /var/lib/rustingstrata/models ] && rm -f /var/lib/rustingstrata/models
  rmdir --ignore-fail-on-non-empty /var/lib/rustingstrata 2>/dev/null || true
  rmdir --ignore-fail-on-non-empty /etc/rustingstrata 2>/dev/null || true
fi
EOF
  chmod 0755 "$DEBDIR/DEBIAN/postinst" "$DEBDIR/DEBIAN/prerm" "$DEBDIR/DEBIAN/postrm"

  DEBNAME="${PKG}_${DEBVER}_${ARCH}.deb"
  dpkg-deb --build --root-owner-group "$DEBDIR" "$OUT_DIR/$DEBNAME"
  note "deb built: $OUT_DIR/$DEBNAME"
fi

( cd "$OUT_DIR" && sha256sum VERSION COMMIT "${PKG}_${VER}_${ARCH}.tar.gz" \
    $( [ "$DEB" = 1 ] && echo "$DEBNAME" ) > SHA256SUMS )

cat <<EOF

Build complete.
  Source:  $REF @ $(git -C "$SRC" rev-parse --short HEAD)
  Out:     $OUT_DIR
    stage/                                (usr/, etc/, lib/systemd/)
    ${PKG}_${VER}_${ARCH}.tar.gz  (manual-install tarball)
$( [ "$DEB" = 1 ] && echo "    $DEBNAME   (install: sudo apt install ./<deb>)" )
    VERSION, COMMIT, SHA256SUMS

  Next: copy to the target machine; install: sudo apt install ./rustingstrata-vulkan_<ver>_<arch>.deb
EOF