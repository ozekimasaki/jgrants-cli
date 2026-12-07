# Bundled PDFium

`lib/libpdfium.a` is a static macOS arm64 build of PDFium, used for PDF text
extraction when `jgrants get --markdown` runs. It is linked into the `jgrants`
executable, so the installed binary needs no PDFium dylib.

## Provenance

- Source archive: https://github.com/libviprs/libviprs-dep/releases/download/pdfium-8085/pdfium-mac-arm64.tgz
- Release: `pdfium-8085` (published 2026-10-05; PDFium chromium branch 8085)
- Archive SHA-256: `d79776b7419e826b072bd867e381aeeb7559ed997d0fcea247924e03a679cf0f`
- Original `libpdfium.a`: 284,909,840 bytes,
  SHA-256 `5c08ecaf1e0009465a5d9e229400cde38941e6de8b4b12e14aeef978f074cc46`
- Build settings (`args.static.gn`): V8 off, XFA off, `is_debug=false`,
  `is_component_build=false`, `pdf_is_complete_lib=true`,
  `use_custom_libcxx=false`, `target_cpu="arm64"`, `target_os="mac"`

The archive is committed after `strip -S` (debug information only; external
symbols and relocations are kept):

- Stripped `libpdfium.a`: 16,785,640 bytes,
  SHA-256 `292fc02032be84bfe9182bf11bd79b505916ea83ccc0dae46e9c0f894878d7e9`

`strip -x` must not be used: it removes local symbols that the TLS
initialiser needs, and the resulting binary dies at startup with
`malformed thread-local`.

## Why not bblanchon/pdfium-binaries

`bblanchon/pdfium-binaries` ships shared libraries only; its owner states in
[issue #35](https://github.com/bblanchon/pdfium-binaries/issues/35) that static
builds are not distributed. This archive is a static build of the same
upstream PDFium.

## Licenses

- `LICENSE` — PDFium (BSD-3-Clause, Copyright 2014 The PDFium Authors)
- `licenses/` — PDFium's third-party components (ICU, freetype, harfbuzz,
  libjpeg-turbo, libpng, OpenJPEG, lcms, zlib, abseil, fast_float, AGG,
  simdutf, highway, LLVM libc, dragonbox) plus the MIT license of the
  libviprs-dep packaging.
- `NOTICE` — attribution summary.
