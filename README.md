<div align="center">

# Photo2Mac

**Lightweight native macOS image editor — fast crop, resize & upscaling, format conversion, batch rename, and quick file organization.**

[![Platform](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://github.com/tcdtist/Photo2Mac)
[![Engine](https://img.shields.io/badge/Engine-Core_Image_·_MetalFX-5A67D8)](https://developer.apple.com/metal/)
[![Bundle](https://img.shields.io/badge/App_Size-~22_MB-2ea44f)](./AGENTS.md)
[![License](https://img.shields.io/badge/License-GPL--2.0-blue.svg)](./LICENSE)

<img src="./docs/screenshots/cover.png" alt="Photo2Mac native macOS window showing the image canvas, quick tool toolbar, and resize sidebar" width="880" />

[**Highlights**](#highlights) · [**Shortcuts**](#quick-shortcuts) · [**Quickstart**](#quickstart) · [**License**](#license)

</div>

---

## Highlights

Personal fork of [cremenescu/Photo2Mac](https://github.com/cremenescu/Photo2Mac) tailored for fast, everyday image editing on Apple Silicon:

- **Non-destructive editing** — live Core Image pipeline with crop, blur/censor regions (rectangle & ellipse), rotate, flip, color tune, resize, and XMP-backed edit history.
- **Custom crop ratios** — built-in presets plus user-defined `W:H` ratios with quick apply.
- **Resize & upscaling** — pixel/percent resize, MetalFX + Contrast Adaptive Sharpening, optional CoreML detail blend, and configurable output caps.
- **Format conversion & size control** — native WebP encoding (`libwebp`), JPEG/PNG/HEIC/TIFF support, quality controls, metadata preservation, and smart skip to avoid redundant lossy re-encoding.
- **Batch rename & quick organize** — token-based renaming with live preview/undo, move-to-folder, and trash actions.
- **Fast folder paging** — cached sibling lookup, compact toolbar pager (`‹ 1 / N ›`), and keyboard shortcuts for switching tools and stepping through large folders.

---

## Quick Shortcuts

| Key | Action |
| --- | --- |
| `H` / `C` / `X` / `S` / `R` | Hand · Crop · Blur · Resize · Rotate |
| `A` / `F` / `I` | Tune · Convert · Info |
| `M` / `⌘⌫` | Move to folder · Move to Trash |
| `B` | Batch rename |
| `←` / `→` or `⌘[` / `⌘]` | Previous / next image in folder |
| `⌘S` / `⇧⌘E` | Save · Export |
| `⌘W` / `⇧⌘T` | Close tab · Reopen closed tab |
| `⌘Z` / `⇧⌘Z` | Undo / Redo |

---

## Quickstart

Requires macOS 14+ and Command Line Tools (`swiftc`). See [`AGENTS.md`](./AGENTS.md) for the local `swiftc` build and `/Applications/Photo2Mac.app` install commands (no Xcode required).

```bash
# Or build via XcodeGen
xcodegen generate
xcodebuild -project Photo2Mac.xcodeproj -scheme Photo2Mac -configuration Debug build
```

---

## License

[GPL-2.0-or-later](./LICENSE) — original project by Razvan Cremenescu. See [`NOTICE`](./NOTICE) for third-party attributions.
