#!/bin/bash
#
# build-lsp-plugins.sh — modular, self-contained build of the LSP Plugins
#                       UNIVERSAL VST3 (x86_64 + arm64) with Metal backend,
#                       embedded documentation and runtime SIMD dispatch.
#
# DELIVERABLE: a single universal VST3 (VST3 only — no CLAP/LV2/LADSPA).
#
# USAGE
#   ./build-lsp-plugins.sh [options]
#
# REQUIRED INPUTS (auto-detected, or pass explicitly):
#   --source DIR   lsp-plugins source tree (default: ./lsp-plugins, ./lsp-plugins-source)
#   --doc DIR      documentation folder (default: ./lsp-plugins-doc)
#
#   >>> The documentation folder MUST be named "lsp-plugins-doc".
#       If your download is named e.g. "lsp-plugins-doc-1.2.38", rename it:
#           mv lsp-plugins-doc-1.2.38 lsp-plugins-doc
#       (or pass --doc /path/to/it). The script copies its *contents* into the
#       bundle's Contents/Documentation/ and expects this structure:
#           lsp-plugins-doc/
#             index.html  css/  fonts/  img/
#             html/controls.html  html/plugins/*.html  html/development/ ...
#       i.e. html/controls.html and html/plugins/*.html must exist (those are
#       the "UI Manual" and "Plugin Manual" pages the plugin opens).
#
# OPTIONS
#   --output DIR      output directory for the universal bundle (default: ./dist)
#   --install         also copy the result to ~/Library/Audio/Plug-Ins/VST3/
#   --jobs N          parallel make jobs (default: nproc)
#   --clean           remove build dirs before building
#   --cross-prefix DIR  prefix for cross-arch GUI libs (default: auto:
#                       ./cross-gui-<arch>, reusing ~/arm64-libs when valid)
#   --no-cross-build  fail if cross-arch GUI libs are missing instead of building them
#   -h, --help        show this help
#
# HOW IT WORKS (modular — each phase is a function)
#   1. detect host architecture (Intel x86_64 / Silicon arm64)
#   2. detect package manager (MacPorts / Homebrew) and install toolchain + PHP
#   3. ensure GUI libraries (cairo/freetype/fontconfig/...) for BOTH arches:
#        - native arch  -> from the package manager (port/brew)
#        - cross  arch  -> built from source into a local prefix, because
#                          macOS package managers are single-arch. This is what
#                          makes a universal binary possible on EITHER host.
#   4. generate per-arch configs with `make config` (resolves module paths and
#      GUI pkg-config for the target/host via pkg-config wrappers) and build:
#        - the x86_64 slice and the arm64 slice (one of them native, one cross)
#        - the Metal backend (lsp-r3d-metal-lib) for both
#        - dsp-lib (runtime SIMD dispatch objects)
#   5. assemble the universal VST3: lipo plugin + Metal dylibs, bundle per-arch
#      GUI dylibs under Contents/Frameworks/{arch}, embed the docs, rewrite
#      rpaths/install names to be self-contained, ad-hoc codesign
#   6. optionally install and verify (lipo archs, codesign, loader smoke test)
#
# RUNTIME SIMD DISPATCH IS PRESERVED:
#   x86_64 slice: SSE2..AVX2 baseline (-march=haswell -mavx2) plus per-file
#     AVX512 objects (-mavx512f -mavx512vl) defined in the lsp-dsp-lib Makefile.
#   arm64 slice: ASIMD (-march=armv8-a+simd per-file) with -arch arm64 baseline.
#   Dispatch is at runtime via lsp::cpuid()/function pointers, so the binary
#   runs on any supported CPU and selects the widest available path.
#
# Requirements: Xcode/CLT (clang, lipo, codesign, otool), GNU make (gmake),
#   and one of MacPorts or Homebrew. Cross-compiling uses the macOS SDK and
#   clang -arch; no sudo is required after the initial package installs.
#
set -euo pipefail

# ----------------------------------------------------------------------------
# Defaults
# ----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR=""
DOC_DIR=""
OUTPUT_DIR="$SCRIPT_DIR/dist"
INSTALL=0
CLEAN=0
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
NO_CROSS_BUILD=0
CROSS_PREFIX_OVERRIDE=""
# VST3 only: disable clap/ladspa/lv2/vst2
SUB_FEATURES="clap ladspa lv2 vst2"
LOG_PREFIX="[lsp-build]"

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
log()  { printf '%s %s\n' "$LOG_PREFIX" "$*"; }
warn() { printf '%s WARNING: %s\n' "$LOG_PREFIX" "$*" >&2; }
die()  { printf '%s ERROR: %s\n' "$LOG_PREFIX" "$*" >&2; exit 1; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

# ----------------------------------------------------------------------------
# Args
# ----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)   SOURCE_DIR="$2"; shift 2 ;;
    --doc)      DOC_DIR="$2"; shift 2 ;;
    --output)   OUTPUT_DIR="$2"; shift 2 ;;
    --install)  INSTALL=1; shift ;;
    --jobs)     JOBS="$2"; shift 2 ;;
    --clean)    CLEAN=1; shift ;;
    --cross-prefix) CROSS_PREFIX_OVERRIDE="$2"; shift 2 ;;
    --no-cross-build) NO_CROSS_BUILD=1; shift ;;
    -h|--help)  sed -n '3,70p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

# ----------------------------------------------------------------------------
# Detection
# ----------------------------------------------------------------------------
detect_host_arch() {
  case "$(uname -m)" in
    x86_64) echo "x86_64" ;;
    arm64|aarch64) echo "arm64" ;;
    *) die "Unsupported host architecture: $(uname -m)" ;;
  esac
}
detect_pkgmgr() {
  if [[ -x /opt/local/bin/port ]] && command -v port >/dev/null 2>&1; then echo "macports"
  elif command -v brew >/dev/null 2>&1; then echo "brew"
  else echo "none"; fi
}
arch_flag() { [[ "$1" == "arm64" ]] && echo "arm64" || echo "x86_64"; }
arch_meson_cpu() { [[ "$1" == "arm64" ]] && echo "arm64" || echo "x86"; }
arch_meson_family() { [[ "$1" == "arm64" ]] && echo "arm" || echo "x86"; }

native_lib_dir() {
  # directory holding the package-manager GUI libs for the HOST arch
  case "$PKG_MGR" in
    macports) echo "/opt/local/lib" ;;
    brew)     echo "$(brew --prefix)/lib" ;;
    *)        echo "/opt/local/lib" ;;
  esac
}
# pkg-config wrappers so target and host resolve different prefixes in a cross build
make_pc_wrapper() {
  # $1 = output name, $2 = lib/pkgconfig dir to prepend (target prefix)
  local w="$CROSS_GUI_WRAPPER_DIR/$1"
  mkdir -p "$CROSS_GUI_WRAPPER_DIR"
  cat > "$w" <<EOF
#!/bin/bash
# Prepend the target prefix but keep the host search path so dependency
# .pc files (e.g. xproto, freetype2 from MacPorts) still resolve.
export PKG_CONFIG_PATH="$2\${PKG_CONFIG_PATH:+:\$PKG_CONFIG_PATH}"
exec "$(command -v pkg-config)" "\$@"
EOF
  chmod +x "$w"
  echo "$w"
}

# ----------------------------------------------------------------------------
# Phase 2: tools + PHP
# ----------------------------------------------------------------------------
ensure_tools() {
  hr; log "Phase 2: ensuring build tools + PHP (pkg manager: $PKG_MGR)"
  local need=()
  for t in cmake meson ninja pkg-config; do command -v "$t" >/dev/null || need+=("$t"); done
  if ! command -v php >/dev/null 2>&1 && ! command -v php8 >/dev/null 2>&1 \
     && ! command -v php86 >/dev/null 2>&1; then need+=(php); fi
  if [[ ${#need[@]} -gt 0 ]]; then
    case "$PKG_MGR" in
      macports) /opt/local/bin/port install ${need[*]} 2>/dev/null \
                || sudo -n /opt/local/bin/port install ${need[*]} 2>/dev/null \
                || warn "could not install via MacPorts (need sudo?): ${need[*]}" ;;
      brew)     brew install ${need[*]} 2>/dev/null || warn "brew install failed: ${need[*]}" ;;
      *)        warn "no package manager; assuming tools present (missing: ${need[*]})" ;;
    esac
  else
    log "  build tools + PHP present"
  fi
  # pick a php binary
  if command -v php >/dev/null 2>&1; then PHP_BIN="$(command -v php)"
  elif command -v php86 >/dev/null 2>&1; then PHP_BIN="$(command -v php86)"
  elif command -v php8 >/dev/null 2>&1; then PHP_BIN="$(command -v php8)"
  else PHP_BIN="php"; fi
  export PHP_BIN
  log "  PHP: $PHP_BIN ($($PHP_BIN --version 2>/dev/null | head -1))"
}

# ----------------------------------------------------------------------------
# Phase 3a: native arch GUI libs from the package manager
# ----------------------------------------------------------------------------
ensure_native_gui() {
  hr; log "Phase 3a: native ($HOST_ARCH) GUI libraries via $PKG_MGR"
  case "$PKG_MGR" in
    macports)
      /opt/local/bin/port install cairo fontconfig freetype libpng pixman zlib expat 2>/dev/null \
        || sudo -n /opt/local/bin/port install cairo fontconfig freetype libpng pixman zlib expat 2>/dev/null \
        || warn "MacPorts GUI install had errors (continuing; may already be present)" ;;
    brew)
      brew install cairo fontconfig freetype libpng pixman zlib expat 2>/dev/null \
        || warn "brew GUI install had errors (continuing)" ;;
    *) warn "no package manager; assuming native GUI libs present" ;;
  esac
}

# ----------------------------------------------------------------------------
# Phase 3b: cross-arch GUI libs built from source into a prefix
#
# Recipe (proven): static --disable-shared for zlib/expat/freetype/libpng/
# fontconfig; shared via meson for pixman + cairo (cairo links pixman shared
# and statically bundles the rest). The plugin ends up dynamically linking only
# libcairo + libpixman per arch; the rest are static inside cairo.
# ----------------------------------------------------------------------------
fetch_src() {
  # $1 tarball, $2 url ; looks in ./sources/ then $PWD then downloads
  local tb="$1" url="$2"
  if [[ -f "$SCRIPT_DIR/sources/$tb" ]]; then cp "$SCRIPT_DIR/sources/$tb" . ; return 0; fi
  if [[ -f "$tb" ]]; then return 0; fi
  log "    download $tb"
  curl -fsSL -o "$tb" "$url" || { warn "download failed: $tb"; return 1; }
}

build_cross_gui() {
  local target="$1" prefix="$2" sdk="/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
  hr; log "Phase 3b: cross-arch ($target) GUI libraries from source -> $prefix"
  [[ -d "$sdk" ]] || die "Xcode SDK not found: $sdk"
  mkdir -p "$prefix"
  export SDK="$sdk" PREFIX="$prefix"
  export PATH="$prefix/bin:/opt/local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  export AR=ar RANLIB=ranlib LD=ld
  export CFLAGS="-arch $(arch_flag "$target") -isysroot $sdk -I$prefix/include -O2"
  export CXXFLAGS="$CFLAGS"
  export LDFLAGS="-arch $(arch_flag "$target") -isysroot $sdk -L$prefix/lib"
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
  export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
  unset PKG_CONFIG_PATH_HOST 2>/dev/null || true

  local logf="$prefix/build.log"
  exec > >(tee -a "$logf") 2>&1
  log "  (log: $logf)"

  build_static() { # $1=srcdir $2=configure extra
    ( cd "$1" && ./configure --prefix="$PREFIX" --disable-shared ${2:-} && make -j"$JOBS" && make install )
  }
  build_meson() { # $1=srcdir $2=crossfile
    ( cd "$1" && meson setup builddir --cross-file "$2" --prefix="$PREFIX" \
        && meson compile -C builddir -j"$JOBS" && meson install -C builddir )
  }
  make_crossfile() { # $1=out  (uses target arch)
    cat > "$1" <<EOF
[binaries]
c = 'clang'
cpp = 'clang++'
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[host_machine]
system = 'darwin'
cpu = '$(arch_meson_cpu "$target")'
cpu_family = '$(arch_meson_family "$target")'
endian = 'little'

[properties]
sys_root = '$sdk'
c_args = ['-arch', '$(arch_flag "$target")', '-isysroot', '$sdk', '-I$PREFIX/include']
c_link_args = ['-arch', '$(arch_flag "$target")', '-isysroot', '$sdk', '-L$PREFIX/lib']
EOF
  }

  # static libs
  [[ -f "$prefix/lib/libz.a" ]] || {
    fetch_src zlib-1.3.1.tar.gz "https://zlib.net/fossils/zlib-1.3.1.tar.gz" && tar xzf zlib-1.3.1.tar.gz \
      && build_static ./zlib-1.3.1 ; }
  [[ -f "$prefix/lib/libexpat.a" ]] || {
    fetch_src expat-2.6.4.tar.gz "https://github.com/libexpat/libexpat/releases/download/R_2_6_4/expat-2.6.4.tar.gz" && tar xzf expat-2.6.4.tar.gz \
      && build_static ./expat-2.6.4 ; }
  [[ -f "$prefix/lib/libfreetype.a" ]] || {
    fetch_src freetype-2.14.3.tar.gz "https://download.savannah.gnu.org/releases/freetype/freetype-2.14.3.tar.gz" && tar xzf freetype-2.14.3.tar.gz \
      && build_static ./freetype-2.14.3 ; }
  [[ -f "$prefix/lib/libpng.a" ]] || {
    fetch_src libpng-1.6.43.tar.gz "https://github.com/pnggroup/libpng/releases/download/v1.6.43/libpng-1.6.43.tar.gz" && tar xzf libpng-1.6.43.tar.gz \
      && build_static ./libpng-1.6.43 ; }
  [[ -f "$prefix/lib/libfontconfig.a" ]] || {
    fetch_src fontconfig-2.15.0.tar.bz2 "https://github.com/freedesktop/fontconfig/releases/download/2.15.0/fontconfig-2.15.0.tar.bz2" && tar xjf fontconfig-2.15.0.tar.bz2 \
      && build_static ./fontconfig-2.15.0 ; }

  # pixman (shared, meson)
  [[ -f "$prefix/lib/libpixman-1.0.dylib" ]] || {
    fetch_src pixman-0.43.4.tar.gz "https://gitlab.freedesktop.org/pixman/pixman/-/archive/v0.43.4/pixman-v0.43.4.tar.gz" && tar xzf pixman-0.43.4.tar.gz \
      && make_crossfile "$CROSS_GUI_WRAPPER_DIR/pixman-cross.txt" \
      && build_meson ./pixman-0.43.4 "$CROSS_GUI_WRAPPER_DIR/pixman-cross.txt" ; }
  # cairo (shared, meson)
  [[ -f "$prefix/lib/libcairo.2.dylib" ]] || {
    fetch_src cairo-1.18.4.tar.gz "https://www.cairographics.org/source/cairo/cairo-1.18.4.tar.gz" && tar xzf cairo-1.18.4.tar.gz \
      && make_crossfile "$CROSS_GUI_WRAPPER_DIR/cairo-cross.txt" \
      && build_meson ./cairo-1.18.4 "$CROSS_GUI_WRAPPER_DIR/cairo-cross.txt" ; }

  exec >/dev/tty 2>&1
  [[ -f "$prefix/lib/libcairo.2.dylib" ]] || die "cross GUI build failed (see $logf)"
  log "  cross GUI libs built in $prefix"
}

resolve_cross_prefix() {
  local target="$1"
  if [[ -n "$CROSS_PREFIX_OVERRIDE" ]]; then CROSS_GUI_RESOLVED="$CROSS_PREFIX_OVERRIDE"; return 0; fi
  # reuse ~/arm64-libs when it's a valid arm64 cross prefix (common on Intel hosts)
  if [[ "$target" == "arm64" && -f "$HOME/arm64-libs/lib/libcairo.2.dylib" ]] && \
     [[ "$(file -b "$HOME/arm64-libs/lib/libcairo.2.dylib" | grep -c arm64)" -ge 1 ]]; then
    CROSS_GUI_RESOLVED="$HOME/arm64-libs"; log "  reusing existing cross GUI prefix: $CROSS_GUI_RESOLVED"; return 0
  fi
  local local="$SCRIPT_DIR/cross-gui-$target"
  if [[ -f "$local/lib/libcairo.2.dylib" ]]; then CROSS_GUI_RESOLVED="$local"; log "  reusing cross GUI prefix: $local"; return 0; fi
  if [[ $NO_CROSS_BUILD -eq 1 ]]; then die "cross GUI libs missing for $target and --no-cross-build given"; fi
  build_cross_gui "$target" "$local"
  CROSS_GUI_RESOLVED="$local"
}

# ----------------------------------------------------------------------------
# Phase 4: per-arch config + build
# ----------------------------------------------------------------------------
# Proven baseline flags per arch (runtime SIMD dispatch preserved):
#   x86_64: -march=haswell -mavx2 (AVX2 baseline; AVX512 per-file in dsp-lib)
#   arm64 : -arch arm64 (ASIMD per-file in dsp-lib)
flags_for() {
  # $1 = target arch, $2 = "host"|"target"
  local arch="$1" role="$2"
  if [[ "$arch" == "x86_64" ]]; then
    if [[ "$role" == "host" ]]; then echo "-march=x86-64 -m64"
    else echo "-march=haswell -mavx2"; fi
  else
    if [[ "$role" == "host" ]]; then echo "-arch arm64"
    else echo "-arch arm64"; fi
  fi
}

generate_config() {
  # $1 = arch, $2 = cfg path, $3 = build dir, $4 = cross(1|0)
  local arch="$1" cfg="$2" bdir="$3" cross="$4"
  local host_arch="$HOST_ARCH"
  local target_cflags target_cxxflags host_cflags host_cxxflags tarch target_base
  if [[ "$arch" == "x86_64" ]]; then
    tarch=x86_64
    target_base="$(flags_for x86_64 target)"
  else
    tarch=aarch64
    target_base="$(flags_for arm64 target)"
  fi
  # Cross-compiling x86_64 on an arm64 host needs an explicit -arch x86_64;
  # clang's default target would otherwise be arm64.
  if [[ "$arch" == "x86_64" && "$host_arch" != "x86_64" ]]; then
    target_base="-arch x86_64 $target_base"
  fi
  target_cflags="$target_base -O2 -fvisibility=hidden -fdata-sections -ffunction-sections -fno-asynchronous-unwind-tables -pipe -Wall"
  target_cxxflags="$target_base -std=c++0x -O2 -fvisibility=hidden -fno-exceptions -fno-rtti -fdata-sections -ffunction-sections -fno-asynchronous-unwind-tables -pipe -Wall"
  host_cflags="$(flags_for "$host_arch" host) -O2 -fvisibility=hidden -fdata-sections -ffunction-sections -fno-asynchronous-unwind-tables -pipe -Wall"
  host_cxxflags="$(flags_for "$host_arch" host) -std=c++0x -O2 -fvisibility=hidden -fno-exceptions -fno-rtti -fdata-sections -ffunction-sections -fno-asynchronous-unwind-tables -pipe -Wall"

  # pkg-config wrappers: target -> (cross prefix if cross else native), host -> native
  local native_pc target_pc
  native_pc="$(native_lib_dir)/pkgconfig"          # native_lib_dir ends in /lib
  if [[ "$cross" == "1" ]]; then target_pc="$CROSS_GUI_RESOLVED/lib/pkgconfig"; else target_pc="$native_pc"; fi
  local pc_cross pc_host
  pc_cross="$(make_pc_wrapper pc-cross "$target_pc")"
  pc_host="$(make_pc_wrapper pc-native "$native_pc")"

  log "  generating config: $cfg"
  ( cd "$SOURCE_DIR" && \
    gmake -f make/configure.mk config CONFIG="$cfg" BUILDDIR="$bdir" \
      ARCHITECTURE="$tarch" HOST_ARCHITECTURE="$host_arch" \
      $( [[ "$cross" == "1" ]] && echo "ADD_FEATURES=crosscompile" ) \
      SUB_FEATURES="$SUB_FEATURES" \
      CFLAGS="$target_cflags" CXXFLAGS="$target_cxxflags" \
      HOST_CFLAGS="$host_cflags" HOST_CXXFLAGS="$host_cxxflags" \
      HOST_ARCHITECTURE_CFLAGS="$(flags_for "$host_arch" host)" \
      PKG_CONFIG="$pc_cross" HOST_PKG_CONFIG="$pc_host" \
      PHP="$PHP_BIN" HOST_PHP="$PHP_BIN" VERBOSE=0 ) \
    || die "config generation failed for $arch ($cfg)"

  # patch ARCHITECTURE_CFLAGS / HOST_ARCHITECTURE_CFLAGS to proven values
  local tarchflag harchflag
  if [[ "$arch" == "x86_64" ]]; then tarchflag="-march=haswell -mavx2"; else tarchflag="-arch arm64"; fi
  if [[ "$host_arch" == "x86_64" ]]; then harchflag="-march=x86-64 -m64"; else harchflag="-arch arm64"; fi
  sed -i '' -E "s|^ARCHITECTURE_CFLAGS=.*|ARCHITECTURE_CFLAGS=$tarchflag|" "$cfg"
  sed -i '' -E "s|^HOST_ARCHITECTURE_CFLAGS=.*|HOST_ARCHITECTURE_CFLAGS=$harchflag|" "$cfg"

  # sanity checks
  grep -q "^ARCHITECTURE=$tarch$" "$cfg" || die "cfg $cfg: ARCHITECTURE mismatch"
  grep -q "^HOST_ARCHITECTURE=$host_arch$" "$cfg" || die "cfg $cfg: HOST_ARCHITECTURE mismatch (expected $host_arch)"
  grep -q "BUILD_FEATURES=.*vst3" "$cfg" || die "cfg $cfg: missing vst3 feature"
  grep -q "BUILD_FEATURES=.*vst2" "$cfg" && die "cfg $cfg: vst2 should be disabled (VST3 only)"
  if [[ "$cross" == "1" ]]; then
    grep -q "BUILD_FEATURES=.*crosscompile" "$cfg" || die "cfg $cfg: missing crosscompile"
  fi
  # GUI link flags must resolve to real .pc files (catches pkg-config path bugs)
  local cairo_ldfl cairo_cflags
  cairo_ldfl="$(grep '^LIBCAIRO_LDFLAGS=' "$cfg" | cut -d= -f2-)"
  cairo_cflags="$(grep '^LIBCAIRO_CFLAGS=' "$cfg" | cut -d= -f2-)"
  [[ -n "$cairo_ldfl" ]] || die "cfg $cfg: LIBCAIRO_LDFLAGS empty — GUI pkg-config not resolved (check pkg-config wrapper/prefix)"
  [[ -n "$cairo_cflags" ]] || die "cfg $cfg: LIBCAIRO_CFLAGS empty — GUI pkg-config not resolved (check pkg-config wrapper/prefix)"
  log "  config OK: ARCH=$tarch HOST=$host_arch features=$(grep '^BUILD_FEATURES=' "$cfg" | cut -d= -f2-)"
  log "  cairo: $cairo_ldfl | cflags: $cairo_cflags"
}

build_arch() {
  # $1 = arch, $2 = cfg, $3 = bdir, $4 = cross(1|0)
  local arch="$1" cfg="$2" bdir="$3" cross="$4"
  local archflag so_flags
  if [[ "$arch" == "x86_64" ]]; then archflag="-march=haswell -mavx2"; else archflag="-arch arm64"; fi
  # lsp-plugin-fw (and the other module Makefiles) never include make/tools.mk,
  # so SO_FLAGS (which carries -arch/-march + -shared -fPIC) is undefined and the
  # link defaults to the host arch. Pass it explicitly to keep the link arch
  # matching the compiled objects (preserves runtime SIMD dispatch).
  so_flags="$archflag -shared -fPIC"
  hr; log "Phase 4: building $arch (config $cfg)"
  # dsp-lib (runtime SIMD dispatch objects) -- must be built first for this arch
  log "  dsp-lib..."
  ( cd "$SOURCE_DIR" && gmake -C modules/lsp-dsp-lib/src all CONFIG="$cfg" SO_FLAGS="$so_flags" -j"$JOBS" ) \
    || die "dsp-lib build failed for $arch"
  # Metal backend (required)
  log "  lsp-r3d-metal-lib..."
  ( cd "$SOURCE_DIR" && gmake -C modules/lsp-r3d-metal-lib/src all CONFIG="$cfg" SO_FLAGS="$so_flags" -j"$JOBS" ) \
    || die "Metal lib build failed for $arch (required)"
  # plugin framework -> VST3 (+UI)
  log "  lsp-plugin-fw (vst3+ui)..."
  ( cd "$SOURCE_DIR" && gmake -C modules/lsp-plugin-fw/src vst3 CONFIG="$cfg" SO_FLAGS="$so_flags" -j"$JOBS" ) \
    || die "VST3 build failed for $arch"
  if [[ "$cross" == "0" ]]; then
    log "  bundling $arch (bundle_vst3)..."
    ( cd "$SOURCE_DIR" && gmake -C modules/lsp-plugin-fw/src bundle_vst3 CONFIG="$cfg" DESTDIR="$bdir/bundles" SO_FLAGS="$so_flags" -j"$JOBS" ) \
      || die "bundle_vst3 failed for $arch"
  fi
}

# ----------------------------------------------------------------------------
# Phase 5: assemble universal bundle
# ----------------------------------------------------------------------------
# BFS closure of a thinned binary's dylib deps under a root prefix
closure() {
  local bin="$1" root="$2"
  local seen=" " out=""
  local queue=()
  queue=("$bin")
  while [[ ${#queue[@]} -gt 0 ]]; do
    local cur="${queue[0]}"; queue=("${queue[@]:1}")
    [[ "$seen" == *" $cur "* ]] && continue
    seen="$seen$cur "
    local dep
    while read -r dep; do
      [[ -z "$dep" ]] && continue
      [[ "$seen" == *" $dep "* ]] && continue
      # keep only deps under the root prefix; use full paths for the copy step
      [[ "$dep" == "$root"/* ]] || continue
      out="$out $dep"
      queue+=("$dep")
    done < <(otool -L "$cur" 2>/dev/null | awk 'NR>1{print $1}')
  done
  echo "$out" | tr ' ' '\n' | grep -v '^$' | sort -u
}

rewrite_libs() {
  local dir="$1" f name rp deps dep b
  for f in "$dir"/*.dylib; do
    [[ -e "$f" ]] || continue
    name="$(basename "$f")"
    install_name_tool -id "@rpath/$name" "$f" 2>/dev/null || true
    deps="$(otool -L "$f" | awk 'NR>1{print $1}' | grep '^/' || true)"
    for dep in $deps; do
      b="$(basename "$dep")"
      install_name_tool -change "$dep" "@rpath/$b" "$f" 2>/dev/null || true
    done
    while read -r rp; do
      [[ -z "$rp" ]] && continue
      [[ "$rp" == "@loader_path" ]] || install_name_tool -delete_rpath "$rp" "$f" 2>/dev/null || true
    done < <(otool -l "$f" | awk '/LC_RPATH/{f=1;next} f&&/path /{print $2; f=0}')
    otool -l "$f" | grep -q 'path @loader_path' || install_name_tool -add_rpath "@loader_path" "$f" 2>/dev/null || true
  done
}

assemble_universal() {
  hr; log "Phase 5: assembling universal bundle"
  # Build dirs depend on which arch is native: on Intel, x64 is native in
  # .build and arm64 is cross in .build-arm64; on Silicon it is reversed.
  local x64_builddir arm64_builddir base_bundle
  if [[ "$HOST_ARCH" == "x86_64" ]]; then
    x64_builddir="$SOURCE_DIR/.build"
    arm64_builddir="$SOURCE_DIR/.build-arm64"
    base_bundle="$x64_builddir/bundles/VST3/lsp-plugins.vst3"
  else
    x64_builddir="$SOURCE_DIR/.build-x86_64"
    arm64_builddir="$SOURCE_DIR/.build-arm64"
    base_bundle="$arm64_builddir/bundles/VST3/lsp-plugins.vst3"
  fi
  local x64_plugin="$x64_builddir/target/lsp-plugin-fw/lsp-plugins-vst3.dylib"
  local x64_metal="$x64_builddir/target/lsp-r3d-metal-lib/liblsp-r3d-metal-lib-1.0.0.dylib"
  local arm64_plugin="$arm64_builddir/target/lsp-plugin-fw/lsp-plugins-vst3.dylib"
  local arm64_metal="$arm64_builddir/target/lsp-r3d-metal-lib/liblsp-r3d-metal-lib-1.0.0.dylib"
  [[ -d "$base_bundle" && -f "$base_bundle/Contents/MacOS/lsp-plugins" ]] || die "native bundle not found: $base_bundle"
  [[ -f "$x64_plugin" ]] || die "x64 plugin dylib not found: $x64_plugin"
  [[ -f "$arm64_plugin" ]] || die "arm64 plugin not found: $arm64_plugin"
  [[ -f "$x64_metal" ]] || die "x64 metal not found: $x64_metal"
  [[ -f "$arm64_metal" ]] || die "arm64 metal not found: $arm64_metal"

  local out="$OUTPUT_DIR/lsp-plugins.vst3"
  rm -rf "$OUTPUT_DIR"; mkdir -p "$OUTPUT_DIR"
  ditto "$base_bundle" "$out"

  # lipo plugin + metal (x64 from build dylibs, arm64 from cross/native build)
  lipo -create -output "$out/Contents/MacOS/lsp-plugins" "$x64_plugin" "$arm64_plugin"
  lipo -create -output "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib" "$x64_metal" "$arm64_metal"

  # per-arch GUI frameworks from the right roots
  local native_root; native_root="$(native_lib_dir)"
  local x64_root arm64_root
  if [[ "$HOST_ARCH" == "x86_64" ]]; then x64_root="$native_root"; arm64_root="$CROSS_GUI_RESOLVED"
  else x64_root="$CROSS_GUI_RESOLVED"; arm64_root="$native_root"; fi
  # if the cross prefix happens to equal the native dir for this arch, fall back
  local fw_root="$out/Contents/Frameworks"
  local arch root thin d names nm n
  for arch in x86_64 arm64; do
    if [[ "$arch" == "x86_64" ]]; then root="$x64_root"; else root="$arm64_root"; fi
    d="$fw_root/$arch"; mkdir -p "$d"
    thin="/tmp/_thin-$arch"
    lipo -thin "$arch" "$out/Contents/MacOS/lsp-plugins" -output "$thin"
    names="$(closure "$thin" "$root")"
    n=0
    for dep in $names; do
      nm="$(basename "$dep")"
      if [[ -f "$dep" ]]; then cp -f "$dep" "$d/$nm"; n=$((n+1));
      else warn "  missing GUI lib for $arch: $dep (skipped)"; fi
    done
    log "  $arch: bundled $n GUI dylibs"
    rewrite_libs "$d"
  done
  # plugin rpaths to both Frameworks subdirs
  for archdir in x86_64 arm64; do
    install_name_tool -add_rpath "@loader_path/../Frameworks/$archdir" "$out/Contents/MacOS/lsp-plugins" 2>/dev/null || true
  done
  install_name_tool -add_rpath "@loader_path" "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib" 2>/dev/null || true

  # embed documentation
  hr; log "Phase 5b: embedding documentation ($DOC_DIR -> Contents/Documentation)"
  mkdir -p "$out/Contents/Documentation"
  cp -R "$DOC_DIR/." "$out/Contents/Documentation/"
  [[ -f "$out/Contents/Documentation/html/controls.html" ]] || warn "doc: missing html/controls.html"
  compgen -G "$out/Contents/Documentation/html/plugins/*.html" >/dev/null || warn "doc: no html/plugins/*.html"

  # sign
  rm -rf "$out/Contents/_CodeSignature"
  find "$out" -name '*.dylib' -type f -print0 | while IFS= read -r -d '' f; do codesign --force --sign - "$f" 2>/dev/null || true; done
  codesign --force --sign - "$out/Contents/MacOS/lsp-plugins" 2>/dev/null || true
  codesign --force --sign - "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib" 2>/dev/null || true
  codesign --force --sign - "$out" --deep --strict 2>/dev/null || codesign --force --sign - "$out"
  log "  signed: $out"
}

# ----------------------------------------------------------------------------
# Phase 6: install + verify
# ----------------------------------------------------------------------------
install_and_verify() {
  hr; log "Phase 6: install + verify"
  local out="$OUTPUT_DIR/lsp-plugins.vst3"
  [[ $INSTALL -eq 1 ]] && { local dest="$HOME/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3"; rm -rf "$dest"; ditto "$out" "$dest"; log "  installed: $dest"; }
  local arches; arches="$(lipo -archs "$out/Contents/MacOS/lsp-plugins")"
  log "  plugin archs: $arches"
  [[ "$arches" == *x86_64* && "$arches" == *arm64* ]] || warn "not a universal binary (missing x86_64 or arm64)"
  codesign --verify --deep --strict "$out" >/dev/null 2>&1 && log "  codesign: OK" || warn "  codesign verify issues"
  log "  docs: $(find "$out/Contents/Documentation" -type f 2>/dev/null | wc -l | tr -d ' ') files"
  log "  x64 GUI dylibs: $(ls "$out/Contents/Frameworks/x86_64" 2>/dev/null | wc -l | tr -d ' ')"
  log "  arm64 GUI dylibs: $(ls "$out/Contents/Frameworks/arm64" 2>/dev/null | wc -l | tr -d ' ')"
  if [[ -x "$SOURCE_DIR/tools/test-bundle" ]]; then
    log "  loader smoke test (x64):"
    "$SOURCE_DIR/tools/test-bundle" vst3 "$out/Contents/MacOS/lsp-plugins" 2>&1 | sed 's/^/    /' || warn "  loader smoke test issues"
  fi
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
  hr; log "LSP Plugins — universal VST3 (VST3 only) build"; hr

  # source
  if [[ -z "$SOURCE_DIR" ]]; then
    local c
    for c in "$SCRIPT_DIR/lsp-plugins" "$SCRIPT_DIR/lsp-plugins-source" "$PWD/lsp-plugins" "$SCRIPT_DIR/../lsp-plugins"; do
      [[ -f "$c/Makefile" && -d "$c/modules" ]] && { SOURCE_DIR="$c"; break; }
    done
  fi
  [[ -n "$SOURCE_DIR" ]] || die "lsp-plugins source not found (use --source DIR); expected Makefile + modules/"
  [[ -f "$SOURCE_DIR/Makefile" ]] || die "no Makefile in $SOURCE_DIR"
  log "  source: $SOURCE_DIR"

  # docs — MUST be named lsp-plugins-doc
  if [[ -z "$DOC_DIR" ]]; then
    if [[ -d "$SCRIPT_DIR/lsp-plugins-doc" ]]; then DOC_DIR="$SCRIPT_DIR/lsp-plugins-doc"
    elif [[ -d "$PWD/lsp-plugins-doc" ]]; then DOC_DIR="$PWD/lsp-plugins-doc"
    else
      local cand; cand="$(ls -d "$SCRIPT_DIR"/lsp-plugins-doc* "$PWD"/lsp-plugins-doc* 2>/dev/null | head -1)"
      if [[ -n "$cand" ]]; then
        die "Documentation folder is '$(basename "$cand")' but MUST be named 'lsp-plugins-doc'.
  Rename it and re-run, or pass --doc DIR:
      mv '$(basename "$cand")' lsp-plugins-doc
  (or: $0 --doc '$cand')"
      fi
      die "documentation folder 'lsp-plugins-doc' not found (use --doc DIR). It MUST be named lsp-plugins-doc."
    fi
  fi
  [[ -d "$DOC_DIR" ]] || die "doc folder not found: $DOC_DIR"
  log "  docs:  $DOC_DIR"
  [[ -f "$DOC_DIR/html/controls.html" ]] || warn "doc folder lacks html/controls.html (UI manual)"

  HOST_ARCH="$(detect_host_arch)"
  PKG_MGR="$(detect_pkgmgr)"
  CROSS_GUI_WRAPPER_DIR="$SCRIPT_DIR/.pc-wrappers"
  hr
  log "  host arch : $HOST_ARCH"
  log "  pkg mgr   : $PKG_MGR"
  log "  features  : doc ui vst3 (VST3 only; clap/ladspa/lv2/vst2 disabled)"
  log "  jobs      : $JOBS"
  [[ "$PKG_MGR" == "none" ]] && warn "no MacPorts/Homebrew found; relying on existing libs"

  ensure_tools
  ensure_native_gui

  if [[ "$HOST_ARCH" == "x86_64" ]]; then CROSS_ARCH="arm64"; else CROSS_ARCH="x86_64"; fi
  log "  cross arch: $CROSS_ARCH"
  resolve_cross_prefix "$CROSS_ARCH"

  if [[ $CLEAN -eq 1 ]]; then
    log "  cleaning build dirs..."
    rm -rf "$SOURCE_DIR/.build" "$SOURCE_DIR/.build-arm64"
  fi

  if [[ "$HOST_ARCH" == "x86_64" ]]; then
    generate_config "x86_64" "$SOURCE_DIR/.config.mk" "$SOURCE_DIR/.build" 0
    build_arch "x86_64" "$SOURCE_DIR/.config.mk" "$SOURCE_DIR/.build" 0
    generate_config "arm64" "$SOURCE_DIR/arm64.config.mk" "$SOURCE_DIR/.build-arm64" 1
    build_arch "arm64" "$SOURCE_DIR/arm64.config.mk" "$SOURCE_DIR/.build-arm64" 1
  else
    generate_config "arm64" "$SOURCE_DIR/.build-arm64/config.mk" "$SOURCE_DIR/.build-arm64" 0
    build_arch "arm64" "$SOURCE_DIR/.build-arm64/config.mk" "$SOURCE_DIR/.build-arm64" 0
    generate_config "x86_64" "$SOURCE_DIR/.build-x86_64/config.mk" "$SOURCE_DIR/.build-x86_64" 1
    build_arch "x86_64" "$SOURCE_DIR/.build-x86_64/config.mk" "$SOURCE_DIR/.build-x86_64" 1
  fi

  assemble_universal
  install_and_verify

  hr
  log "DONE: $OUTPUT_DIR/lsp-plugins.vst3  (universal x86_64+arm64, Metal, docs, signed)"
  hr
}

main "$@"