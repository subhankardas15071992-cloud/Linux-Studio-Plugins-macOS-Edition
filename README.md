# LSP Plugins — Universal VST3 Build Script

`build-lsp-plugins.sh` is a modular, self-contained build script that produces a
**universal VST3** plugin bundle (**x86_64 + arm64**) with:

* the **Metal** backend (`metal_offscreen`),
* **embedded documentation** (from the `lsp-plugins-doc` folder),
* **runtime SIMD dispatch** preserved (SSE2→AVX-512 on x86_64, ASIMD on arm64),
* a **self-contained** bundle (all GUI dylibs bundled inside `Contents/Frameworks/`,
  no dependency on MacPorts/Homebrew paths at runtime),
* ad-hoc codesigning.

It is **VST3 only** (no CLAP/LV2/LADSPA). It builds the universal binary
**regardless of whether it runs on an Intel (x86_64) or Silicon (arm64) Mac**,
auto-detects the host architecture, and fetches dependencies from **MacPorts or
Homebrew** depending on what is installed on the system.

---

## Prerequisites

* macOS with **Xcode / Command Line Tools** (`clang`, `lipo`, `codesign`, `otool`,
  `libtool`). Install with `xcode-select --install` if missing.
* **GNU make** (`gmake`) — the system `/usr/bin/make` is fine on recent macOS,
  but if `make` is GNU make 3.x you may need `brew install make` and use `gmake`.
* **One** of: **MacPorts** (`/opt/local/bin/port`) or **Homebrew** (`brew`).
  The script uses whichever is present (MacPorts takes precedence if both exist).
* **PHP** (for the `doc` build feature) — installed automatically via the
  package manager if missing (a `php8*` binary is also accepted).

The first run may need `sudo` once to install packages via the package manager.
Cross-compiling itself does **not** require sudo.

---

## What you need

This repo contains **only the build script and this README**. It does **not**
include the plugin sources or the manual. To build, you also need to supply:

1. **The `lsp-plugins` source tree** — download it from the official
   [LSP Plugins (Linux Studio Plugins)](https://github.com/sudools/lsp-plugins)
   project. The folder must contain a top-level `Makefile` and a `modules/`
   directory (the script auto-detects it as `./lsp-plugins`, or pass it with
   `--source DIR`).
2. **The `lsp-plugins-doc` documentation folder** — from the same official
   source (the docs shipped with the project). The folder **must be named
   `lsp-plugins-doc`** (rename it if needed), or pass it with `--doc DIR`.

Both are external dependencies — nothing else needs to be uploaded to this
repository. The script installs any remaining build tools (including PHP and
the GUI libraries) via MacPorts/Homebrew automatically.

---

## The documentation folder — IMPORTANT: rename it to `lsp-plugins-doc`

The script expects the documentation folder to be named exactly **`lsp-plugins-doc`**.

If your download is named something else (for example `lsp-plugins-doc-1.2.38`),
**rename it** before running:

```sh
mv lsp-plugins-doc-1.2.38 lsp-plugins-doc
```

or pass it explicitly with `--doc /path/to/lsp-plugins-doc`.

Expected layout (the script copies this folder's *contents* into the bundle's
`Contents/Documentation/`):

```
lsp-plugins-doc/
  index.html
  css/  fonts/  img/
  html/
    controls.html          <- "UI Manual"
    plugins/<uid>.html     <- "Plugin Manual" (one per plugin)
    development/  tutorials/  ...
```

The plugin looks for `html/controls.html` (UI manual) and `html/plugins/<uid>.html`
(plugin manual) inside `Contents/Documentation/`, so those paths must exist.
The script warns if they are missing.

---

## Usage

```sh
# build into ./dist (auto-detects ./lsp-plugins and ./lsp-plugins-doc)
./build-lsp-plugins.sh

# with explicit inputs + install to the system VST3 folder
./build-lsp-plugins.sh --source /path/to/lsp-plugins --doc /path/to/lsp-plugins-doc \
                       --output ./dist --install

# clean rebuild (removes .build / .build-arm64 first)
./build-lsp-plugins.sh --clean

# control parallelism / cross-lib prefix / fail-fast on missing cross libs
./build-lsp-plugins.sh --jobs 8
./build-lsp-plugins.sh --cross-prefix /path/to/cross-gui
./build-lsp-plugins.sh --no-cross-build
```

Options:

| Option | Description |
|---|---|
| `--source DIR` | lsp-plugins source tree (default: `./lsp-plugins`, `./lsp-plugins-source`) |
| `--doc DIR` | documentation folder (default: `./lsp-plugins-doc`); **must be named `lsp-plugins-doc`** |
| `--output DIR` | output directory for the universal bundle (default: `./dist`) |
| `--install` | also copy the result to `~/Library/Audio/Plug-Ins/VST3/` |
| `--jobs N` | parallel make jobs (default: `nproc`) |
| `--clean` | remove build directories before building |
| `--cross-prefix DIR` | prefix for cross-arch GUI libs (default: auto; reuses `~/arm64-libs` when valid, else `./cross-gui-<arch>`) |
| `--no-cross-build` | fail if cross-arch GUI libs are missing instead of building them from source |
| `-h`, `--help` | show help |

Output: `dist/lsp-plugins.vst3` (universal, signed). With `--install` it is also
copied to `~/Library/Audio/Plug-Ins/VST3/lsp-plugins.vst3`.

---

## How it works (modular phases)

1. **Detect** host architecture (`x86_64` Intel / `arm64` Silicon) and package
   manager (MacPorts vs Homebrew).
2. **Tools + PHP**: ensure `cmake`, `meson`, `ninja`, `pkg-config`, `php` are
   installed via the detected package manager.
3. **GUI libraries for BOTH architectures:**
   * *native* arch → from the package manager (`port install`/`brew install`
     cairo, fontconfig, freetype, libpng, pixman, zlib, expat).
   * *cross* arch (the one that is not the host) → **built from source** into a
     local prefix, because macOS package managers are single-arch. Recipe:
     static `zlib, expat, freetype, libpng, fontconfig` (`--disable-shared`) and
     shared `pixman, cairo` (meson). cairo ends up dynamically linking only
     `libcairo` + `libpixman`; the rest are static inside cairo.
   This dual approach is what makes a **universal binary possible on either
   host**: Intel builds x64 native + arm64 cross; Silicon builds arm64 native +
   x64 cross.
4. **Configure + build per architecture** using the project's own `make config`
   generator (with pkg-config wrappers so target and host resolve the correct
   prefixes), then build `lsp-dsp-lib` (runtime SIMD dispatch objects),
   `lsp-r3d-metal-lib` (Metal backend), and `lsp-plugin-fw` (VST3+UI). The
   native side is also bundled (`bundle_vst3`). Because the module Makefiles
   don't all include `make/tools.mk` (which sets the `-arch`/`-shared` link
   flags), the script passes `SO_FLAGS` explicitly so every link targets the
   correct architecture.
5. **Assemble the universal bundle:** lipo the plugin + Metal dylibs
   (x64 + arm64), bundle the per-arch GUI dylibs under
   `Contents/Frameworks/{x86_64,arm64}/`, embed the docs into
   `Contents/Documentation/`, rewrite rpaths/install names to `@rpath`/`@loader_path`
   so the bundle is self-contained, and ad-hoc codesign.
6. **Install + verify:** lipo archs, codesign verify, doc count, GUI dylib counts,
   and a loader smoke test (if `tools/test-bundle` is present).

---

## Runtime SIMD dispatch (preserved)

The build does **not** flatten SIMD into a single baseline. Per the project's
build:

* **x86_64** — SSE2/SSE3/SSSE3/SSE4/AVX/AVX2 baseline (`-march=haswell -mavx2`)
  plus per-file AVX-512 objects (`-mavx512f -mavx512vl`) defined in the
  `lsp-dsp-lib` Makefile.
* **arm64** — `-arch arm64` baseline plus per-file ASIMD objects
  (`-march=armv8-a+simd`) in the `lsp-dsp-lib` Makefile.

Dispatch is at runtime via `lsp::cpuid()`/function pointers, so the same binary
selects the widest available path on the host CPU. The script preserves these
flags (it does not override the per-file EXT_FLAGS rules) and passes the correct
baseline `-march`/`-arch` per architecture.

---

## Layout / artifacts

* Build dirs (per arch): `lsp-plugins/.build` (x86_64) and
  `lsp-plugins/.build-arm64` (arm64). Configs: `lsp-plugins/.config.mk`,
  `lsp-plugins/arm64.config.mk`.
* Cross-arch GUI prefix: `~/arm64-libs` (reused when valid) or
  `./cross-gui-<arch>/` (built from source).
* Generated pkg-config wrappers: `./.pc-wrappers/`.
* Output: `dist/lsp-plugins.vst3`.

Inside the bundle the x64 GUI dylibs live in
`Contents/Frameworks/x86_64/` and the arm64 ones in
`Contents/Frameworks/arm64/`, loaded via `@rpath`/`@loader_path`.

---

## Troubleshooting

* **"Documentation folder ... MUST be named 'lsp-plugins-doc'"** → rename the
  folder (see above) or pass `--doc DIR`.
* **"LIBCAIRO_LDFLAGS empty"** → the pkg-config wrapper/prefix is wrong; ensure
  the native GUI libs (cairo/fontconfig/freetype) are installed for the host,
  or the cross prefix has been built.
* **Cross GUI build fails** → see `<cross-prefix>/build.log`; ensure downloads
  succeed (or pre-place tarballs in `./sources/`).
* **arm64 cannot be run-tested on an Intel Mac** — the arm64 slice is verified
  structurally (lipo/otool/nm/codesign) and by the x64 loader smoke test; a
  runtime GUI smoke test on Apple Silicon is recommended.
* Scripts use `sed -i ''` (BSD sed) — macOS native.