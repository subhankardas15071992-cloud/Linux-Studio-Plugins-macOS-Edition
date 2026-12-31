# LSP Plugins 1.2.38 — Universal macOS VST3 Build Script

`build-lsp-plugins.sh` builds a **self-contained universal VST3** bundle
(**x86_64 + arm64**) of **LSP Plugins 1.2.38** for macOS, with:

* **VST3 only** — CLAP, LV2, LADSPA and VST2 are disabled;
* the **Metal** backend (`metal_offscreen`, in
  `liblsp-r3d-metal-lib.dylib`, auto-discovered from `Contents/MacOS/` at
  runtime);
* **runtime SIMD dispatch** preserved — SSE2 through AVX-512 on x86_64 and
  ASIMD on arm64;
* **bundled GUI libraries** in per-architecture `Contents/Frameworks/`
  directories, with no runtime dependency on MacPorts, Homebrew or
  `/usr/local` libraries;
* **embedded documentation** in `Contents/Documentation/` so the plugin's
  "Plugin Manual" and "UI Manual" entries work from the bundle;
* **ad-hoc code signing** and automatic verification.

The same script works on an **Intel Mac** (builds x86_64 natively and arm64 by
cross-compilation) and on an **Apple Silicon Mac** (builds arm64 natively and
x86_64 by cross-compilation). It auto-detects **MacPorts** or **Homebrew** and
uses whichever is available (MacPorts takes precedence if both are installed).

This repository intentionally contains **only** `README.md` and
`build-lsp-plugins.sh`. The source tree and documentation are external inputs
(see below).

---

## What you need

### 1. LSP Plugins 1.2.38 source tree

Download the **official LSP Plugins 1.2.38** source from:

<https://github.com/lsp-plugins/lsp-plugins>

The tree must be version 1.2.38 (`ARTIFACT_VERSION = 1.2.38` and
`ARTIFACT_ID = LSP_PLUGINS` in `project.mk`) and contain the normal top-level
`Makefile`, `project.mk`, `modules/`, `make/`, etc. Other versions are rejected.

Place it next to the script as `lsp-plugins/` or `lsp-plugins-source/`, or pass
`--source DIR`. The script must be able to write to the source tree: it applies
its embedded overlay there and creates `.build-x86_64/` and `.build-arm64/`
inside it.

### 2. Documentation folder named `lsp-plugins-doc`

Provide the documentation folder shipped with LSP Plugins 1.2.38 (it may
arrive with a versioned name such as `lsp-plugins-doc-1.2.38`, which must be
renamed). It must contain at least:

```text
lsp-plugins-doc/
  html/
    controls.html          # "UI Manual"
    plugins/<uid>.html     # "Plugin Manual" pages (one or more)
```

The folder **basename must be exactly `lsp-plugins-doc`** (for example, rename
`lsp-plugins-doc-1.2.38` to `lsp-plugins-doc`). Place it next to the script as
`lsp-plugins-doc/`, or pass `--doc /path/to/lsp-plugins-doc`.

The script copies the **contents** of this folder directly into the bundle's
`Contents/Documentation/` (it does not nest a `lsp-plugins-doc/` directory
inside it). Missing `html/controls.html`, missing `html/plugins/*.html`, or a
wrong directory basename are fatal errors, not warnings.

### 3. macOS build environment

* macOS with **Xcode Command Line Tools** installed (`xcode-select --install`):
  `clang`/`clang++` with both x86_64 and arm64 slices, macOS SDK, `lipo`,
  `otool`, `install_name_tool`, `codesign`, `ditto`, `plutil`, `nm`, `ar`,
  `ranlib`, `strip`, `ld`, `tar`, `curl`, `gzip`, `base64`, `shasum`, `file`,
  `xcrun`.
* **GNU make 4.4.1 or newer** (`gmake` via MacPorts, `make` via Homebrew).
  macOS's `/usr/bin/make` is GNU Make 3.81 and is **not** sufficient. The
  script finds a suitable GNU make and can install one for you.
* **CMake**, **Meson**, **Ninja**, **pkg-config/pkgconf** and **PHP** (PHP is
  used by LSP Plugins' `doc` build feature and to validate `moduleinfo.json`).
* **One package manager**:
  * **MacPorts** (`/opt/local/bin/port`), or
  * **Homebrew** (`/opt/homebrew/bin/brew` or `/usr/local/bin/brew`).

Any missing build tools or native GUI libraries are installed automatically via
the detected package manager. MacPorts installations use `sudo` (the script
prompts when interactive, or uses `sudo -n` and tells you the exact command if
a password is required). Cross-compiling the other architecture's GUI libraries
does **not** require `sudo`.

---

## Quick start

```sh
# From the directory containing build-lsp-plugins.sh, lsp-plugins/ and
# lsp-plugins-doc/:
./build-lsp-plugins.sh
```

This creates the verified bundle at `<script-dir>/dist/lsp-plugins.vst3` and
leaves build trees in the source tree.

```sh
# Explicit paths, clean build, then install to the per-user VST3 folder:
./build-lsp-plugins.sh --clean \
  --source /path/to/lsp-plugins \
  --doc /path/to/lsp-plugins-doc \
  --output /path/to/output \
  --install

# Limit parallelism:
./build-lsp-plugins.sh --jobs 4

# Reuse an existing validated cross-architecture GUI prefix:
./build-lsp-plugins.sh --cross-prefix /path/to/cross-gui-arm64

# Fail instead of building/downloading missing cross GUI libraries:
./build-lsp-plugins.sh --no-cross-build
```

With `--install`, after the output bundle has been verified, the script replaces
`~/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3` using `ditto` and verifies the
installed bundle again.

---

## Options

| Option | Description |
|---|---|
| `--source DIR` | LSP Plugins 1.2.38 source tree. Auto-detected as `lsp-plugins/` or `lsp-plugins-source/` next to the script, then in the current directory. |
| `--doc DIR` | Documentation folder. Auto-detected as `lsp-plugins-doc/` next to the script, then in the current directory. Its basename **must** be `lsp-plugins-doc` and it must contain `html/controls.html` and `html/plugins/*.html`. |
| `--output DIR` | Directory in which to create `lsp-plugins.vst3`. Default: `<script-dir>/dist`. Relative paths are resolved against the current directory. Only `lsp-plugins.vst3` inside this directory is replaced. |
| `--install` | Copy the verified bundle to `~/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3` and verify the installed copy. |
| `--jobs N` | Parallel make/meson jobs. `N` must be a positive integer. Default: detected CPU count. |
| `--clean` | Before building, remove `$SOURCE_DIR/.build-x86_64`, `$SOURCE_DIR/.build-arm64`, legacy `$SOURCE_DIR/.build`, `$SOURCE_DIR/.config.mk` and `$SOURCE_DIR/arm64.config.mk`. Does not remove the output bundle, cross prefixes or the download cache. |
| `--cross-prefix DIR` | Use an existing cross-architecture GUI prefix after validating it. The prefix is **never modified**. See [Cross-architecture GUI libraries](#cross-architecture-gui-libraries). |
| `--no-cross-build` | Fail if the cross-architecture GUI prefix is missing or invalid instead of building it from source. |
| `-h`, `--help` | Print usage and exit. |

`--source`, `--doc`, `--output` and `--cross-prefix` require a non-empty,
non-option-like argument. Unknown options and invalid `--jobs` values are fatal.

---

## What the script does

1. **Detects the host** (`x86_64` or `arm64`) and the other architecture to
   cross-build (`CROSS_ARCH`), plus MacPorts or Homebrew.
2. **Validates inputs**: source version/layout and documentation basename and
   required manual pages.
3. **Checks Xcode tools, both compiler architecture slices and the macOS SDK**.
4. **Ensures build tools** (`cmake`, `meson`, `ninja`, `pkg-config`/`pkgconf`,
   `php`, GNU make >= 4.4.1), installing missing ones through the package
   manager. MacPorts package names used include `gmake`, `pkgconfig`, `php`,
   `cmake`, `meson`, `ninja`; Homebrew uses `make`, `pkgconf`, `php`, `cmake`,
   `meson`, `ninja`.
5. **Ensures native GUI libraries** through the package manager with isolated
   pkg-config wrappers in `<script-dir>/.pc-wrappers/`. Required modules:
   `cairo`, `fontconfig`, `freetype2`, `libpng`, `pixman-1`, `zlib`, `expat`.
   MacPorts packages: `cairo`, `fontconfig`, `freetype`, `libpng`, `libpixman`,
   `zlib`, `expat`; Homebrew packages: `cairo`, `fontconfig`, `freetype`,
   `libpng`, `pixman`, `zlib`, `expat`.
6. **Resolves or builds cross-architecture GUI libraries** (detailed below).
7. **Applies the embedded overlay** to the 1.2.38 source tree.
8. **Generates upstream configs and builds both architecture slices**.
9. **Assembles, signs and verifies the universal bundle**.
10. Optionally **installs** and re-verifies the installed bundle.

### Embedded 1.2.38 compatibility/Metal overlay

The script carries a SHA-256-verified embedded archive of **22 files**: 8
modified upstream files (build metadata/dependencies, VST3 bundle packaging,
documentation path resolution, macOS runtime/file-stream compatibility) and 14
new files implementing the `lsp-r3d-metal-lib` Metal module. It checks the
archive checksum and exact member list, rejects unsafe paths, extracts it into
the source tree, and verifies marker symbols. Applying it is idempotent, so
re-running the script on an already-overlaid 1.2.38 tree is safe. No manual
patch step is required.

### Configuration and compilation

For each architecture, the script asks LSP Plugins' own
`make/configure.mk config` target to generate an upstream config:

| Build | Directory | Config file |
|---|---|---|
| x86_64 | `<source>/.build-x86_64` | `<source>/.build-x86_64/config.mk` |
| arm64 | `<source>/.build-arm64` | `<source>/.build-arm64/config.mk` |

The script passes the target/host architecture, baseline flags, feature lists
and pkg-config/PHP wrappers on the `make` command line. It **does not** override
upstream `CFLAGS`, `CXXFLAGS` or link flags manually. The generated config is
then validated:

* `ARCHITECTURE` / `HOST_ARCHITECTURE` are the normalized upstream values
  (`x86_64` and `aarch64`);
* required features `doc`, `ui`, `vst3` are enabled, forbidden features `clap`,
  `ladspa`, `lv2`, `vst2` are absent, and `crosscompile` is present only for
  the cross slice;
* `-arch` and baseline `-march` flags are present in both target and host
  compiler/link flag variables, with `-march=x86-64` for x86_64 and
  `-march=armv8-a` for arm64;
* GUI pkg-config variables are non-empty: `LIBCAIRO_CFLAGS`,
  `LIBCAIRO_LDFLAGS`, `HOST_LIBCAIRO_CFLAGS`, `HOST_LIBCAIRO_LDFLAGS`,
  `LIBFONTCONFIG_CFLAGS`, `LIBFONTCONFIG_LDFLAGS`, `LIBFREETYPE_CFLAGS` and
  `LIBFREETYPE_LDFLAGS`.

For each architecture the script builds:

1. `lsp-dsp-lib` — SIMD dispatch library;
2. `lsp-r3d-metal-lib` — Metal backend;
3. `lsp-plugin-fw` target `vst3` — the VST3 plugin with UI and documentation
   support.

For the native slice it also runs the upstream `bundle_vst3` target to produce
the upstream `Info.plist`, `PkgInfo`, `Resources/` and native bundle layout.

#### Runtime SIMD dispatch

The script preserves LSP Plugins' per-file SIMD build rules:

* **x86_64**: baseline `-march=x86-64 -m64 -arch x86_64` (SSE2). Higher ISA
  variants (SSE3, SSSE3, SSE4, AVX, AVX2, AVX-512) are compiled as separate
  objects by `lsp-dsp-lib` and selected at runtime by CPU dispatch.
* **arm64**: baseline `-arch arm64 -march=armv8-a`; ASIMD variants are built
  as separate objects and selected at runtime.

The script does not flatten dispatch into a single high-ISA baseline.

### Metal backend

The overlay builds `liblsp-r3d-metal-lib.dylib`. The universal copy is placed
in `Contents/MacOS/` alongside `lsp-plugins`. The plugin locates the Metal
library at runtime by scanning `Contents/MacOS/` for the `lsp-r3d` Metal
library name (no hard-coded `/opt/local`, `/opt/homebrew` or `/usr/local`
path); the Metal library itself links only system libraries. The runtime
harness explicitly loads it from the bundle and verifies its exported factory
and version symbols.

---

## Cross-architecture GUI libraries

macOS package managers provide libraries for the host architecture only. To
build a universal plugin, the non-host slice's GUI libraries must be separate
libraries of the target architecture. The script uses static `zlib`, `expat`,
`freetype`, `libpng` and `fontconfig`, plus shared `pixman` and `cairo`, built
from pinned sources:

| Component | Version | Linkage |
|---|---|---|
| zlib | 1.3.1 | static |
| expat | 2.6.4 | static |
| freetype | 2.14.3 | static |
| libpng | 1.6.43 | static |
| fontconfig | 2.15.0 | static |
| pixman | 0.43.4 | shared |
| cairo | 1.18.4 | shared |

Archives are downloaded with `curl` and cached by filename in
`<script-dir>/sources/`. The cross build uses a Meson cross file pointing at the
absolute compiler/tool paths and a dedicated pkg-config wrapper, and records its
output in `<prefix>/build.log`. `fontconfig.pc` is adjusted during the build so
that cairo's link of static fontconfig emits `-lexpat`. After installation the
script validates the resulting prefix.

### Prefix resolution order

1. **`--cross-prefix DIR`** — validated for the target architecture. If valid,
   used as-is and **never modified**; if invalid, the script exits with the
   validation reason. Even with `--no-cross-build`, an explicit prefix is only
   validated, never rebuilt.
2. **`~/arm64-libs`** — checked only when the target architecture is `arm64`.
   If it is a valid arm64 prefix it is reused; otherwise it is ignored (the
   script logs why and continues). It is never modified or deleted.
3. **`<script-dir>/cross-gui-<target>`** — if present and valid, reused. If
   present but invalid it is rebuilt in place (unless `--no-cross-build`).
4. **Build from source** into `<script-dir>/cross-gui-<target>` unless
   `--no-cross-build` was given. Only this script-managed local prefix may be
   deleted/recreated.

`<target>` is `arm64` on an Intel host and `x86_64` on an Apple Silicon host.

### Prefix validation

A cross prefix is accepted only if it has the required `libcairo.2.dylib`,
`libpixman-1.0.dylib`, `libz.a`, `libexpat.a`, `libfreetype.a`,
`libfontconfig.a`, `libpng16.a` (plus the development symlinks and headers),
the seven pkg-config files (`cairo`, `fontconfig`, `freetype2`, `libpng`,
`pixman-1`, `zlib`, `expat`), the required target architecture in the
libraries, working `pkg-config --cflags --libs` for every module, `.pc`
prefixes that match the prefix directory, and for `libcairo.2.dylib` and
`libpixman-1.0.dylib` install names inside the prefix (or system/`@rpath`),
dependencies that exist inside the prefix or are system libraries, and no
rpath entries pointing outside the prefix (other than `@loader_path` or
`@executable_path`).

---

## Bundle contents and assembly

The output is `lsp-plugins.vst3`:

```text
lsp-plugins.vst3/
  Contents/
    Info.plist
    PkgInfo
    Resources/                 (upstream VST3 metadata/resources)
    MacOS/
      lsp-plugins              (universal: x86_64 + arm64)
      liblsp-r3d-metal-lib.dylib (universal: x86_64 + arm64)
    Frameworks/
      x86_64/*.dylib           (GUI libraries for the x86_64 slice)
      arm64/*.dylib            (GUI libraries for the arm64 slice)
    Documentation/             (contents of lsp-plugins-doc/)
      html/controls.html
      html/plugins/<uid>.html
      ...
    _CodeSignature/
```

Assembly is done per slice:

* Both architecture slices of the plugin and Metal library are staged as thin
  binaries. `lipo -create` produces the exact two-architecture universal
  binaries.
* A breadth-first search collects every non-system transitive dependency of
  each plugin slice into that slice's temporary frameworks directory, thinning
  universal dependencies as needed. The Metal library must depend only on
  system libraries.
* Non-system install names are rewritten to `@rpath/<basename>`; existing
  `LC_RPATH` entries are removed. The plugin gets
  `@loader_path/../Frameworks/<arch>` (and `@loader_path` only if it has a
  Metal dependency), the Metal library gets `@loader_path`, and each bundled
  GUI library gets `@loader_path` plus an ID of `@rpath/<basename>`.
* `Info.plist`, `PkgInfo` and `Resources/` are copied from the native upstream
  bundle. Documentation is copied directly into `Contents/Documentation/`.
* Every nested dylib, the Metal library, the plugin binary and the final
  bundle are signed ad-hoc with `codesign --force --sign -`.

The two architecture slices have independent `Frameworks/` directories because
the native package-manager closure and the static-linked cross prefix have
different library sets. Only the system libraries (`/usr/lib`,
`/System/Library`, `/Library/Apple`) remain external.

---

## Verification performed automatically

Before reporting success — and again on the installed copy after `--install` —
the script verifies:

* `Info.plist` passes `plutil -lint` and has `CFBundleExecutable=lsp-plugins`;
  `PkgInfo` starts with `BNDL`; `Resources/moduleinfo.json` is valid JSON.
* Documentation exists under `Contents/Documentation/`, contains
  `html/controls.html` and at least one `html/plugins/*.html`, is not nested
  under `lsp-plugins-doc/`, and has the same file and plugin-manual counts as
  the source documentation folder.
* The plugin and Metal binaries each have exactly two architectures: `x86_64`
  and `arm64`.
* For **each** slice (plugin and Metal slices extracted with `lipo -thin`;
  bundled GUI dylibs checked in place):
  * exact expected architecture;
  * expected `LC_ID_DYLIB` (`@rpath/lsp-plugins`, `@rpath/liblsp-r3d-metal-lib.dylib`,
    or `@rpath/<basename>` for GUI libraries);
  * no absolute non-system dependency; every non-system dependency resolves
    inside `Contents/Frameworks/<arch>` (or, for the plugin, the bundled Metal
    library);
  * only the allowed `LC_RPATH` entries;
  * required bundled `libcairo.2.dylib` and `libpixman-1.0.dylib` exist in the
    slice's frameworks directory.
* `codesign --verify --deep --strict --verbose=2` passes.
* **Runtime test of the host slice only**: a small C harness is compiled for
  the host architecture and `dlopen`s the bundle's plugin (`RTLD_NOW`), resolves
  `GetPluginFactory`/`_GetPluginFactory`, `dlopen`s the bundle's Metal library,
  resolves `lsp_r3d_factory`, `lsp_r3d_iface_version` and `lsp_module_version`,
  and calls `lsp_r3d_factory(0)`, requiring a non-NULL result. The process runs
  with `DYLD_PRINT_LIBRARIES=1`; every loaded path must be a system library,
  the harness, or a library inside the bundle's host architecture. The audit
  requires the bundle plugin, Metal library, bundled `libcairo.2.dylib` and
  `libpixman-1.0.dylib` to be loaded, and rejects external or wrong-architecture
  paths.
* The **non-host slice is verified structurally only** (architecture, IDs,
  dependencies, rpaths, signatures); it is not executed on the host. On Intel,
  arm64 is structural; on Apple Silicon, x86_64 is structural.

---

## Generated files and caches

All script-managed side files live next to the script unless noted:

| Path | Purpose |
|---|---|
| `<script-dir>/dist/lsp-plugins.vst3` | Default output bundle (`--output` overrides). |
| `<script-dir>/.pc-wrappers/` | Generated isolated pkg-config wrappers (`pc-native`, `pc-cross-<arch>`) and Meson cross file(s). |
| `<script-dir>/sources/` | Downloaded cross GUI source archives (cached by filename). |
| `<script-dir>/cross-gui-<arch>/` | Script-managed cross GUI prefix (created when building locally), with extracted source/build trees in `src/` and `build.log`. |
| `~/arm64-libs/` | Optional, pre-existing arm64 prefix that may be reused when valid; never modified. |
| `<source>/.build-x86_64/` | x86_64 build tree and `config.mk`. |
| `<source>/.build-arm64/` | arm64 build tree and `config.mk`. |
| `~/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3` | Installed bundle when `--install` is used. |

`--clean` only removes the five legacy/current build paths inside the source
tree listed in the options table. The output bundle is replaced only during
assembly, and sources, caches, wrappers and cross prefixes are not removed by
`--clean`.

---

## Troubleshooting

* **`Documentation folder MUST be named 'lsp-plugins-doc'`** — rename the
  folder so its basename is exactly `lsp-plugins-doc` (for example
  `mv lsp-plugins-doc-1.2.38 lsp-plugins-doc`) or pass
  `--doc /path/to/lsp-plugins-doc`. The path printed by the error includes the
  exact `mv` command suggestion.
* **Missing `html/controls.html` or `html/plugins/*.html`** — the documentation
  folder is incomplete or is not the LSP Plugins docs folder; the script exits
  instead of producing a bundle without manuals.
* **`Unsupported LSP Plugins source version`** — download the official 1.2.38
  source from <https://github.com/lsp-plugins/lsp-plugins>, not another
  release. Ensure the directory contains `project.mk`, `Makefile` and
  `modules/`.
* **`GNU make >= 4.4.1 is required`** — install it with
  `sudo port install gmake` (MacPorts) or `brew install make` (Homebrew), or let
  the script install it when a package manager is present. Apple's `/usr/bin/make`
  is too old.
* **Missing build tools / no package manager** — install MacPorts or Homebrew
  and re-run; the script reports the exact missing tools. If a MacPorts install
  needs a password in a non-interactive session, run the suggested
  `sudo port install ...` command manually and re-run.
* **Cross GUI build or validation fails** — inspect the reported validation
  reason and `<prefix>/build.log` (for a local build,
  `<script-dir>/cross-gui-<arch>/build.log`). Archives must be downloadable
  with `curl` and extractable (`.tar.xz` support via `xz` or libarchive
  `tar`); check `<script-dir>/sources/` for cached files. Use
  `--cross-prefix` for a known-good prefix or `--no-cross-build` for fail-fast
  behavior.
* **Explicit prefix rejected** — `--cross-prefix` is never rebuilt or modified.
  Confirm its required files, architectures, `.pc` prefixes and dependencies
  with the validation message; rebuild a fresh script-managed prefix by
  omitting `--cross-prefix` (after removing or ignoring the invalid prefix).
* **`Runtime harness failed` or `Runtime audit` failure** — the host slice
  loaded an external, wrong-architecture or missing library, or the Metal
  library/factory failed to load. Run outside any custom `DYLD_*` injection
  environment and check the printed `runtime harness stderr` tail. On the other
  architecture, only structural checks are available; run the script on that
  architecture for a native runtime test.
* **Manuals in the DAW** — make sure `Contents/Documentation/html/controls.html`
  and `Contents/Documentation/html/plugins/<uid>.html` exist in the installed
  bundle (verification checks this). Reinstall with `--install` after a fresh
  build; do not copy only the plugin binary away from its bundle.
* **Where did my build go?** — default output is `<script-dir>/dist`, not
  necessarily `./dist` if you invoked the script by path from another working
  directory. Use `--output` to control it explicitly.
