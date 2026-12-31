#!/bin/bash
#
# build-lsp-plugins.sh — build a self-contained universal VST3 bundle of
#                       LSP Plugins 1.2.38 (x86_64 + arm64) with the Metal
#                       backend, embedded documentation and runtime SIMD
#                       dispatch (SSE2..AVX-512 on x86_64, ASIMD on arm64).
#
# VST3-only build (no CLAP/LV2/LADSPA/VST2). See --help for options.
#
set -euo pipefail

LOG_PREFIX="[lsp-build]"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SOURCE_DIR=""
DOC_DIR=""
OUTPUT_DIR="$SCRIPT_DIR/dist"
INSTALL=0
CLEAN=0
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
NO_CROSS_BUILD=0
CROSS_PREFIX_OVERRIDE=""
SUB_FEATURES="clap ladspa lv2 vst2"
TMP_WORK=""

HOST_ARCH=""
CROSS_ARCH=""
PKG_MGR="none"
PORT_BIN=""
MACPORTS_PREFIX="/opt/local"
BREW_BIN=""
BREW_PREFIX=""
SDK_PATH=""
MAKE_BIN=""
PKG_CONFIG_BIN=""
PHP_BIN=""
MESON_BIN=""
NINJA_BIN=""
CMAKE_BIN=""
CC_BIN=""
CXX_BIN=""
AR_BIN=""
RANLIB_BIN=""
STRIP_BIN=""
LD_BIN=""
LIPO_BIN=""
OTOOL_BIN=""
INSTALL_NAME_TOOL_BIN=""
CODESIGN_BIN=""
DITTO_BIN=""
PLUTIL_BIN=""
FILE_BIN=""
NM_BIN=""
TAR_BIN=""
CURL_BIN=""
BASE64_BIN=""
SHASUM_BIN=""
XCRUN_BIN=""
GZIP_BIN=""
WRAPPER_DIR="$SCRIPT_DIR/.pc-wrappers"
CACHE_DIR="$SCRIPT_DIR/sources"
PC_NATIVE_WRAPPER=""
PC_CROSS_WRAPPER=""
NATIVE_LIBDIR=""
CROSS_GUI_RESOLVED=""
CROSS_GUI_SOURCE=""      # "explicit", "home", "local" or "built"
VALIDATION_REASON=""
OVERLAY_SHA256="543b041644369a1b4f0edce8a3d8fd03504c71d2a4344af17c4ed5302d3948b9"

log()  { printf '%s %s\n' "$LOG_PREFIX" "$*"; }
warn() { printf '%s WARNING: %s\n' "$LOG_PREFIX" "$*" >&2; }
die()  { printf '%s ERROR: %s\n' "$LOG_PREFIX" "$*" >&2; exit 1; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

cleanup() {
    if [ -n "${TMP_WORK:-}" ] && [ -d "$TMP_WORK" ]; then
        rm -rf "$TMP_WORK"
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage: ./build-lsp-plugins.sh [options]

Builds a self-contained universal (x86_64 + arm64) VST3 bundle of
LSP Plugins 1.2.38 with the Metal backend, bundled GUI libraries,
embedded documentation and ad-hoc code signing.

Required inputs (auto-detected when possible):
  --source DIR         LSP Plugins 1.2.38 source tree. If omitted, searches
                       lsp-plugins/ and lsp-plugins-source/ next to this
                       script, then in the current directory.
  --doc DIR            Documentation folder (default: lsp-plugins-doc/ found
                       next to this script or in the current directory).
                       The folder basename MUST be exactly "lsp-plugins-doc"
                       and it must contain html/controls.html and
                       html/plugins/*.html.

Output and build options:
  --output DIR         Output directory for lsp-plugins.vst3
                       (default: <script-dir>/dist)
  --install            Copy the verified bundle to
                       ~/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3
  --jobs N             Parallel make jobs (default: CPU count)
  --clean              Remove existing .build-x86_64, .build-arm64, legacy
                       .build, .config.mk and arm64.config.mk from --source
  --cross-prefix DIR   Use an existing, valid cross-arch GUI prefix.
                       The prefix is validated (libraries, headers,
                       architecture, pkg-config, dependencies) and is never
                       modified. Omit it to reuse a valid ~/arm64-libs (arm64
                       target only) or <script-dir>/cross-gui-<arch>, or to
                       build missing cross-arch GUI libs into
                       <script-dir>/cross-gui-<arch>.
  --no-cross-build     Fail instead of building missing cross-arch GUI libs
  -h, --help           Show this help

What the script does:
  1. Detects the host (x86_64 or arm64) and MacPorts/Homebrew.
  2. Validates the 1.2.38 source tree and documentation folder.
  3. Ensures Xcode Command Line Tools, macOS SDK, GNU make >= 4.4.1, PHP,
     pkg-config/pkgconf, CMake, Meson, Ninja and the package-manager GUI
     libraries are available, installing missing packages via the detected
     package manager.
  4. Builds missing cross-arch GUI libraries from source (static zlib/expat/
     freetype/libpng/fontconfig, shared pixman/cairo) into
     <script-dir>/cross-gui-<arch>. Downloads are cached in
     <script-dir>/sources and the build log is kept in <prefix>/build.log.
  5. Applies the embedded 1.2.38 compatibility/Metal overlay idempotently.
  6. Generates the upstream configs at <source>/.build-x86_64/config.mk and
     <source>/.build-arm64/config.mk, builds dsp-lib (runtime SIMD dispatch),
     lsp-r3d-metal-lib and lsp-plugin-fw (VST3 + UI, doc feature) for both
     architectures.
  7. Assembles the universal VST3 bundle, bundles the transitive per-slice
     GUI dylibs into Contents/Frameworks/{x86_64,arm64}, rewrites non-system
     install names to @rpath (preserving system libraries), embeds the docs
     into Contents/Documentation, signs and verifies everything.

Notes:
  * Only VST3 is built (clap/ladspa/lv2/vst2 are disabled).
  * x86_64 baseline is SSE2 (-march=x86-64); AVX/AVX2/AVX-512 objects are
    selected at runtime. arm64 baseline is ARMv8-A with runtime ASIMD.
  * The host slice is runtime-tested (dlopen + Metal factory + DYLD audit);
    the non-host slice is verified structurally (architectures, Mach-O
    dependencies/rpaths/IDs, signatures). On Apple Silicon the arm64 slice
    is runtime-tested and x86_64 is structural.
  * The script requires a 1.2.38 source tree; other versions are rejected.
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --source)
                [ $# -ge 2 ] && [ -n "$2" ] || die "Option --source requires a non-empty directory argument"
                case "$2" in -*) die "Option --source requires a directory argument (got option-like value: $2)" ;; esac
                SOURCE_DIR="$2"; shift 2 ;;
            --doc)
                [ $# -ge 2 ] && [ -n "$2" ] || die "Option --doc requires a non-empty directory argument"
                case "$2" in -*) die "Option --doc requires a directory argument (got option-like value: $2)" ;; esac
                DOC_DIR="$2"; shift 2 ;;
            --output)
                [ $# -ge 2 ] && [ -n "$2" ] || die "Option --output requires a non-empty directory argument"
                case "$2" in -*) die "Option --output requires a directory argument (got option-like value: $2)" ;; esac
                OUTPUT_DIR="$2"; shift 2 ;;
            --jobs)
                [ $# -ge 2 ] && [ -n "$2" ] || die "Option --jobs requires a positive integer"
                JOBS="$2"; shift 2 ;;
            --cross-prefix)
                [ $# -ge 2 ] && [ -n "$2" ] || die "Option --cross-prefix requires a non-empty directory argument"
                case "$2" in -*) die "Option --cross-prefix requires a directory argument (got option-like value: $2)" ;; esac
                CROSS_PREFIX_OVERRIDE="$2"; shift 2 ;;
            --install)
                INSTALL=1; shift ;;
            --clean)
                CLEAN=1; shift ;;
            --no-cross-build)
                NO_CROSS_BUILD=1; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                die "Unknown option: $1 (try --help)" ;;
        esac
    done
    case "$JOBS" in
        ''|*[!0-9]*) die "--jobs must be a positive integer (got: $JOBS)" ;;
    esac
    while [ "${JOBS#0}" != "$JOBS" ]; do JOBS="${JOBS#0}"; done
    [ -n "$JOBS" ] || die "--jobs must be >= 1 (got: 0)"
    [ "$JOBS" -ge 1 ] || die "--jobs must be >= 1 (got: $JOBS)"
    [ -n "$OUTPUT_DIR" ] || die "--output must not be empty"
}

normalize_make_arch() {
    case "$1" in
        x86_64) echo "x86_64" ;;
        arm64|aarch64) echo "aarch64" ;;
        *) die "Unsupported architecture: $1" ;;
    esac
}

other_arch() {
    if [ "$1" = "x86_64" ]; then echo "arm64"; else echo "x86_64"; fi
}

arch_baseline_flags() {
    case "$1" in
        x86_64) echo "-march=x86-64 -m64 -arch x86_64" ;;
        arm64)  echo "-arch arm64 -march=armv8-a" ;;
        *) die "Unsupported architecture: $1" ;;
    esac
}

detect_host_arch() {
    case "$(uname -m)" in
        x86_64) echo "x86_64" ;;
        arm64|aarch64) echo "arm64" ;;
        *) die "Unsupported host architecture: $(uname -m)" ;;
    esac
}

is_system_dep() {
    case "$1" in
        /usr/lib/*|/System/Library/*|/Library/Apple/*) return 0 ;;
        *) return 1 ;;
    esac
}

# Shell-quote an arbitrary path for embedding in generated shell scripts.
shell_quote() {
    printf '%q' "$1"
}

# Compare dotted numeric versions: returns 0 when $1 >= $2.
version_ge() {
    awk -v v="$1" -v m="$2" 'BEGIN {
        nv = split(v, a, ".");
        nm = split(m, b, ".");
        n = (nv > nm) ? nv : nm;
        for (i = 1; i <= n; i++) {
            x = (i <= nv) ? a[i] + 0 : 0;
            y = (i <= nm) ? b[i] + 0 : 0;
            if (x > y) exit 0;
            if (x < y) exit 1;
        }
        exit 0;
    }'
}

# ----------------------------------------------------------------------------
# Input resolution and validation
# ----------------------------------------------------------------------------
resolve_inputs() {
    local c

    if [ -z "$SOURCE_DIR" ]; then
        for c in "$SCRIPT_DIR/lsp-plugins" "$SCRIPT_DIR/lsp-plugins-source" \
                 "$PWD/lsp-plugins" "$PWD/lsp-plugins-source"; do
            if [ -d "$c" ] && [ -f "$c/Makefile" ] && [ -d "$c/modules" ]; then
                SOURCE_DIR="$c"
                break
            fi
        done
    fi
    [ -n "$SOURCE_DIR" ] || die "lsp-plugins 1.2.38 source tree not found (use --source DIR); expected Makefile, modules/ and project.mk"
    [ -d "$SOURCE_DIR" ] || die "Source directory not found: $SOURCE_DIR"
    SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd -P)" || die "Cannot access source directory"
    validate_source_tree

    if [ -z "$DOC_DIR" ]; then
        for c in "$SCRIPT_DIR/lsp-plugins-doc" "$PWD/lsp-plugins-doc"; do
            if [ -d "$c" ]; then
                DOC_DIR="$c"
                break
            fi
        done
    fi
    if [ -z "$DOC_DIR" ]; then
        for c in "$SCRIPT_DIR"/lsp-plugins-doc* "$PWD"/lsp-plugins-doc*; do
            [ -d "$c" ] || continue
            local base; base="$(basename "$c")"
            [ "$base" = "lsp-plugins-doc" ] && continue
            die "Documentation folder '$base' MUST be named 'lsp-plugins-doc'.
  Rename it and re-run:
      mv '$c' '$(dirname "$c")/lsp-plugins-doc'
  (or pass --doc /path/to/lsp-plugins-doc)"
        done
        die "Documentation folder 'lsp-plugins-doc' not found (use --doc DIR); it MUST be named 'lsp-plugins-doc'"
    fi
    [ -d "$DOC_DIR" ] || die "Documentation folder not found: $DOC_DIR"
    local doc_trim="$DOC_DIR"
    while [ "$doc_trim" != "/" ] && [ "${doc_trim%/}" != "$doc_trim" ]; do
        doc_trim="${doc_trim%/}"
    done
    local doc_base; doc_base="$(basename "$doc_trim")"
    if [ "$doc_base" = "." ] || [ "$doc_base" = ".." ]; then
        doc_base="$(basename "$(cd "$DOC_DIR" && pwd -P)")"
    fi
    if [ "$doc_base" != "lsp-plugins-doc" ]; then
        die "Documentation folder MUST be named 'lsp-plugins-doc' (got '$doc_base' at $DOC_DIR).
  Rename it and re-run:
      mv '$DOC_DIR' '$(dirname "$doc_trim")/lsp-plugins-doc'
  (or pass --doc /path/to/lsp-plugins-doc)"
    fi
    DOC_DIR="$(cd "$DOC_DIR" && pwd -P)" || die "Cannot access documentation directory"
    validate_doc_tree

    case "$OUTPUT_DIR" in
        /*) ;;
        *) OUTPUT_DIR="$PWD/$OUTPUT_DIR" ;;
    esac
    mkdir -p "$OUTPUT_DIR" || die "Cannot create output directory: $OUTPUT_DIR"
    [ -d "$OUTPUT_DIR" ] || die "Output path is not a directory: $OUTPUT_DIR"
    OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)" || die "Cannot access output directory"

    if [ -n "$CROSS_PREFIX_OVERRIDE" ]; then
        [ -d "$CROSS_PREFIX_OVERRIDE" ] || die "Cross prefix not found: $CROSS_PREFIX_OVERRIDE"
        CROSS_PREFIX_OVERRIDE="$(cd "$CROSS_PREFIX_OVERRIDE" && pwd -P)" || die "Cannot access cross prefix"
    fi
}

validate_source_tree() {
    local project="$SOURCE_DIR/project.mk"
    [ -f "$project" ] || die "Not an LSP Plugins source tree (missing project.mk): $SOURCE_DIR"
    local version id missing=""
    version="$(sed -n 's/^[[:space:]]*ARTIFACT_VERSION[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$project" | head -1)"
    id="$(sed -n 's/^[[:space:]]*ARTIFACT_ID[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$project" | head -1)"
    [ "$version" = "1.2.38" ] || die "Unsupported LSP Plugins source version: '${version:-unknown}' (expected 1.2.38). Use the official 1.2.38 source tree."
    [ "$id" = "LSP_PLUGINS" ] || die "Unsupported project in $SOURCE_DIR (ARTIFACT_ID='${id:-unknown}', expected LSP_PLUGINS)"
    for f in Makefile project.mk plugins.mk modules.mk dependencies.mk \
             make/configure.mk make/system.mk make/paths.mk make/tools.mk \
             modules/lsp-dsp-lib/src/Makefile \
             modules/lsp-r3d-iface/src/Makefile \
             modules/lsp-r3d-base-lib/src/Makefile \
             modules/lsp-plugin-fw/src/Makefile \
             modules/lsp-plugin-fw/dependencies.mk \
             modules/lsp-plugin-fw/src/main/ctl/Documentation.cpp \
             modules/lsp-runtime-lib/src/main/runtime/system.cpp \
             modules/lsp-runtime-lib/src/main/mm/InAudioFileStream.cpp \
             modules/lsp-runtime-lib/src/main/mm/OutAudioFileStream.cpp; do
        [ -e "$SOURCE_DIR/$f" ] || missing="$missing $f"
    done
    [ -z "$missing" ] || die "Unsupported LSP Plugins source layout in $SOURCE_DIR; missing:$missing (use the complete official 1.2.38 source tree)"
    [ -w "$SOURCE_DIR" ] || die "Source directory is not writable (needed to apply the overlay and build): $SOURCE_DIR"
}

validate_doc_tree() {
    [ -d "$DOC_DIR" ] || die "Documentation folder not found: $DOC_DIR"
    [ -f "$DOC_DIR/html/controls.html" ] || die "Documentation folder lacks html/controls.html (UI manual): $DOC_DIR"
    local count=0 f
    for f in "$DOC_DIR"/html/plugins/*.html; do
        [ -f "$f" ] || continue
        count=$((count + 1))
    done
    [ "$count" -gt 0 ] || die "Documentation folder lacks html/plugins/*.html (plugin manuals): $DOC_DIR"
}

# ----------------------------------------------------------------------------
# Embedded 1.2.38 overlay (22 files: compatibility fixes + Metal module)
# ----------------------------------------------------------------------------
apply_overlay() {
    hr; log "Applying embedded 1.2.38 compatibility/Metal overlay"
    validate_source_tree
    local tmp="$TMP_WORK/overlay.tar.gz"
    if ! write_overlay_b64 | "$BASE64_BIN" -D > "$tmp"; then
        die "Failed to decode embedded overlay payload"
    fi
    [ -s "$tmp" ] || die "Embedded overlay payload is empty"
    local got_sha
    got_sha="$("$SHASUM_BIN" -a 256 "$tmp" | awk '{print $1}')"
    [ "$got_sha" = "$OVERLAY_SHA256" ] || die "Embedded overlay checksum mismatch (got $got_sha, expected $OVERLAY_SHA256)"

    local expected="dependencies.mk
modules.mk
modules/lsp-plugin-fw/dependencies.mk
modules/lsp-plugin-fw/src/Makefile
modules/lsp-plugin-fw/src/main/ctl/Documentation.cpp
modules/lsp-r3d-metal-lib/Makefile
modules/lsp-r3d-metal-lib/README.md
modules/lsp-r3d-metal-lib/dependencies.mk
modules/lsp-r3d-metal-lib/include/lsp-plug.in/r3d/metal/backend.h
modules/lsp-r3d-metal-lib/include/lsp-plug.in/r3d/metal/factory.h
modules/lsp-r3d-metal-lib/include/lsp-plug.in/r3d/metal/version.h
modules/lsp-r3d-metal-lib/make/functions.mk
modules/lsp-r3d-metal-lib/modules.mk
modules/lsp-r3d-metal-lib/project.mk
modules/lsp-r3d-metal-lib/src/Makefile
modules/lsp-r3d-metal-lib/src/export/factory.cpp
modules/lsp-r3d-metal-lib/src/export/version.cpp
modules/lsp-r3d-metal-lib/src/main/backend.mm
modules/lsp-r3d-metal-lib/src/main/factory.cpp
modules/lsp-runtime-lib/src/main/mm/InAudioFileStream.cpp
modules/lsp-runtime-lib/src/main/mm/OutAudioFileStream.cpp
modules/lsp-runtime-lib/src/main/runtime/system.cpp"
    local list="$TMP_WORK/overlay.list" bad="" actual line
    "$TAR_BIN" -tzf "$tmp" > "$list" || die "Cannot list embedded overlay payload"
    while IFS= read -r line; do
        case "$line" in
            /*|*../*|../*|..) bad="$line"; break ;;
        esac
    done < "$list"
    [ -z "$bad" ] || die "Embedded overlay contains an unsafe path: $bad"
    actual="$(sort "$list")"
    if [ "$actual" != "$expected" ]; then
        die "Embedded overlay does not contain the expected 22 files"
    fi
    "$TAR_BIN" -xzf "$tmp" -C "$SOURCE_DIR" || die "Failed to extract embedded overlay into $SOURCE_DIR"

    # Marker checks: prove the overlay is applied and contains no debug code.
    check_marker() {
        local file="$SOURCE_DIR/$1" needle="$2"
        [ -s "$file" ] || die "Overlay failed: missing or empty file $1"
        grep -q "$needle" "$file" || die "Overlay failed: marker '$needle' not found in $1"
    }
    check_marker "modules/lsp-plugin-fw/src/main/ctl/Documentation.cpp" "bundle_documentation_path"
    if grep -q "lsp_doc_debug" "$SOURCE_DIR/modules/lsp-plugin-fw/src/main/ctl/Documentation.cpp"; then
        die "Overlay failed: debug marker 'lsp_doc_debug' found in Documentation.cpp"
    fi
    check_marker "modules/lsp-r3d-metal-lib/src/export/factory.cpp" "LSP_R3D_BULTIN_FACTORY_FUNCTION"
    check_marker "modules/lsp-r3d-metal-lib/src/export/version.cpp" "LSP_R3D_IFACE_DEF_VERSION_FUNC"
    check_marker "modules/lsp-r3d-metal-lib/src/main/backend.mm" "Metal"
    check_marker "modules.mk" "LSP_R3D_METAL_LIB"
    check_marker "dependencies.mk" "LIBMETAL"
    check_marker "modules/lsp-plugin-fw/dependencies.mk" "LSP_R3D_METAL_LIB"
    check_marker "modules/lsp-plugin-fw/src/Makefile" "BIN_PACKAGE_VST3_DEPS_UIBIN"
    check_marker "modules/lsp-runtime-lib/src/main/runtime/system.cpp" "PLATFORM_MACOSX"
    check_marker "modules/lsp-runtime-lib/src/main/mm/InAudioFileStream.cpp" "noErr"
    check_marker "modules/lsp-runtime-lib/src/main/mm/OutAudioFileStream.cpp" "noErr"
    while IFS= read -r f; do
        [ -s "$SOURCE_DIR/$f" ] || die "Overlay failed: missing or empty file $f"
    done <<EOF
$expected
EOF
    log "  overlay applied and verified (22 files)"
}
# ----------------------------------------------------------------------------
# Embedded overlay payload (base64-encoded gzip tar, sha256 verified above)
# ----------------------------------------------------------------------------
write_overlay_b64() {
    cat <<'LSP_OVERLAY_B64_EOF'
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
LSP_OVERLAY_B64_EOF
}

# ----------------------------------------------------------------------------
# Environment: PATH, package manager, Xcode tools/SDK
# ----------------------------------------------------------------------------
setup_search_path() {
    local extra="/opt/local/bin:/opt/local/sbin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin"
    PATH="$extra:$PATH"
    export PATH
}

detect_pkgmgr() {
    PKG_MGR="none"
    PORT_BIN=""
    BREW_BIN=""
    BREW_PREFIX=""
    if [ -x /opt/local/bin/port ]; then
        PKG_MGR="macports"
        PORT_BIN="/opt/local/bin/port"
        MACPORTS_PREFIX="/opt/local"
    elif command -v port >/dev/null 2>&1; then
        PKG_MGR="macports"
        PORT_BIN="$(command -v port)"
        MACPORTS_PREFIX="$(cd "$(dirname "$PORT_BIN")/.." && pwd -P)"
    fi
    if [ "$PKG_MGR" = "none" ]; then
        if [ -x /opt/homebrew/bin/brew ]; then
            BREW_BIN="/opt/homebrew/bin/brew"
        elif [ -x /usr/local/bin/brew ]; then
            BREW_BIN="/usr/local/bin/brew"
        elif command -v brew >/dev/null 2>&1; then
            BREW_BIN="$(command -v brew)"
        fi
        if [ -n "$BREW_BIN" ]; then
            PKG_MGR="brew"
            BREW_PREFIX="$("$BREW_BIN" --prefix 2>/dev/null || true)"
            if [ -z "$BREW_PREFIX" ]; then
                BREW_PREFIX="$(cd "$(dirname "$BREW_BIN")/.." && pwd -P)"
            fi
            PATH="$BREW_PREFIX/bin:$BREW_PREFIX/sbin:$PATH"
            export PATH
        fi
    fi
}

pkg_install() {
    [ $# -gt 0 ] || return 0
    case "$PKG_MGR" in
        macports)
            log "  installing MacPorts package(s): $*"
            if [ "$(id -u)" -eq 0 ]; then
                "$PORT_BIN" install "$@" || die "MacPorts install failed: $* (run: sudo $PORT_BIN install $*)"
            elif [ -t 0 ] && [ -t 1 ]; then
                sudo "$PORT_BIN" install "$@" || die "MacPorts install failed: $* (run: sudo $PORT_BIN install $*)"
            else
                if ! sudo -n "$PORT_BIN" install "$@" ; then
                    die "MacPorts installation requires sudo. Run manually: sudo $PORT_BIN install $*"
                fi
            fi
            ;;
        brew)
            log "  installing Homebrew package(s): $*"
            "$BREW_BIN" install "$@" || die "Homebrew install failed: $* (run: $BREW_BIN install $*)"
            ;;
        *)
            die "Missing package(s): $*. No MacPorts or Homebrew found; install one of them (or the missing tools/libraries) and re-run."
            ;;
    esac
}

find_system_tool() {
    local name="$1"
    if [ -x "/usr/bin/$name" ]; then
        printf '%s\n' "/usr/bin/$name"
        return 0
    fi
    if [ -x "/bin/$name" ]; then
        printf '%s\n' "/bin/$name"
        return 0
    fi
    local c
    c="$(command -v "$name" 2>/dev/null || true)"
    [ -n "$c" ] && [ -x "$c" ] || return 1
    printf '%s\n' "$c"
}

resolve_system_tools() {
    local missing="" name c
    for name in xcrun lipo otool install_name_tool codesign ditto file ar ranlib strip nm ld tar curl gzip base64 shasum plutil; do
        c="$(find_system_tool "$name" || true)"
        if [ -z "$c" ]; then
            missing="$missing $name"
            continue
        fi
        case "$name" in
            xcrun) XCRUN_BIN="$c" ;;
            lipo) LIPO_BIN="$c" ;;
            otool) OTOOL_BIN="$c" ;;
            install_name_tool) INSTALL_NAME_TOOL_BIN="$c" ;;
            codesign) CODESIGN_BIN="$c" ;;
            ditto) DITTO_BIN="$c" ;;
            file) FILE_BIN="$c" ;;
            ar) AR_BIN="$c" ;;
            ranlib) RANLIB_BIN="$c" ;;
            strip) STRIP_BIN="$c" ;;
            nm) NM_BIN="$c" ;;
            ld) LD_BIN="$c" ;;
            tar) TAR_BIN="$c" ;;
            curl) CURL_BIN="$c" ;;
            gzip) GZIP_BIN="$c" ;;
            base64) BASE64_BIN="$c" ;;
            shasum) SHASUM_BIN="$c" ;;
            plutil) PLUTIL_BIN="$c" ;;
        esac
    done
    [ -z "$missing" ] || die "Missing required system tool(s):$missing. Install Xcode Command Line Tools: xcode-select --install"

    # Compiler discovery through xcrun, falling back to /usr/bin.
    CC_BIN="$("$XCRUN_BIN" --find clang 2>/dev/null || true)"
    CXX_BIN="$("$XCRUN_BIN" --find clang++ 2>/dev/null || true)"
    [ -n "$CC_BIN" ] || CC_BIN="$(find_system_tool clang || true)"
    [ -n "$CXX_BIN" ] || CXX_BIN="$(find_system_tool clang++ || true)"
    [ -n "$CC_BIN" ] && [ -x "$CC_BIN" ] || die "clang not found. Install Xcode Command Line Tools: xcode-select --install"
    [ -n "$CXX_BIN" ] && [ -x "$CXX_BIN" ] || die "clang++ not found. Install Xcode Command Line Tools: xcode-select --install"
    "$CC_BIN" --version >/dev/null 2>&1 || die "clang is not usable. Install Xcode Command Line Tools: xcode-select --install"
    "$CXX_BIN" --version >/dev/null 2>&1 || die "clang++ is not usable. Install Xcode Command Line Tools: xcode-select --install"

    # Validate xz extraction support: xz binary or libarchive-based bsdtar.
    if ! command -v xz >/dev/null 2>&1; then
        if ! "$TAR_BIN" --version 2>&1 | grep -qiE 'libarchive|bsdtar'; then
            die "xz support is required to extract .tar.xz sources, but neither xz nor a libarchive tar was found"
        fi
    fi
}

discover_sdk() {
    local sdk=""
    sdk="$("$XCRUN_BIN" --sdk macosx --show-sdk-path 2>/dev/null || true)"
    if [ -z "$sdk" ] || [ ! -d "$sdk" ]; then
        local cand
        for cand in \
            "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk" \
            "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"; do
            if [ -d "$cand" ]; then
                sdk="$cand"
                break
            fi
        done
    fi
    [ -n "$sdk" ] && [ -d "$sdk" ] || die "macOS SDK not found. Install Xcode Command Line Tools: xcode-select --install"
    [ -d "$sdk/usr/include" ] || die "macOS SDK looks incomplete (missing usr/include): $sdk"
    SDK_PATH="$sdk"
}

test_sdk_and_compilers() {
    local dir="$TMP_WORK/sdk-test" arch flags o archs
    mkdir -p "$dir"
    printf 'int lsp_sdk_test_c(void) { return 0; }\n' > "$dir/test.c"
    printf 'int lsp_sdk_test_cpp(void) { return 0; }\n' > "$dir/test.cpp"
    for arch in x86_64 arm64; do
        flags="$(arch_baseline_flags "$arch")"
        # shellcheck disable=SC2086
        if ! "$CC_BIN" $flags -isysroot "$SDK_PATH" -c "$dir/test.c" -o "$dir/test-$arch.o"; then
            die "Cannot compile a C object for $arch. Xcode Command Line Tools or the $arch compiler slice is missing (xcode-select --install)."
        fi
        # shellcheck disable=SC2086
        if ! "$CXX_BIN" $flags -isysroot "$SDK_PATH" -c "$dir/test.cpp" -o "$dir/test-$arch-cxx.o"; then
            die "Cannot compile a C++ object for $arch. Xcode Command Line Tools or the $arch compiler slice is missing (xcode-select --install)."
        fi
        for o in "$dir/test-$arch.o" "$dir/test-$arch-cxx.o"; do
            archs="$("$LIPO_BIN" -archs "$o" 2>/dev/null || true)"
            [ "$archs" = "$arch" ] || die "Compiler output for $arch has unexpected architecture '$archs'"
        done
    done
}

# ----------------------------------------------------------------------------
# Package-manager tools: GNU make, PHP, pkg-config, CMake, Meson, Ninja
# ----------------------------------------------------------------------------
find_pkg_config_bin() {
    local c
    for c in \
        "$(command -v pkg-config 2>/dev/null || true)" \
        "$(command -v pkgconf 2>/dev/null || true)" \
        "/opt/local/bin/pkg-config" \
        "$BREW_PREFIX/bin/pkg-config" "$BREW_PREFIX/bin/pkgconf" \
        "/opt/homebrew/bin/pkg-config" "/usr/local/bin/pkg-config"; do
        [ -n "$c" ] && [ -x "$c" ] || continue
        "$c" --version >/dev/null 2>&1 || continue
        printf '%s\n' "$c"
        return 0
    done
    return 1
}

find_php_bin() {
    local c base
    for c in \
        "$(command -v php 2>/dev/null || true)" \
        "$(command -v php86 2>/dev/null || true)" \
        "/opt/local/bin/php" "/opt/local/bin"/php[0-9]* \
        "$BREW_PREFIX/bin/php" "$BREW_PREFIX/bin"/php[0-9]* \
        "/opt/homebrew/bin/php" "/opt/homebrew/bin"/php[0-9]* \
        "/usr/local/bin/php" "/usr/local/bin"/php[0-9]*; do
        [ -n "$c" ] && [ -x "$c" ] || continue
        base="$(basename "$c")"
        case "$base" in
            php|php[0-9]*) ;;
            *) continue ;;
        esac
        if "$c" --version 2>/dev/null | head -1 | grep -qi 'PHP'; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    return 1
}

gnu_make_version_ok() {
    local c="$1" ver
    ver="$("$c" --version 2>/dev/null | head -1 | sed -n 's/.*GNU Make \([0-9][0-9.]*\).*/\1/p' || true)"
    [ -n "$ver" ] || return 1
    version_ge "$ver" "4.4.1"
}

find_gnu_make_bin() {
    local c
    for c in \
        "$(command -v gmake 2>/dev/null || true)" \
        "/opt/local/bin/gmake" \
        "$BREW_PREFIX/bin/gmake" \
        "$BREW_PREFIX/opt/make/libexec/gnubin/make" \
        "$BREW_PREFIX/opt/make/bin/gmake" \
        "/opt/homebrew/bin/gmake" "/usr/local/bin/gmake" \
        "/opt/homebrew/opt/make/libexec/gnubin/make" \
        "/usr/local/opt/make/libexec/gnubin/make" \
        "/opt/homebrew/opt/make/bin/gmake" \
        "/usr/local/opt/make/bin/gmake" \
        "$(command -v make 2>/dev/null || true)"; do
        [ -n "$c" ] && [ -x "$c" ] || continue
        if gnu_make_version_ok "$c"; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    return 1
}

pkg_name_for_missing_tool() {
    local tool="$1"
    case "$PKG_MGR:$tool" in
        macports:pkgconfig) echo "pkgconfig" ;;
        macports:php) echo "php" ;;
        macports:make) echo "gmake" ;;
        macports:*) echo "$tool" ;;
        brew:pkgconfig) echo "pkgconf" ;;
        brew:php) echo "php" ;;
        brew:make) echo "make" ;;
        brew:*) echo "$tool" ;;
        *) echo "$tool" ;;
    esac
}

ensure_package_tools() {
    hr; log "Ensuring build tools (package manager: $PKG_MGR)"
    local need_tools="" missing_display="" tool pkg pkgs=""
    CMAKE_BIN="$(command -v cmake 2>/dev/null || true)"
    MESON_BIN="$(command -v meson 2>/dev/null || true)"
    NINJA_BIN="$(command -v ninja 2>/dev/null || true)"
    PKG_CONFIG_BIN="$(find_pkg_config_bin || true)"
    PHP_BIN="$(find_php_bin || true)"
    MAKE_BIN="$(find_gnu_make_bin || true)"

    [ -n "$CMAKE_BIN" ] || need_tools="$need_tools cmake"
    [ -n "$MESON_BIN" ] || need_tools="$need_tools meson"
    [ -n "$NINJA_BIN" ] || need_tools="$need_tools ninja"
    [ -n "$PKG_CONFIG_BIN" ] || need_tools="$need_tools pkgconfig"
    [ -n "$PHP_BIN" ] || need_tools="$need_tools php"
    [ -n "$MAKE_BIN" ] || need_tools="$need_tools make"

    if [ -n "$need_tools" ]; then
        for tool in $need_tools; do
            missing_display="$missing_display $tool"
            pkg="$(pkg_name_for_missing_tool "$tool")"
            case " $pkgs " in
                *" $pkg "*) ;;
                *) pkgs="$pkgs $pkg" ;;
            esac
        done
        log "  missing tools:$missing_display"
        if [ "$PKG_MGR" = "none" ]; then
            die "Missing required tools:$missing_display and no MacPorts/Homebrew package manager was found. Install MacPorts or Homebrew and re-run."
        fi
        # shellcheck disable=SC2086
        pkg_install $pkgs
        # Refresh discovery after installation.
        CMAKE_BIN="$(command -v cmake 2>/dev/null || true)"
        MESON_BIN="$(command -v meson 2>/dev/null || true)"
        NINJA_BIN="$(command -v ninja 2>/dev/null || true)"
        PKG_CONFIG_BIN="$(find_pkg_config_bin || true)"
        PHP_BIN="$(find_php_bin || true)"
        MAKE_BIN="$(find_gnu_make_bin || true)"
    fi

    missing_display=""
    [ -n "$CMAKE_BIN" ] || missing_display="$missing_display cmake"
    [ -n "$MESON_BIN" ] || missing_display="$missing_display meson"
    [ -n "$NINJA_BIN" ] || missing_display="$missing_display ninja"
    [ -n "$PKG_CONFIG_BIN" ] || missing_display="$missing_display pkg-config/pkgconf"
    [ -n "$PHP_BIN" ] || missing_display="$missing_display php"
    [ -n "$MAKE_BIN" ] || missing_display="$missing_display GNU-make>=4.4.1"
    [ -z "$missing_display" ] || die "Required build tools still missing after installation:$missing_display. Install them manually with MacPorts/Homebrew and re-run."

    # Validate each tool actually executes.
    "$CMAKE_BIN" --version >/dev/null 2>&1 || die "cmake is not runnable: $CMAKE_BIN"
    "$MESON_BIN" --version >/dev/null 2>&1 || die "meson is not runnable: $MESON_BIN"
    "$NINJA_BIN" --version >/dev/null 2>&1 || die "ninja is not runnable: $NINJA_BIN"
    "$PKG_CONFIG_BIN" --version >/dev/null 2>&1 || die "pkg-config is not runnable: $PKG_CONFIG_BIN"
    "$PHP_BIN" --version >/dev/null 2>&1 || die "php is not runnable: $PHP_BIN"
    gnu_make_version_ok "$MAKE_BIN" || die "GNU make >= 4.4.1 is required (found: $("$MAKE_BIN" --version 2>/dev/null | head -1 || true)). Install via MacPorts (gmake) or Homebrew (make)."

    log "  clang:     $CC_BIN ($("$CC_BIN" --version 2>/dev/null | head -1))"
    log "  SDK:       $SDK_PATH"
    log "  GNU make:  $MAKE_BIN ($("$MAKE_BIN" --version 2>/dev/null | head -1))"
    log "  PHP:       $PHP_BIN ($("$PHP_BIN" --version 2>/dev/null | head -1))"
    log "  pkg-config:$PKG_CONFIG_BIN ($("$PKG_CONFIG_BIN" --version 2>/dev/null | head -1))"
    log "  meson:     $MESON_BIN ($("$MESON_BIN" --version 2>/dev/null | head -1))"
    log "  ninja:     $NINJA_BIN ($("$NINJA_BIN" --version 2>/dev/null | head -1))"
    log "  cmake:     $CMAKE_BIN ($("$CMAKE_BIN" --version 2>/dev/null | head -1))"
}

# ----------------------------------------------------------------------------
# Native GUI libraries and pkg-config wrappers
# ----------------------------------------------------------------------------
compute_native_pc_dirs() {
    local dirs="" f d pc_path
    case "$PKG_MGR" in
        macports)
            dirs="$MACPORTS_PREFIX/lib/pkgconfig:$MACPORTS_PREFIX/share/pkgconfig"
            ;;
        brew)
            dirs="$BREW_PREFIX/lib/pkgconfig:$BREW_PREFIX/share/pkgconfig"
            for f in cairo fontconfig freetype libpng pixman zlib expat; do
                for d in "$BREW_PREFIX/opt/$f/lib/pkgconfig" "$BREW_PREFIX/opt/$f/share/pkgconfig"; do
                    if [ -d "$d" ]; then
                        dirs="$dirs:$d"
                    fi
                done
            done
            # Include opt pkgconfig dirs to resolve keg-only transitive deps.
            for d in "$BREW_PREFIX"/opt/*/lib/pkgconfig "$BREW_PREFIX"/opt/*/share/pkgconfig; do
                [ -d "$d" ] || continue
                dirs="$dirs:$d"
            done
            ;;
        *)
            pc_path=""
            if [ -n "$PKG_CONFIG_BIN" ]; then
                pc_path="$("$PKG_CONFIG_BIN" --variable pc_path pkg-config 2>/dev/null || true)"
            fi
            if [ -n "$pc_path" ]; then
                dirs="$pc_path"
            else
                dirs="/usr/local/lib/pkgconfig:/usr/local/share/pkgconfig:/opt/local/lib/pkgconfig:/opt/local/share/pkgconfig"
            fi
            ;;
    esac
    printf '%s\n' "$dirs"
}

write_pc_wrapper() {
    local out="$1" dirs="$2"
    mkdir -p "$WRAPPER_DIR" || die "Cannot create wrapper directory: $WRAPPER_DIR"
    {
        printf '#!/bin/bash\n'
        printf '# Generated by build-lsp-plugins.sh; isolated pkg-config search path.\n'
        printf 'export PKG_CONFIG_LIBDIR=%q\n' "$dirs"
        printf 'export PKG_CONFIG_PATH=%q\n' ""
        printf 'exec %q "$@"\n' "$PKG_CONFIG_BIN"
    } > "$out" || die "Cannot write pkg-config wrapper: $out"
    chmod +x "$out" || die "Cannot chmod pkg-config wrapper: $out"
}

native_gui_pkg_name() {
    local module="$1"
    case "$module" in
        cairo) echo "cairo" ;;
        fontconfig) echo "fontconfig" ;;
        freetype2)
            echo "freetype" ;;
        libpng) echo "libpng" ;;
        pixman-1)
            if [ "$PKG_MGR" = "macports" ]; then echo "libpixman"; else echo "pixman"; fi ;;
        zlib) echo "zlib" ;;
        expat) echo "expat" ;;
        *) echo "$module" ;;
    esac
}

ensure_native_gui() {
    hr; log "Ensuring native ($HOST_ARCH) GUI libraries via $PKG_MGR"
    local modules="cairo fontconfig freetype2 libpng pixman-1 zlib expat"
    local dirs missing_pkgs="" missing_mods="" m pkg pkgs="" seen="" c
    dirs="$(compute_native_pc_dirs)"
    write_pc_wrapper "$PC_NATIVE_WRAPPER" "$dirs"

    for m in $modules; do
        if ! "$PC_NATIVE_WRAPPER" --exists "$m" 2>/dev/null; then
            missing_mods="$missing_mods $m"
            pkg="$(native_gui_pkg_name "$m")"
            case " $seen " in
                *" $pkg "*) ;;
                *) seen="$seen $pkg"; missing_pkgs="$missing_pkgs $pkg" ;;
            esac
        fi
    done

    if [ -n "$missing_mods" ]; then
        log "  missing native GUI modules:$missing_mods"
        if [ "$PKG_MGR" = "none" ]; then
            die "Native GUI libraries are missing pkg-config module(s):$missing_mods and no MacPorts/Homebrew was found. Install MacPorts or Homebrew and re-run."
        fi
        # shellcheck disable=SC2086
        pkg_install $missing_pkgs
        dirs="$(compute_native_pc_dirs)"
        write_pc_wrapper "$PC_NATIVE_WRAPPER" "$dirs"
    fi

    local bad=""
    for m in $modules; do
        if ! "$PC_NATIVE_WRAPPER" --exists "$m" 2>/dev/null; then
            bad="$bad $m"
            continue
        fi
        if ! "$PC_NATIVE_WRAPPER" --cflags --libs "$m" >/dev/null 2>&1; then
            bad="$bad $m"
        fi
    done
    if [ -n "$bad" ]; then
        die "Unable to resolve native GUI pkg-config module(s):$bad. Install the native GUI libraries via $PKG_MGR or verify pkg-config search paths."
    fi

    NATIVE_LIBDIR="$("$PC_NATIVE_WRAPPER" --variable=libdir cairo 2>/dev/null || true)"
    if [ -z "$NATIVE_LIBDIR" ]; then
        local pfx
        pfx="$("$PC_NATIVE_WRAPPER" --variable=prefix cairo 2>/dev/null || true)"
        NATIVE_LIBDIR="$pfx/lib"
    fi
    [ -n "$NATIVE_LIBDIR" ] && [ -d "$NATIVE_LIBDIR" ] || die "Native cairo libdir not found (pkg-config libdir='$NATIVE_LIBDIR')"
    log "  native GUI OK: cairo $("$PC_NATIVE_WRAPPER" --modversion cairo), libdir=$NATIVE_LIBDIR"
    log "  native cairo cflags: $("$PC_NATIVE_WRAPPER" --cflags cairo 2>/dev/null || true)"
    log "  native cairo libs:   $("$PC_NATIVE_WRAPPER" --libs cairo 2>/dev/null || true)"
}

# ----------------------------------------------------------------------------
# Cross-arch GUI libraries: validation, build, resolution
# ----------------------------------------------------------------------------
arch_contains() {
    local archs="$1" want="$2"
    case " $archs " in
        *" $want "*) return 0 ;;
        *) return 1 ;;
    esac
}

cross_triplet() {
    case "$1" in
        x86_64) echo "x86_64-apple-darwin" ;;
        arm64) echo "aarch64-apple-darwin" ;;
        *) die "Unsupported architecture: $1" ;;
    esac
}

validate_cross_prefix() {
    local prefix="$1" target="$2"
    VALIDATION_REASON=""
    if [ ! -d "$prefix" ]; then
        VALIDATION_REASON="prefix directory not found: $prefix"
        return 1
    fi
    local f missing="" archs lib id deps dep module
    for f in \
        lib/libcairo.2.dylib lib/libcairo.dylib \
        lib/libpixman-1.0.dylib lib/libpixman-1.dylib \
        lib/libz.a lib/libexpat.a lib/libfreetype.a lib/libfontconfig.a \
        lib/libpng16.a lib/libpng.a \
        include/cairo/cairo.h include/freetype2/freetype/freetype.h \
        include/fontconfig/fontconfig.h include/pixman-1/pixman.h \
        include/png.h include/pngconf.h include/zlib.h include/expat.h \
        lib/pkgconfig/cairo.pc lib/pkgconfig/fontconfig.pc \
        lib/pkgconfig/freetype2.pc lib/pkgconfig/libpng.pc \
        lib/pkgconfig/pixman-1.pc lib/pkgconfig/zlib.pc \
        lib/pkgconfig/expat.pc; do
        [ -e "$prefix/$f" ] || missing="$missing $f"
    done
    if [ -n "$missing" ]; then
        VALIDATION_REASON="missing required file(s):$missing"
        return 1
    fi

    for lib in lib/libcairo.2.dylib lib/libpixman-1.0.dylib; do
        archs="$("$LIPO_BIN" -archs "$prefix/$lib" 2>/dev/null || true)"
        if ! arch_contains "$archs" "$target"; then
            VALIDATION_REASON="$lib has architecture(s) '$archs', expected $target"
            return 1
        fi
    done
    for lib in lib/libz.a lib/libexpat.a lib/libfreetype.a lib/libfontconfig.a lib/libpng16.a; do
        archs="$("$LIPO_BIN" -archs "$prefix/$lib" 2>/dev/null || true)"
        if ! arch_contains "$archs" "$target"; then
            VALIDATION_REASON="$lib has architecture(s) '$archs', expected $target"
            return 1
        fi
    done

    write_pc_wrapper "$PC_CROSS_WRAPPER" "$prefix/lib/pkgconfig:$prefix/share/pkgconfig"
    for module in cairo fontconfig freetype2 libpng pixman-1 zlib expat; do
        if ! "$PC_CROSS_WRAPPER" --exists "$module" 2>/dev/null; then
            VALIDATION_REASON="pkg-config cannot resolve module '$module' from $prefix/lib/pkgconfig"
            return 1
        fi
        if ! "$PC_CROSS_WRAPPER" --cflags --libs "$module" >/dev/null 2>&1; then
            VALIDATION_REASON="pkg-config --cflags --libs failed for module '$module'"
            return 1
        fi
        local pc_prefix
        pc_prefix="$("$PC_CROSS_WRAPPER" --variable=prefix "$module" 2>/dev/null || true)"
        if [ -n "$pc_prefix" ] && [ "$pc_prefix" != "$prefix" ]; then
            VALIDATION_REASON="$module.pc prefix '$pc_prefix' does not match cross prefix '$prefix'"
            return 1
        fi
    done

    for lib in lib/libcairo.2.dylib lib/libpixman-1.0.dylib; do
        f="$prefix/$lib"
        id="$(macho_id "$f")"
        if [ -n "$id" ] && ! is_system_dep "$id"; then
            case "$id" in
                "$prefix"/*|@rpath/*) ;;
                *)
                    VALIDATION_REASON="$lib install name '$id' is outside the cross prefix"
                    return 1 ;;
            esac
        fi
        deps="$(macho_deps "$f")"
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            if is_system_dep "$dep"; then
                continue
            fi
            case "$dep" in
                "$prefix"/*)
                    if [ ! -e "$dep" ]; then
                        VALIDATION_REASON="$lib depends on missing file $dep"
                        return 1
                    fi
                    ;;
                *)
                    VALIDATION_REASON="$lib has non-system dependency outside the cross prefix: $dep"
                    return 1
                    ;;
            esac
        done <<EOF
$deps
EOF
        # Reject absolute LC_RPATH entries pointing outside the prefix.
        local rp rps
        rps="$("$OTOOL_BIN" -l "$f" | awk '/cmd LC_RPATH/{f=1;next} f && / path /{print $2; f=0}')"
        while IFS= read -r rp; do
            [ -n "$rp" ] || continue
            case "$rp" in
                @loader_path*|@executable_path*) ;;
                "$prefix"/*) ;;
                *)
                    VALIDATION_REASON="$lib has rpath outside the cross prefix: $rp"
                    return 1 ;;
            esac
        done <<EOF
$rps
EOF
    done
    return 0
}

write_meson_cross_file() {
    local out="$1" target="$2"
    local cpu family
    case "$target" in
        arm64)
            cpu="arm64"; family="arm" ;;
        x86_64)
            cpu="x86_64"; family="x86_64" ;;
        *) die "Unsupported target for meson cross file: $target" ;;
    esac
    mkdir -p "$(dirname "$out")" || die "Cannot create meson cross-file directory"
    # Target CFLAGS/LDFLAGS (-arch/-isysroot/-I/-L) are supplied through the
    # environment (exported by build_cross_gui), matching the proven cross
    # build configuration. Do not set sys_root: prefix paths are absolute and
    # must not be relocated under the SDK.
    {
        printf '[binaries]\n'
        printf "c = '%s'\n" "$CC_BIN"
        printf "cpp = '%s'\n" "$CXX_BIN"
        printf "ar = '%s'\n" "$AR_BIN"
        printf "strip = '%s'\n" "$STRIP_BIN"
        printf "pkg-config = '%s'\n" "$PC_CROSS_WRAPPER"
        printf '\n[host_machine]\n'
        printf "system = 'darwin'\n"
        printf "cpu = '%s'\n" "$cpu"
        printf "cpu_family = '%s'\n" "$family"
        printf "endian = 'little'\n"
    } > "$out" || die "Cannot write meson cross file: $out"
}

build_cross_gui() {
    local target="$1" prefix="$2"
    local logf="$prefix/build.log"
    local flag
    case "$target" in
        arm64) flag="arm64" ;;
        x86_64) flag="x86_64" ;;
        *) die "Unsupported cross architecture: $target" ;;
    esac
    hr; log "Building cross-arch ($target) GUI libraries -> $prefix"
    log "  (build log: $logf)"
    mkdir -p "$prefix/src" "$CACHE_DIR" || die "Cannot create cross build directories"
    : > "$logf" || die "Cannot write build log: $logf"

    build_impl() {
        local target="$1" prefix="$2" flag="$3"
        local work="$prefix/src" host_triplet build_triplet cc_t cxx_t cflags_t ldflags_t cppflags_t
        local logf="$prefix/build.log"
        host_triplet="$(cross_triplet "$target")"
        build_triplet="$(cross_triplet "$HOST_ARCH")"
        cc_t="$CC_BIN -arch $flag -isysroot $SDK_PATH"
        cxx_t="$CXX_BIN -arch $flag -isysroot $SDK_PATH"
        cflags_t="-arch $flag -isysroot $SDK_PATH -I$prefix/include -O2"
        cppflags_t="-I$prefix/include"
        ldflags_t="-arch $flag -isysroot $SDK_PATH -L$prefix/lib"

        export CC="$cc_t" CXX="$cxx_t" CFLAGS="$cflags_t" CXXFLAGS="$cflags_t"
        export CPPFLAGS="$cppflags_t" LDFLAGS="$ldflags_t"
        export AR="$AR_BIN" RANLIB="$RANLIB_BIN" LD="$LD_BIN" STRIP="$STRIP_BIN"
        export PKG_CONFIG="$PC_CROSS_WRAPPER"
        export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig:$prefix/share/pkgconfig"
        export PKG_CONFIG_PATH=""
        unset MACOSX_DEPLOYMENT_TARGET || true

        log "  target: $target, host triplet: $host_triplet, build triplet: $build_triplet"
        log "  prefix: $prefix"

        ensure_source() {
            local tarname="$1" url="$2" topdir="$3" marker="$4"
            local tb="$CACHE_DIR/$tarname" part="$CACHE_DIR/$tarname.part"
            if [ -s "$tb" ]; then
                log "    using cached $tarname"
            else
                log "    downloading $tarname"
                rm -f "$part"
                if ! "$CURL_BIN" -fsSL --retry 3 --retry-delay 2 -o "$part" "$url"; then
                    rm -f "$part"
                    die "Download failed: $url"
                fi
                mv "$part" "$tb" || die "Cannot store cached archive: $tb"
            fi
            rm -rf "$work/$topdir"
            if ! "$TAR_BIN" -xf "$tb" -C "$work"; then
                die "Failed to extract $tarname (corrupt or unsupported archive)"
            fi
            [ -d "$work/$topdir" ] || die "Unexpected archive layout for $tarname: expected top-level directory '$topdir'"
            [ -e "$work/$topdir/$marker" ] || die "Extracted $tarname lacks expected file '$marker'"
            log "    prepared $work/$topdir"
        }

        run_configure_install() {
            local dir="$1"; shift
            (
                cd "$dir" || exit 1
                ./configure --prefix="$prefix" --build="$build_triplet" --host="$host_triplet" --disable-shared --enable-static "$@" &&
                "$MAKE_BIN" -j"$JOBS" &&
                "$MAKE_BIN" install
            ) || die "configure/build/install failed for $(basename "$dir")"
        }

        # 1. zlib (static; hand-written configure, cross flags supplied via env)
        ensure_source "zlib-1.3.1.tar.gz" "https://zlib.net/fossils/zlib-1.3.1.tar.gz" "zlib-1.3.1" "configure"
        log "  building zlib"
        (
            cd "$work/zlib-1.3.1" || exit 1
            ./configure --prefix="$prefix" --static &&
            "$MAKE_BIN" -j"$JOBS" &&
            "$MAKE_BIN" install
        ) || die "configure/build/install failed for zlib-1.3.1"

        # 2. expat (static)
        ensure_source "expat-2.6.4.tar.gz" "https://github.com/libexpat/libexpat/releases/download/R_2_6_4/expat-2.6.4.tar.gz" "expat-2.6.4" "configure"
        log "  building expat"
        run_configure_install "$work/expat-2.6.4" --without-xmlwf --without-examples --without-tests

        # 3. freetype (static, optional deps disabled for deterministic archive)
        ensure_source "freetype-2.14.3.tar.gz" "https://downloads.sourceforge.net/project/freetype/freetype2/2.14.3/freetype-2.14.3.tar.gz" "freetype-2.14.3" "configure"
        log "  building freetype"
        run_configure_install "$work/freetype-2.14.3" \
            --without-zlib --without-bzip2 --without-png --without-harfbuzz --without-brotli

        # 4. libpng (static, using our zlib)
        ensure_source "libpng-1.6.43.tar.gz" "https://downloads.sourceforge.net/project/libpng/libpng16/1.6.43/libpng-1.6.43.tar.gz" "libpng-1.6.43" "configure"
        log "  building libpng"
        run_configure_install "$work/libpng-1.6.43" --with-zlib-prefix="$prefix"

        # 5. fontconfig (static, using our freetype/expat via target pkg-config)
        ensure_source "fontconfig-2.15.0.tar.gz" "https://www.freedesktop.org/software/fontconfig/release/fontconfig-2.15.0.tar.gz" "fontconfig-2.15.0" "configure"
        log "  building fontconfig"
        run_configure_install "$work/fontconfig-2.15.0" --disable-docs --disable-docbook --without-add-fonts
        # cairo's meson build links the static fontconfig archive using the
        # non-static pkg-config --libs output. Promote expat to a public
        # requirement so -lexpat is emitted on cairo's link line.
        local fc_pc="$prefix/lib/pkgconfig/fontconfig.pc"
        /usr/bin/sed -i '' 's/^Requires\.private:[[:space:]]*expat[[:space:]]*$/Requires: expat/' "$fc_pc" \
            || die "Failed to update $fc_pc for static linking"
        if ! "$PC_CROSS_WRAPPER" --libs fontconfig 2>/dev/null | grep -q -e '-lexpat'; then
            die "fontconfig.pc does not expose -lexpat for static linking"
        fi

        # 6. pixman (shared, meson)
        ensure_source "pixman-0.43.4.tar.gz" "https://www.cairographics.org/releases/pixman-0.43.4.tar.gz" "pixman-0.43.4" "meson.build"
        log "  building pixman"
        local crossfile="$WRAPPER_DIR/meson-cross-$target.txt"
        write_meson_cross_file "$crossfile" "$target" "$prefix"

        (
            cd "$work/pixman-0.43.4" || exit 1
            rm -rf builddir
            "$MESON_BIN" setup builddir --cross-file "$crossfile" --prefix="$prefix" --libdir=lib \
                -Dsse2=disabled -Dssse3=disabled -Darm-simd=disabled -Dneon=disabled -Da64-neon=disabled \
                -Dtests=disabled -Dgtk=disabled -Dlibpng=disabled -Ddemos=disabled &&
            "$MESON_BIN" compile -C builddir -j"$JOBS" &&
            "$MESON_BIN" install -C builddir
        ) || die "meson build/install failed for pixman-0.43.4"

        # 7. cairo (shared, meson; static deps absorbed)
        ensure_source "cairo-1.18.4.tar.xz" "https://www.cairographics.org/releases/cairo-1.18.4.tar.xz" "cairo-1.18.4" "meson.build"
        log "  building cairo"
        write_meson_cross_file "$crossfile" "$target" "$prefix"
        (
            cd "$work/cairo-1.18.4" || exit 1
            rm -rf builddir
            "$MESON_BIN" setup builddir --cross-file "$crossfile" --prefix="$prefix" --libdir=lib \
                -Dzlib=enabled -Dpng=enabled -Dfreetype=enabled -Dfontconfig=enabled \
                -Dxlib=disabled -Dxcb=disabled -Dxlib-xcb=disabled -Dquartz=enabled \
                -Dtests=disabled -Dgtk_doc=false -Dgtk2-utils=disabled \
                -Dglib=disabled -Dlzo=disabled -Dtee=disabled -Dspectre=disabled -Dsymbol-lookup=disabled &&
            "$MESON_BIN" compile -C builddir -j"$JOBS" &&
            "$MESON_BIN" install -C builddir
        ) || die "meson build/install failed for cairo-1.18.4"

        log "  all cross GUI components built and installed into $prefix"
    }

    local rc=0
    set +e
    build_impl "$target" "$prefix" "$flag" 2>&1 | tee -a "$logf"
    rc="${PIPESTATUS[0]}"
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "----- last 40 lines of $logf -----" >&2
        tail -n 40 "$logf" >&2 || true
        die "Cross-arch ($target) GUI library build failed (exit $rc). Full log: $logf"
    fi
    if ! validate_cross_prefix "$prefix" "$target"; then
        die "Cross-arch ($target) GUI build produced an invalid prefix ($prefix): $VALIDATION_REASON"
    fi
    log "  cross GUI libs built and validated in $prefix"
}

resolve_cross_prefix() {
    local target="$1"
    PC_CROSS_WRAPPER="$WRAPPER_DIR/pc-cross-$target"

    if [ -n "$CROSS_PREFIX_OVERRIDE" ]; then
        log "Validating explicit --cross-prefix $CROSS_PREFIX_OVERRIDE for $target"
        if ! validate_cross_prefix "$CROSS_PREFIX_OVERRIDE" "$target"; then
            die "Invalid --cross-prefix '$CROSS_PREFIX_OVERRIDE' for $target: $VALIDATION_REASON"
        fi
        CROSS_GUI_RESOLVED="$CROSS_PREFIX_OVERRIDE"
        CROSS_GUI_SOURCE="explicit"
        log "  using validated cross GUI prefix: $CROSS_GUI_RESOLVED"
        return 0
    fi

    if [ "$target" = "arm64" ] && [ -d "$HOME/arm64-libs" ]; then
        if validate_cross_prefix "$HOME/arm64-libs" "$target"; then
            CROSS_GUI_RESOLVED="$HOME/arm64-libs"
            CROSS_GUI_SOURCE="home"
            log "  reusing validated cross GUI prefix: $CROSS_GUI_RESOLVED"
            return 0
        else
            log "  ignoring $HOME/arm64-libs (not a valid $target prefix: $VALIDATION_REASON)"
        fi
    fi

    local local_prefix="$SCRIPT_DIR/cross-gui-$target"
    if [ -d "$local_prefix" ]; then
        if validate_cross_prefix "$local_prefix" "$target"; then
            CROSS_GUI_RESOLVED="$local_prefix"
            CROSS_GUI_SOURCE="local"
            log "  reusing validated cross GUI prefix: $CROSS_GUI_RESOLVED"
            return 0
        else
            log "  existing $local_prefix is invalid for $target ($VALIDATION_REASON); rebuilding it"
        fi
    fi

    if [ "$NO_CROSS_BUILD" -eq 1 ]; then
        die "Cross-arch ($target) GUI libraries are missing or invalid and --no-cross-build was specified. Omit --no-cross-build to build them, or pass a valid --cross-prefix DIR."
    fi

    write_pc_wrapper "$PC_CROSS_WRAPPER" "$local_prefix/lib/pkgconfig:$local_prefix/share/pkgconfig"
    rm -rf "$local_prefix"
    mkdir -p "$local_prefix" || die "Cannot create cross prefix directory: $local_prefix"
    build_cross_gui "$target" "$local_prefix"
    CROSS_GUI_RESOLVED="$local_prefix"
    CROSS_GUI_SOURCE="built"
    log "  cross GUI prefix ready: $CROSS_GUI_RESOLVED"
}

# ----------------------------------------------------------------------------
# Clean, configure and build both architecture slices
# ----------------------------------------------------------------------------
build_dir_for_arch() {
    case "$1" in
        x86_64) printf '%s\n' "$SOURCE_DIR/.build-x86_64" ;;
        arm64)  printf '%s\n' "$SOURCE_DIR/.build-arm64" ;;
        *) die "Unsupported architecture: $1" ;;
    esac
}

config_for_arch() {
    printf '%s/config.mk\n' "$(build_dir_for_arch "$1")"
}

clean_build_dirs() {
    hr; log "Cleaning build directories and configs"
    rm -rf "$SOURCE_DIR/.build-x86_64" "$SOURCE_DIR/.build-arm64" \
           "$SOURCE_DIR/.build" \
           "$SOURCE_DIR/.config.mk" "$SOURCE_DIR/arm64.config.mk"
}

cfg_get() {
    local file="$1" key="$2"
    { grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- ; } || true
}

cfg_require_nonempty() {
    local file="$1" key="$2" val
    val="$(cfg_get "$file" "$key")"
    if [ -z "$val" ]; then
        die "Generated config $file has empty/missing $key (GUI pkg-config or build configuration failure)"
    fi
}

cfg_require_contains() {
    local file="$1" key="$2" needle="$3" val
    val="$(cfg_get "$file" "$key")"
    case "$val" in
        *"$needle"*) ;;
        *) die "Generated config $file: $key does not contain '$needle' (got: $val)" ;;
    esac
}

validate_generated_config() {
    local arch="$1" cfg="$2" cross="$3"
    local tarch host_make_arch features fpad req forb flag_base
    tarch="$(normalize_make_arch "$arch")"
    host_make_arch="$(normalize_make_arch "$HOST_ARCH")"

    [ "$(cfg_get "$cfg" ARCHITECTURE)" = "$tarch" ] || die "Config $cfg: ARCHITECTURE mismatch (got '$(cfg_get "$cfg" ARCHITECTURE)', expected '$tarch')"
    [ "$(cfg_get "$cfg" HOST_ARCHITECTURE)" = "$host_make_arch" ] || die "Config $cfg: HOST_ARCHITECTURE mismatch (got '$(cfg_get "$cfg" HOST_ARCHITECTURE)', expected '$host_make_arch')"

    features="$(cfg_get "$cfg" BUILD_FEATURES)"
    fpad=" $features "
    for req in doc ui vst3; do
        case "$fpad" in
            *" $req "*) ;;
            *) die "Config $cfg: BUILD_FEATURES missing required feature '$req' (got: '$features')" ;;
        esac
    done
    for forb in clap ladspa lv2 vst2; do
        case "$fpad" in
            *" $forb "*) die "Config $cfg: forbidden feature '$forb' is enabled (BUILD_FEATURES='$features'); VST3-only build required" ;;
        esac
    done
    if [ "$cross" = "1" ]; then
        case "$fpad" in
            *" crosscompile "*) ;;
            *) die "Config $cfg: cross build missing 'crosscompile' feature (got: '$features')" ;;
        esac
    else
        case "$fpad" in
            *" crosscompile "*) die "Config $cfg: native build unexpectedly has 'crosscompile' feature" ;;
        esac
    fi

    local tflag hflag
    case "$arch" in
        x86_64) tflag="-march=x86-64" ;;
        arm64) tflag="-march=armv8-a" ;;
    esac
    case "$HOST_ARCH" in
        x86_64) hflag="-march=x86-64" ;;
        arm64) hflag="-march=armv8-a" ;;
    esac

    cfg_require_contains "$cfg" ARCHITECTURE_CFLAGS "-arch $arch"
    cfg_require_contains "$cfg" ARCHITECTURE_CFLAGS "$tflag"
    cfg_require_contains "$cfg" HOST_ARCHITECTURE_CFLAGS "-arch $HOST_ARCH"
    cfg_require_contains "$cfg" HOST_ARCHITECTURE_CFLAGS "$hflag"

    local key
    for key in CFLAGS CXXFLAGS SO_FLAGS EXE_FLAGS; do
        cfg_require_contains "$cfg" "$key" "-arch $arch"
        cfg_require_contains "$cfg" "$key" "$tflag"
    done
    for key in HOST_CFLAGS HOST_CXXFLAGS HOST_SO_FLAGS HOST_EXE_FLAGS; do
        cfg_require_contains "$cfg" "$key" "-arch $HOST_ARCH"
        cfg_require_contains "$cfg" "$key" "$hflag"
    done

    for key in LIBCAIRO_CFLAGS LIBCAIRO_LDFLAGS HOST_LIBCAIRO_CFLAGS HOST_LIBCAIRO_LDFLAGS \
               LIBFONTCONFIG_CFLAGS LIBFONTCONFIG_LDFLAGS \
               LIBFREETYPE_CFLAGS LIBFREETYPE_LDFLAGS; do
        cfg_require_nonempty "$cfg" "$key"
    done

    log "  config validated: ARCH=$tarch HOST=$host_make_arch features='$features'"
    log "    CFLAGS:  $(cfg_get "$cfg" CFLAGS)"
    log "    SO_FLAGS: $(cfg_get "$cfg" SO_FLAGS)"
    log "    cairo:   $(cfg_get "$cfg" LIBCAIRO_LDFLAGS)"
}

generate_config() {
    local arch="$1" cross="$2"
    local bdir cfg tarch host_make_arch target_flags host_flags target_pc="$PC_NATIVE_WRAPPER" host_pc="$PC_NATIVE_WRAPPER"
    bdir="$(build_dir_for_arch "$arch")"
    cfg="$(config_for_arch "$arch")"
    mkdir -p "$bdir" || die "Cannot create build directory: $bdir"
    tarch="$(normalize_make_arch "$arch")"
    host_make_arch="$(normalize_make_arch "$HOST_ARCH")"
    target_flags="$(arch_baseline_flags "$arch")"
    host_flags="$(arch_baseline_flags "$HOST_ARCH")"
    if [ "$cross" = "1" ]; then
        target_pc="$PC_CROSS_WRAPPER"
    fi

    log "Generating config for $arch (cross=$cross): $cfg"
    if [ "$cross" = "1" ]; then
        ( cd "$SOURCE_DIR" && "$MAKE_BIN" -f make/configure.mk config \
            CONFIG="$cfg" BUILDDIR="$bdir" \
            ARCHITECTURE="$tarch" HOST_ARCHITECTURE="$host_make_arch" \
            ARCHITECTURE_CFLAGS="$target_flags" \
            HOST_ARCHITECTURE_CFLAGS="$host_flags" \
            SUB_FEATURES="$SUB_FEATURES" ADD_FEATURES="crosscompile" \
            PKG_CONFIG="$target_pc" HOST_PKG_CONFIG="$host_pc" \
            PHP="$PHP_BIN" HOST_PHP="$PHP_BIN" VERBOSE=0 ) || die "Config generation failed for $arch"
    else
        ( cd "$SOURCE_DIR" && "$MAKE_BIN" -f make/configure.mk config \
            CONFIG="$cfg" BUILDDIR="$bdir" \
            ARCHITECTURE="$tarch" HOST_ARCHITECTURE="$host_make_arch" \
            ARCHITECTURE_CFLAGS="$target_flags" \
            HOST_ARCHITECTURE_CFLAGS="$host_flags" \
            SUB_FEATURES="$SUB_FEATURES" \
            PKG_CONFIG="$target_pc" HOST_PKG_CONFIG="$host_pc" \
            PHP="$PHP_BIN" HOST_PHP="$PHP_BIN" VERBOSE=0 ) || die "Config generation failed for $arch"
    fi
    [ -s "$cfg" ] || die "Config generation produced no config file: $cfg"
    validate_generated_config "$arch" "$cfg" "$cross"
}

require_artifact_arch() {
    local file="$1" arch="$2" label="$3" archs
    [ -f "$file" ] || die "Missing $label artifact: $file"
    archs="$("$LIPO_BIN" -archs "$file" 2>/dev/null || true)"
    [ "$archs" = "$arch" ] || die "$label artifact $file has architecture(s) '$archs', expected '$arch'"
}

build_arch() {
    local arch="$1" cross="$2"
    local cfg bdir so_arch
    bdir="$(build_dir_for_arch "$arch")"
    cfg="$(config_for_arch "$arch")"
    hr; log "Building $arch slice (config: $cfg)"
    mkdir -p "$bdir"

    log "  dsp-lib (runtime SIMD dispatch)..."
    "$MAKE_BIN" -C "$SOURCE_DIR/modules/lsp-dsp-lib/src" all CONFIG="$cfg" -j"$JOBS" \
        || die "dsp-lib build failed for $arch"
    require_artifact_arch "$bdir/target/lsp-dsp-lib/liblsp-dsp-lib-1.1.3.dylib" "$arch" "dsp-lib ($arch)"

    log "  lsp-r3d-metal-lib (Metal backend)..."
    "$MAKE_BIN" -C "$SOURCE_DIR/modules/lsp-r3d-metal-lib/src" all CONFIG="$cfg" -j"$JOBS" \
        || die "Metal library build failed for $arch"
    require_artifact_arch "$bdir/target/lsp-r3d-metal-lib/liblsp-r3d-metal-lib-1.0.0.dylib" "$arch" "Metal library ($arch)"

    log "  lsp-plugin-fw (VST3 + UI)..."
    "$MAKE_BIN" -C "$SOURCE_DIR/modules/lsp-plugin-fw/src" vst3 CONFIG="$cfg" -j"$JOBS" \
        || die "VST3 build failed for $arch"
    require_artifact_arch "$bdir/target/lsp-plugin-fw/lsp-plugins-vst3.dylib" "$arch" "VST3 plugin ($arch)"

    if [ "$cross" = "0" ]; then
        log "  bundling native metadata ($arch)..."
        "$MAKE_BIN" -C "$SOURCE_DIR/modules/lsp-plugin-fw/src" bundle_vst3 CONFIG="$cfg" DESTDIR="$bdir/bundles" -j"$JOBS" \
            || die "bundle_vst3 failed for $arch"
        local base="$bdir/bundles/VST3/lsp-plugins.vst3"
        [ -d "$base" ] || die "Native bundle not created: $base"
        [ -f "$base/Contents/MacOS/lsp-plugins" ] || die "Native bundle missing plugin binary: $base/Contents/MacOS/lsp-plugins"
        [ -f "$base/Contents/Info.plist" ] || die "Native bundle missing Info.plist: $base"
        [ -f "$base/Contents/PkgInfo" ] || die "Native bundle missing PkgInfo: $base"
        [ -f "$base/Contents/Resources/moduleinfo.json" ] || die "Native bundle missing moduleinfo.json: $base"
        require_artifact_arch "$base/Contents/MacOS/lsp-plugins" "$arch" "native bundle plugin"
    fi
}

# ----------------------------------------------------------------------------
# Mach-O helpers and universal bundle assembly
# ----------------------------------------------------------------------------
lipo_archs() {
    "$LIPO_BIN" -archs "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//' || true
}

arch_list_has() {
    case " $1 " in
        *" $2 "*) return 0 ;;
        *) return 1 ;;
    esac
}

macho_deps() {
    local id
    id="$(macho_id "$1")"
    "$OTOOL_BIN" -L "$1" | tail -n +2 \
        | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//' \
        | {
            if [ -n "$id" ]; then
                grep -v -F -x -e "$id" || true
            else
                cat
            fi
        }
}

macho_id() {
    "$OTOOL_BIN" -D "$1" | sed -n '2p' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

macho_rpaths() {
    "$OTOOL_BIN" -l "$1" | awk '
        /cmd LC_RPATH/ { inr=1; next }
        inr && /^[[:space:]]*path / {
            line=$0
            sub(/^[[:space:]]*path /, "", line)
            sub(/[[:space:]]*\(offset [0-9]+\)[[:space:]]*$/, "", line)
            sub(/[[:space:]]+$/, "", line)
            print line
            inr=0
            next
        }
        inr && /Load command/ { inr=0 }
    '
}

copy_thin_arch() {
    local src="$1" arch="$2" dest="$3" archs
    [ -e "$src" ] || die "Missing dependency: $src"
    archs="$(lipo_archs "$src")"
    [ -n "$archs" ] || die "Cannot determine architecture of dependency: $src"
    if [ "$archs" = "$arch" ]; then
        cp -fL "$src" "$dest" || die "Failed to copy dependency $src -> $dest"
    else
        arch_list_has "$archs" "$arch" || die "Dependency $src has architecture(s) '$archs', expected $arch"
        "$LIPO_BIN" -thin "$arch" "$src" -output "$dest" || die "Failed to thin dependency $src ($arch) -> $dest"
    fi
    chmod u+w "$dest" 2>/dev/null || true
}

collect_plugin_closure() {
    local arch="$1" fwdir="$2" plugin_src="$3" metal_src="$4"
    local deps dep base cur queue="$fwdir/.queue" queue_next="$fwdir/.queue.next"

    # Metal library must not pull in any non-system library (it is placed in
    # Contents/MacOS and should only use system frameworks/libraries).
    deps="$(macho_deps "$metal_src")"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        if ! is_system_dep "$dep"; then
            die "Metal library has unexpected non-system dependency: $dep"
        fi
    done <<EOF
$deps
EOF

    : > "$queue"
    # Seed with plugin's direct non-system dependencies.
    deps="$(macho_deps "$plugin_src")"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        if is_system_dep "$dep"; then
            continue
        fi
        case "$dep" in
            /*) ;;
            @rpath/*|@loader_path/*|@executable_path/*)
                base="$(basename "$dep")"
                if [ "$base" = "liblsp-r3d-metal-lib.dylib" ]; then
                    continue
                fi
                die "Plugin has unexpected non-absolute dependency '$dep'"
                ;;
            *) die "Plugin has unsupported dependency '$dep'" ;;
        esac
        base="$(basename "$dep")"
        if [ -e "$fwdir/$base" ]; then
            continue
        fi
        copy_thin_arch "$dep" "$arch" "$fwdir/$base"
        printf '%s\n' "$dep" >> "$queue"
    done <<EOF
$deps
EOF

    # Recursively process every copied library's dependencies.
    while [ -s "$queue" ]; do
        cur="$(sed -n '1p' "$queue")"
        sed '1d' "$queue" > "$queue_next" && mv -f "$queue_next" "$queue"
        deps="$(macho_deps "$cur")"
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            if is_system_dep "$dep"; then
                continue
            fi
            case "$dep" in
                /*) ;;
                @rpath/*|@loader_path/*|@executable_path/*)
                    base="$(basename "$dep")"
                    if [ -e "$fwdir/$base" ]; then
                        continue
                    fi
                    die "Dependency $cur has unresolved non-system dependency '$dep'"
                    ;;
                *) die "Dependency $cur has unsupported dependency '$dep'" ;;
            esac
            base="$(basename "$dep")"
            if [ -e "$fwdir/$base" ]; then
                continue
            fi
            copy_thin_arch "$dep" "$arch" "$fwdir/$base"
            printf '%s\n' "$dep" >> "$queue"
        done <<EOF
$deps
EOF
    done
    rm -f "$queue" "$queue_next"
}

# Rewrite a staged Mach-O slice's dependencies/ID/rpaths.
# role: plugin | metal | lib
rewrite_macho_slice() {
    local file="$1" arch="$2" role="$3" fwdir="$4" metaldir="$5" metalname="$6"
    local deps dep base rps rp need_metal=0

    deps="$(macho_deps "$file")"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        if is_system_dep "$dep"; then
            continue
        fi
        case "$dep" in
            @rpath/*)
                base="${dep#@rpath/}"
                case "$base" in
                    ''|*/*) die "$role has malformed dependency '$dep'" ;;
                esac
                if [ "$role" = "plugin" ] && [ "$base" = "$metalname" ] && [ -e "$metaldir/$base" ]; then
                    need_metal=1
                elif [ -e "$fwdir/$base" ]; then
                    :
                else
                    die "$role has unresolved dependency '$dep'"
                fi
                ;;
            /*)
                base="$(basename "$dep")"
                if [ "$role" = "plugin" ] && [ "$base" = "$metalname" ] && [ -e "$metaldir/$base" ]; then
                    "$INSTALL_NAME_TOOL_BIN" -change "$dep" "@rpath/$base" "$file" \
                        || die "install_name_tool failed rewriting '$dep' in $file"
                    need_metal=1
                elif [ -e "$fwdir/$base" ]; then
                    "$INSTALL_NAME_TOOL_BIN" -change "$dep" "@rpath/$base" "$file" \
                        || die "install_name_tool failed rewriting '$dep' in $file"
                else
                    die "$role dependency $dep was not bundled for this slice"
                fi
                ;;
            *)
                die "$role has unsupported dependency '$dep'"
                ;;
        esac
    done <<EOF
$deps
EOF

    rps="$(macho_rpaths "$file")"
    while IFS= read -r rp; do
        [ -n "$rp" ] || continue
        "$INSTALL_NAME_TOOL_BIN" -delete_rpath "$rp" "$file" \
            || die "install_name_tool failed deleting rpath '$rp' in $file"
    done <<EOF
$rps
EOF

    case "$role" in
        plugin)
            "$INSTALL_NAME_TOOL_BIN" -id "@rpath/lsp-plugins" "$file" \
                || die "install_name_tool failed setting plugin ID in $file"
            "$INSTALL_NAME_TOOL_BIN" -add_rpath "@loader_path/../Frameworks/$arch" "$file" \
                || die "install_name_tool failed adding Frameworks rpath to $file"
            if [ "$need_metal" = "1" ]; then
                "$INSTALL_NAME_TOOL_BIN" -add_rpath "@loader_path" "$file" \
                    || die "install_name_tool failed adding @loader_path rpath to $file"
            fi
            ;;
        metal)
            "$INSTALL_NAME_TOOL_BIN" -id "@rpath/$metalname" "$file" \
                || die "install_name_tool failed setting Metal ID in $file"
            "$INSTALL_NAME_TOOL_BIN" -add_rpath "@loader_path" "$file" \
                || die "install_name_tool failed adding rpath to $file"
            ;;
        lib)
            "$INSTALL_NAME_TOOL_BIN" -id "@rpath/$(basename "$file")" "$file" \
                || die "install_name_tool failed setting ID in $file"
            "$INSTALL_NAME_TOOL_BIN" -add_rpath "@loader_path" "$file" \
                || die "install_name_tool failed adding rpath to $file"
            ;;
        *)
            die "Internal error: unknown Mach-O role '$role'"
            ;;
    esac
}

assemble_universal() {
    hr; log "Assembling universal VST3 bundle"
    local native_bdir base stage out arch bdir plugin_src metal_src libroot sdir f count total_docs
    native_bdir="$(build_dir_for_arch "$HOST_ARCH")"
    base="$native_bdir/bundles/VST3/lsp-plugins.vst3"
    [ -d "$base" ] || die "Native bundle not found: $base"
    [ -f "$base/Contents/Info.plist" ] || die "Native bundle missing Info.plist: $base"
    [ -f "$base/Contents/PkgInfo" ] || die "Native bundle missing PkgInfo: $base"
    [ -f "$base/Contents/Resources/moduleinfo.json" ] || die "Native bundle missing Resources/moduleinfo.json: $base"

    stage="$TMP_WORK/assemble"
    rm -rf "$stage"
    mkdir -p "$stage" || die "Cannot create assembly staging directory: $stage"

    out="$OUTPUT_DIR/lsp-plugins.vst3"
    rm -rf "$out" || die "Cannot remove old output bundle: $out"
    mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources" "$out/Contents/Frameworks" \
        || die "Cannot create output bundle directories: $out"

    for arch in x86_64 arm64; do
        bdir="$(build_dir_for_arch "$arch")"
        plugin_src="$bdir/target/lsp-plugin-fw/lsp-plugins-vst3.dylib"
        metal_src="$bdir/target/lsp-r3d-metal-lib/liblsp-r3d-metal-lib-1.0.0.dylib"
        [ -f "$plugin_src" ] || die "Missing VST3 plugin artifact for $arch: $plugin_src"
        [ -f "$metal_src" ] || die "Missing Metal library artifact for $arch: $metal_src"
        if [ "$arch" = "$HOST_ARCH" ]; then
            libroot="$NATIVE_LIBDIR"
        else
            libroot="$CROSS_GUI_RESOLVED/lib"
        fi
        [ -d "$libroot" ] || die "GUI library root not found for $arch: $libroot"

        sdir="$stage/$arch"
        mkdir -p "$sdir/fw" || die "Cannot create staging directory: $sdir/fw"
        cp -f "$plugin_src" "$sdir/lsp-plugins" || die "Cannot stage plugin for $arch"
        cp -f "$metal_src" "$sdir/liblsp-r3d-metal-lib.dylib" || die "Cannot stage Metal library for $arch"
        chmod u+w "$sdir/lsp-plugins" "$sdir/liblsp-r3d-metal-lib.dylib" 2>/dev/null || true

        collect_plugin_closure "$arch" "$sdir/fw" "$plugin_src" "$metal_src"
        rewrite_macho_slice "$sdir/lsp-plugins" "$arch" plugin "$sdir/fw" "$sdir" "liblsp-r3d-metal-lib.dylib"
        rewrite_macho_slice "$sdir/liblsp-r3d-metal-lib.dylib" "$arch" metal "$sdir/fw" "$sdir" "liblsp-r3d-metal-lib.dylib"

        count=0
        for f in "$sdir/fw"/*.dylib; do
            [ -f "$f" ] || continue
            rewrite_macho_slice "$f" "$arch" lib "$sdir/fw" "$sdir" "liblsp-r3d-metal-lib.dylib"
            count=$((count + 1))
        done
        [ "$count" -gt 0 ] || die "No GUI libraries were collected for $arch (from $libroot)"
        mkdir -p "$out/Contents/Frameworks/$arch" || die "Cannot create Frameworks/$arch"
        cp -f "$sdir"/fw/*.dylib "$out/Contents/Frameworks/$arch/" || die "Cannot copy GUI libraries for $arch"
        log "  $arch: bundled $count GUI dylib(s) from $libroot"
    done

    "$LIPO_BIN" -create -output "$out/Contents/MacOS/lsp-plugins" \
        "$stage/x86_64/lsp-plugins" "$stage/arm64/lsp-plugins" \
        || die "lipo failed creating universal plugin binary"
    "$LIPO_BIN" -create -output "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib" \
        "$stage/x86_64/liblsp-r3d-metal-lib.dylib" "$stage/arm64/liblsp-r3d-metal-lib.dylib" \
        || die "lipo failed creating universal Metal library"
    chmod u+w "$out/Contents/MacOS/lsp-plugins" "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib" 2>/dev/null || true

    # VST3 metadata from the native upstream bundle.
    cp -f "$base/Contents/Info.plist" "$out/Contents/Info.plist" || die "Cannot copy Info.plist"
    cp -f "$base/Contents/PkgInfo" "$out/Contents/PkgInfo" || die "Cannot copy PkgInfo"
    cp -R "$base/Contents/Resources/." "$out/Contents/Resources/" || die "Cannot copy bundle Resources"

    # Embed documentation directly under Contents/Documentation.
    mkdir -p "$out/Contents/Documentation" || die "Cannot create Contents/Documentation"
    cp -R "$DOC_DIR/." "$out/Contents/Documentation/" || die "Cannot copy documentation"
    [ -f "$out/Contents/Documentation/html/controls.html" ] || die "Copied documentation lacks html/controls.html"
    [ ! -e "$out/Contents/Documentation/lsp-plugins-doc" ] || die "Documentation was nested under lsp-plugins-doc/"
    total_docs="$(find "$out/Contents/Documentation" -type f 2>/dev/null | wc -l | tr -d ' ')"
    [ "$total_docs" -gt 0 ] || die "Copied documentation is empty"

    # Sign every nested dylib, the plugin binary, then the bundle itself.
    rm -rf "$out/Contents/_CodeSignature"
    for f in "$out/Contents/Frameworks/x86_64"/*.dylib \
             "$out/Contents/Frameworks/arm64"/*.dylib \
             "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib"; do
        [ -f "$f" ] || continue
        "$CODESIGN_BIN" --force --sign - "$f" >/dev/null 2>&1 \
            || die "codesign failed for $f"
    done
    "$CODESIGN_BIN" --force --sign - "$out/Contents/MacOS/lsp-plugins" >/dev/null 2>&1 \
        || die "codesign failed for plugin binary"
    "$CODESIGN_BIN" --force --sign - "$out" >/dev/null 2>&1 \
        || die "codesign failed for bundle $out"
    log "  signed: $out"
}

# ----------------------------------------------------------------------------
# Bundle verification: static Mach-O checks + runtime harness + DYLD audit
# ----------------------------------------------------------------------------
RT_HARNESS=""

prepare_runtime_harness() {
    local dir="$TMP_WORK/runtime"
    local src="$dir/harness.c" out="$dir/harness"
    mkdir -p "$dir" || die "Cannot create runtime test directory"
    cat > "$src" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>

typedef void *(*factory_fn_t)(int);

int main(int argc, char **argv)
{
    if (argc != 3)
    {
        fprintf(stderr, "usage: %s <plugin> <metal>\n", argv[0]);
        return 2;
    }

    void *ph = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (ph == NULL)
    {
        fprintf(stderr, "ERROR: dlopen plugin failed: %s\n", dlerror());
        return 10;
    }

    void *pf = dlsym(ph, "GetPluginFactory");
    if (pf == NULL)
        pf = dlsym(ph, "_GetPluginFactory");
    if (pf == NULL)
    {
        fprintf(stderr, "ERROR: GetPluginFactory symbol not found\n");
        return 11;
    }

    void *mh = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
    if (mh == NULL)
    {
        fprintf(stderr, "ERROR: dlopen metal failed: %s\n", dlerror());
        return 12;
    }

    void *fac = dlsym(mh, "lsp_r3d_factory");
    void *ifv = dlsym(mh, "lsp_r3d_iface_version");
    void *mv  = dlsym(mh, "lsp_module_version");
    if ((fac == NULL) || (ifv == NULL) || (mv == NULL))
    {
        fprintf(stderr, "ERROR: missing metal symbols (factory=%p iface=%p module=%p)\n",
            fac, ifv, mv);
        return 13;
    }

    factory_fn_t factory = (factory_fn_t) fac;
    void *f0 = factory(0);
    if (f0 == NULL)
    {
        fprintf(stderr, "ERROR: lsp_r3d_factory(0) returned NULL\n");
        return 14;
    }

    printf("runtime OK: GetPluginFactory=%p metal_factory0=%p\n", pf, f0);
    return 0;
}
EOF
    "$CC_BIN" -arch "$HOST_ARCH" -isysroot "$SDK_PATH" -O0 -Wall -Wextra \
        -o "$out" "$src" || die "Failed to compile runtime verification harness"
    [ -x "$out" ] || die "Runtime verification harness was not produced"
    RT_HARNESS="$out"
}

check_macho_slice() {
    local file="$1" arch="$2" role="$3" fwdir="$4" metaldir="$5" metalname="$6"
    local archs id expected_id deps dep base rps rp saw_fw=0 saw_loader=0 has_metal_dep=0

    [ -f "$file" ] || die "Missing Mach-O slice file: $file"
    archs="$(lipo_archs "$file")"
    [ "$archs" = "$arch" ] || die "$role ($file) has architecture(s) '$archs', expected $arch"

    id="$(macho_id "$file")"
    [ -n "$id" ] || die "$role ($file) has no LC_ID_DYLIB"
    case "$role" in
        plugin) expected_id="@rpath/lsp-plugins" ;;
        metal)  expected_id="@rpath/$metalname" ;;
        lib:*)
            base="${role#lib:}"
            [ "$(basename "$file")" = "$base" ] \
                || die "Internal verification error: $file does not match $role"
            expected_id="@rpath/$base"
            ;;
        *) die "Internal verification error: unknown role '$role'" ;;
    esac
    [ "$id" = "$expected_id" ] || die "$role ($file) has install name '$id', expected '$expected_id'"

    deps="$(macho_deps "$file")"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        if is_system_dep "$dep"; then
            continue
        fi
        if [ "$role" = "metal" ]; then
            die "metal ($arch) has unexpected non-system dependency: $dep"
        fi
        case "$dep" in
            @rpath/*)
                base="${dep#@rpath/}"
                case "$base" in
                    ''|*/*) die "$role has malformed dependency '$dep'" ;;
                esac
                if [ "$role" = "plugin" ] && [ "$base" = "$metalname" ]; then
                    [ -f "$metaldir/$base" ] || die "$role has unresolved dependency '$dep'"
                    has_metal_dep=1
                else
                    [ -f "$fwdir/$base" ] \
                        || die "$role has unresolved dependency '$dep' (missing Frameworks/$arch/$base)"
                fi
                ;;
            /*)
                die "$role has absolute non-system dependency: $dep"
                ;;
            *)
                die "$role has unsupported dependency: $dep"
                ;;
        esac
    done <<EOF
$deps
EOF

    rps="$(macho_rpaths "$file")"
    while IFS= read -r rp; do
        [ -n "$rp" ] || continue
        case "$rp" in
            "@loader_path/../Frameworks/$arch")
                if [ "$role" = "plugin" ]; then
                    saw_fw=$((saw_fw + 1))
                else
                    die "$role has unexpected rpath: $rp"
                fi
                ;;
            "@loader_path")
                saw_loader=$((saw_loader + 1))
                ;;
            *)
                die "$role has unexpected rpath: $rp"
                ;;
        esac
    done <<EOF
$rps
EOF

    case "$role" in
        plugin)
            [ "$saw_fw" -eq 1 ] \
                || die "plugin ($arch) needs exactly one @loader_path/../Frameworks/$arch rpath (found $saw_fw)"
            if [ "$has_metal_dep" -eq 1 ]; then
                [ "$saw_loader" -eq 1 ] || die "plugin ($arch) depends on Metal but lacks @loader_path rpath"
            else
                [ "$saw_loader" -eq 0 ] || die "plugin ($arch) has unexpected @loader_path rpath"
            fi
            ;;
        metal)
            [ "$saw_loader" -eq 1 ] \
                || die "metal ($arch) needs exactly one @loader_path rpath (found $saw_loader)"
            [ "$saw_fw" -eq 0 ] || die "metal ($arch) has unexpected Frameworks rpath"
            ;;
        lib:*)
            [ "$saw_loader" -eq 1 ] \
                || die "$role ($arch) needs exactly one @loader_path rpath (found $saw_loader)"
            [ "$saw_fw" -eq 0 ] || die "$role ($arch) has unexpected Frameworks rpath"
            ;;
    esac
}

verify_arch_slice() {
    local bundle="$1" arch="$2"
    local vdir="$TMP_WORK/verify/$arch"
    local plugin="$bundle/Contents/MacOS/lsp-plugins"
    local metal="$bundle/Contents/MacOS/liblsp-r3d-metal-lib.dylib"
    local fw="$bundle/Contents/Frameworks/$arch"
    local f base count=0

    rm -rf "$vdir"
    mkdir -p "$vdir" || die "Cannot create verification temp dir"
    "$LIPO_BIN" -thin "$arch" "$plugin" -output "$vdir/lsp-plugins" \
        || die "Cannot extract $arch plugin slice"
    "$LIPO_BIN" -thin "$arch" "$metal" -output "$vdir/liblsp-r3d-metal-lib.dylib" \
        || die "Cannot extract $arch Metal slice"

    [ -d "$fw" ] || die "Missing per-arch Frameworks directory: $fw"
    [ -f "$fw/libcairo.2.dylib" ] || die "Missing $arch GUI library libcairo.2.dylib in $fw"
    [ -f "$fw/libpixman-1.0.dylib" ] || die "Missing $arch GUI library libpixman-1.0.dylib in $fw"

    check_macho_slice "$vdir/lsp-plugins" "$arch" plugin "$fw" "$vdir" "liblsp-r3d-metal-lib.dylib"
    check_macho_slice "$vdir/liblsp-r3d-metal-lib.dylib" "$arch" metal "$fw" "$vdir" "liblsp-r3d-metal-lib.dylib"
    for f in "$fw"/*.dylib; do
        [ -f "$f" ] || continue
        base="$(basename "$f")"
        check_macho_slice "$f" "$arch" "lib:$base" "$fw" "$vdir" "liblsp-r3d-metal-lib.dylib"
        count=$((count + 1))
    done
    [ "$count" -gt 0 ] || die "No bundled GUI dylibs found for $arch in $fw"
    log "  $arch structural checks: OK ($count GUI dylibs)"
}

verify_runtime() {
    local bundle="$1" arch="$2"
    local plugin="$bundle/Contents/MacOS/lsp-plugins"
    local metal="$bundle/Contents/MacOS/liblsp-r3d-metal-lib.dylib"
    local other rtlog outlog loaded rtharness_real p rel rc=0
    local plugin_loaded=0 metal_loaded=0 cairo_loaded=0 pixman_loaded=0

    [ -n "$RT_HARNESS" ] || prepare_runtime_harness
    [ -x "$RT_HARNESS" ] || die "Runtime verification harness missing"
    rtharness_real="$(cd "$(dirname "$RT_HARNESS")" && pwd -P)/$(basename "$RT_HARNESS")"
    other="$(other_arch "$arch")"

    rtlog="$TMP_WORK/runtime-dyld.log"
    outlog="$TMP_WORK/runtime-out.log"
    loaded="$TMP_WORK/runtime-loaded.txt"
    rm -f "$rtlog" "$outlog" "$loaded"

    set +e
    DYLD_PRINT_LIBRARIES=1 "$RT_HARNESS" "$plugin" "$metal" > "$outlog" 2> "$rtlog"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "----- runtime harness stdout -----" >&2
        cat "$outlog" >&2 || true
        printf '%s\n' "----- runtime harness stderr (tail) -----" >&2
        tail -n 40 "$rtlog" >&2 || true
        die "Runtime harness failed for $arch slice (exit $rc)"
    fi

    [ -s "$rtlog" ] || die "DYLD_PRINT_LIBRARIES produced no output (cannot audit loaded libraries)"
    sed -n 's/^dyld\[[0-9][0-9]*\]: [^ ]* //p' "$rtlog" | sort -u > "$loaded" \
        || die "Failed to parse DYLD_PRINT_LIBRARIES output"
    [ -s "$loaded" ] || die "No loaded libraries parsed from DYLD_PRINT_LIBRARIES output"

    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if is_system_dep "$p"; then
            continue
        fi
        if [ "$p" = "$RT_HARNESS" ] || [ "$p" = "$rtharness_real" ]; then
            continue
        fi
        case "$p" in
            "$bundle/Contents/MacOS/lsp-plugins")
                plugin_loaded=1
                ;;
            "$bundle/Contents/MacOS/liblsp-r3d-metal-lib.dylib")
                metal_loaded=1
                ;;
            "$bundle/Contents/Frameworks/$arch/"*)
                rel="${p#"$bundle/Contents/Frameworks/$arch/"}"
                case "$rel" in
                    ''|*/*) die "Unexpected loaded path under Frameworks/$arch: $p" ;;
                esac
                [ -f "$p" ] || die "Runtime loaded library not found: $p"
                if [ "$rel" = "libcairo.2.dylib" ]; then
                    cairo_loaded=1
                elif [ "$rel" = "libpixman-1.0.dylib" ]; then
                    pixman_loaded=1
                fi
                ;;
            "$bundle/Contents/Frameworks/$other/"*)
                die "Runtime loaded wrong-architecture library: $p"
                ;;
            *)
                die "Runtime loaded external/unexpected library: $p"
                ;;
        esac
    done < "$loaded"

    [ "$plugin_loaded" -eq 1 ] || die "Runtime audit: plugin was not loaded from bundle: $plugin"
    [ "$metal_loaded" -eq 1 ] || die "Runtime audit: Metal library was not loaded from bundle: $metal"
    [ "$cairo_loaded" -eq 1 ] \
        || die "Runtime audit: GUI libcairo.2.dylib not loaded from Contents/Frameworks/$arch"
    [ "$pixman_loaded" -eq 1 ] \
        || die "Runtime audit: GUI libpixman-1.0.dylib not loaded from Contents/Frameworks/$arch"
    log "  runtime ($arch): GetPluginFactory + Metal factory OK; only bundle/system libraries loaded"
}

verify_bundle() {
    local bundle="$1"
    local bundir bundle_name
    bundir="$(cd "$(dirname "$bundle")" && pwd -P)" || die "Cannot resolve bundle parent: $bundle"
    bundle_name="$(basename "$bundle")"
    bundle="$bundir/$bundle_name"
    [ -d "$bundle" ] || die "Bundle directory not found: $bundle"

    hr; log "Verifying bundle: $bundle"

    local info="$bundle/Contents/Info.plist"
    local pkg="$bundle/Contents/PkgInfo"
    local modinfo="$bundle/Contents/Resources/moduleinfo.json"
    [ -s "$info" ] || die "Missing/empty Info.plist: $info"
    [ -s "$pkg" ] || die "Missing/empty PkgInfo: $pkg"
    [ -s "$modinfo" ] || die "Missing/empty Resources/moduleinfo.json: $modinfo"
    "$PLUTIL_BIN" -lint "$info" >/dev/null 2>&1 || die "Info.plist failed plutil lint: $info"
    local exe
    exe="$("$PLUTIL_BIN" -extract CFBundleExecutable raw -o - "$info" 2>/dev/null || true)"
    [ "$exe" = "lsp-plugins" ] || die "Info.plist CFBundleExecutable is '$exe', expected 'lsp-plugins'"
    case "$(cat "$pkg")" in
        BNDL*) ;;
        *) die "Unexpected PkgInfo contents in $pkg" ;;
    esac
    "$PHP_BIN" -r 'if (!is_array(json_decode(file_get_contents($argv[1]), true))) { exit(1); }' "$modinfo" \
        >/dev/null 2>&1 || die "moduleinfo.json is not valid JSON: $modinfo"

    local doc="$bundle/Contents/Documentation"
    [ -f "$doc/html/controls.html" ] || die "Missing UI manual: $doc/html/controls.html"
    [ ! -e "$doc/lsp-plugins-doc" ] || die "Documentation must not be nested under lsp-plugins-doc/"
    local doc_plugins=0 src_plugins=0 p dest_files src_files
    for p in "$doc"/html/plugins/*.html; do
        [ -f "$p" ] || continue
        doc_plugins=$((doc_plugins + 1))
    done
    [ "$doc_plugins" -gt 0 ] || die "Missing plugin manuals under $doc/html/plugins/*.html"
    for p in "$DOC_DIR"/html/plugins/*.html; do
        [ -f "$p" ] || continue
        src_plugins=$((src_plugins + 1))
    done
    [ "$doc_plugins" -eq "$src_plugins" ] \
        || die "Plugin manual count mismatch (bundle=$doc_plugins, source=$src_plugins)"
    dest_files="$(find "$doc" -type f 2>/dev/null | wc -l | tr -d ' ')"
    src_files="$(find "$DOC_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')"
    [ "$dest_files" -eq "$src_files" ] \
        || die "Documentation file count mismatch (bundle=$dest_files, source=$src_files)"

    local plugin="$bundle/Contents/MacOS/lsp-plugins"
    local metal="$bundle/Contents/MacOS/liblsp-r3d-metal-lib.dylib"
    [ -f "$plugin" ] || die "Missing plugin binary: $plugin"
    [ -f "$metal" ] || die "Missing Metal library: $metal"
    local f archs n
    for f in "$plugin" "$metal"; do
        archs="$(lipo_archs "$f")"
        arch_list_has "$archs" x86_64 || die "$f missing x86_64 slice (archs: '$archs')"
        arch_list_has "$archs" arm64 || die "$f missing arm64 slice (archs: '$archs')"
        n="$(printf '%s\n' $archs | wc -l | tr -d ' ')"
        [ "$n" -eq 2 ] || die "$f has unexpected architecture(s): '$archs'"
    done
    log "  universal slices: $(lipo_archs "$plugin")"

    verify_arch_slice "$bundle" x86_64
    verify_arch_slice "$bundle" arm64

    local cs_err="$TMP_WORK/codesign-verify.log"
    if ! "$CODESIGN_BIN" --verify --deep --strict --verbose=2 "$bundle" >/dev/null 2> "$cs_err"; then
        tail -n 30 "$cs_err" >&2 || true
        die "codesign --verify --deep --strict failed for $bundle"
    fi
    log "  codesign --verify --deep --strict: OK"

    verify_runtime "$bundle" "$HOST_ARCH"
    log "  docs: $doc_plugins plugin manuals, $dest_files files"
}

install_bundle() {
    hr; log "Installing bundle"
    local src="$OUTPUT_DIR/lsp-plugins.vst3"
    local destdir="$HOME/Library/Audio/Plug-Ins/VST3"
    local dest="$destdir/lsp-plugins.vst3"
    [ -d "$src" ] || die "Output bundle missing: $src"
    mkdir -p "$destdir" || die "Cannot create VST3 install directory: $destdir"
    rm -rf "$dest" || die "Cannot remove existing installed bundle: $dest"
    "$DITTO_BIN" "$src" "$dest" || die "Failed to copy bundle to $dest"
    log "  installed: $dest"
    verify_bundle "$dest"
    log "  installed bundle verified"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
    parse_args "$@"
    setup_search_path

    HOST_ARCH="$(detect_host_arch)"
    if [ "$HOST_ARCH" = "x86_64" ]; then
        CROSS_ARCH="arm64"
    else
        CROSS_ARCH="x86_64"
    fi

    TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/lsp-build.XXXXXX")" \
        || die "Cannot create temporary work directory"
    TMP_WORK="$(cd "$TMP_WORK" && pwd -P)" || die "Cannot resolve temporary work directory"

    detect_pkgmgr

    hr
    log "LSP Plugins 1.2.38 — universal VST3 build (VST3 only, Metal, docs)"
    hr
    log "  host arch : $HOST_ARCH ($(uname -m), $(uname -r))"
    log "  cross arch: $CROSS_ARCH"
    log "  pkg mgr   : $PKG_MGR"
    log "  jobs      : $JOBS"

    resolve_inputs
    log "  source    : $SOURCE_DIR"
    log "  docs      : $DOC_DIR"
    log "  output    : $OUTPUT_DIR"

    resolve_system_tools
    discover_sdk
    log "  SDK       : $SDK_PATH"
    test_sdk_and_compilers
    log "  compilers : $CC_BIN / $CXX_BIN (x86_64 and arm64 OK)"

    ensure_package_tools

    PC_NATIVE_WRAPPER="$WRAPPER_DIR/pc-native"
    ensure_native_gui

    resolve_cross_prefix "$CROSS_ARCH"
    log "  cross GUI : $CROSS_GUI_RESOLVED ($CROSS_GUI_SOURCE)"

    if [ "$CLEAN" -eq 1 ]; then
        clean_build_dirs
    fi

    apply_overlay

    generate_config "$HOST_ARCH" 0
    build_arch "$HOST_ARCH" 0

    generate_config "$CROSS_ARCH" 1
    build_arch "$CROSS_ARCH" 1

    assemble_universal

    local out="$OUTPUT_DIR/lsp-plugins.vst3"
    verify_bundle "$out"

    if [ "$INSTALL" -eq 1 ]; then
        install_bundle
    fi

    hr
    log "Build summary:"
    log "  universal bundle: $out"
    log "  plugin arches   : $(lipo_archs "$out/Contents/MacOS/lsp-plugins")"
    log "  Metal arches    : $(lipo_archs "$out/Contents/MacOS/liblsp-r3d-metal-lib.dylib")"
    local x86_count arm64_count doc_count
    x86_count="$(find "$out/Contents/Frameworks/x86_64" -type f -name '*.dylib' 2>/dev/null | wc -l | tr -d ' ')"
    arm64_count="$(find "$out/Contents/Frameworks/arm64" -type f -name '*.dylib' 2>/dev/null | wc -l | tr -d ' ')"
    doc_count="$(find "$out/Contents/Documentation" -type f 2>/dev/null | wc -l | tr -d ' ')"
    log "  GUI dylibs      : x86_64=$x86_count, arm64=$arm64_count"
    log "  documentation   : $doc_count files (Contents/Documentation)"
    if [ "$INSTALL" -eq 1 ]; then
        log "  installed       : $HOME/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3"
    fi
    log "DONE: $out (universal x86_64+arm64, Metal, embedded docs, ad-hoc signed; runtime-tested $HOST_ARCH slice)"
}

main "$@"
