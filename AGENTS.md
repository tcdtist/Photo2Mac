# Photo2Mac Project Rules

## Privacy & Public Repo Guardrails

- **No Personal Device or Account Info**: Never include personal device names, model numbers, account identifiers, usernames, emails, or local personal file paths in source code, comments, localization files, README, or commit messages. Describe custom ratios and resolutions strictly by numbers (e.g., `9:19`, `2280 px`, `1080×2280`).
- **Audit Before Commit**: Always inspect `git diff --cached` to ensure zero personal info or private media files are staged.

## Local Build & Auto-Install Policy

- **Explicit Force-Quit & Overwrite Authorization**: After every code or resource update in this repository, the agent is explicitly authorized to **force-quit** any running `Photo2Mac` process (`pkill -x Photo2Mac` / `killall -9 Photo2Mac`) and **overwrite** `/Applications/Photo2Mac.app` automatically without asking for confirmation first.
- Leave the freshly installed `/Applications/Photo2Mac.app` ready for the user to launch and inspect (or launch only if requested).

## Local Build Commands (when Xcode.app / xcodegen are not installed)

1. Compile binary with `swiftc`:
   ```bash
   swiftc -target arm64-apple-macosx14.0 -O \
     -I .build/webp-module -F .build/sparkle \
     -framework Sparkle -framework AppKit -framework SwiftUI \
     -framework CoreImage -framework CoreML -framework Metal \
     -framework MetalFX -framework UniformTypeIdentifiers \
     -framework ImageIO -framework CoreGraphics -framework CryptoKit \
     -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
     /opt/homebrew/opt/webp/lib/libwebp.a \
     /opt/homebrew/opt/webp/lib/libwebpmux.a \
     /opt/homebrew/opt/webp/lib/libsharpyuv.a \
     App/*.swift -o .build/Photo2Mac
   ```
2. Update `.dist/Photo2Mac.app` resources & binary, ad-hoc sign, force-quit running app, and install over `/Applications/Photo2Mac.app`:
   ```bash
   cp .build/Photo2Mac .dist/Photo2Mac.app/Contents/MacOS/Photo2Mac
   cp App/Resources/Icons/*.svg .dist/Photo2Mac.app/Contents/Resources/
   cp -R App/Resources/en.lproj App/Resources/ro.lproj .dist/Photo2Mac.app/Contents/Resources/
   codesign --force --deep --sign - .dist/Photo2Mac.app
   pkill -x Photo2Mac || true
   sleep 0.5
   pkill -9 -x Photo2Mac || true
   rm -rf /Applications/Photo2Mac.app
   ditto .dist/Photo2Mac.app /Applications/Photo2Mac.app
   codesign --verify --deep --strict /Applications/Photo2Mac.app
   ```
