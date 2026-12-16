# Repository Guidelines

## Project Structure & Module Organization

This Windows screenshot and annotation app is native Zig on myzig: no WebView, no TypeScript.

- `desktop/main.zig`: state, windows, capture flow, tray. `win32.zig`: GDI capture, displays, global shortcuts, window hooks. `overlay.zig`: region selection (plain Win32 windows). `settings_view.zig`, `settings.zig`, `widgets.zig`, `geometry.zig`, `image.zig` (composite, PNG).
- `desktop/editor/`: `model.zig` (annotations, hit testing, transforms; pure), `scene.zig` (preview and export, one renderer), `assets.zig` (inserted images), `editor.zig` (state and actions), `view.zig` (myzig UI), `emojis.zig`.
- `desktop/ocr.zig`: text detection with Windows OCR; `tesseract.zig`: Vietnamese, which Windows lacks, with Tesseract, built by `third_party/tesseract/`.
- `desktop/d2d.zig`, `com.zig`: Direct2D, DirectWrite and WIC.
- `tests/`: Vitest tests of the release scripts; `assets/`: the icon; `scripts/`: release; `documentation/`: the docs site.
- `build/`, `.myzig/`, `.zig-cache/`, `zig-out/` and `release/`: generated; do not edit.

## Build, Test, and Development Commands

Use Windows x64 and Zig 0.17.0, with myzig checked out at `../myzig` and its CLI (`myzig`) on the `PATH`. Node.js 22.12+ and pnpm 8.15.9 are only for the release scripts and their tests.

- `zig build`: build `zig-out/bin/screenshot.exe`; `zig build test`: run the Zig tests.
- `myzig dev`: run the app, rebuilt and restarted on changes.
- `myzig build`: `build/windows-x86_64/`, the app and an unsigned NSIS installer.
- `pnpm test`: the release scripts' tests, then `zig build test`.
- Look at a window without showing it: `zig-out/bin/screenshot.exe --myzig-snapshot=out.png --myzig-script="click:Apply shortcuts"`; `SCREENSHOT_TEST_IMAGE=in.png` opens the editor on that picture, `SCREENSHOT_TEST_USER_DATA` moves the settings.

## Coding Style & Naming Conventions

Run `zig fmt`. Everything runs on the main thread, so state needs no locks; file dialogs run a nested loop, so check the capture's session after one. Close windows from timers (`State.later`), not from their own callbacks or views. Call `Editor.touch` after changing what the editor draws. `model.zig` stays free of Windows and UI code. An error the user can see needs its message in `message` (`main.zig` or `editor.zig`).

## Testing Guidelines

Zig tests are `test` blocks, their files listed in `desktop/tests.zig`; views are tested with `ui.Tester`. Add regression coverage for changed behavior, especially coordinate conversion, annotations, shortcuts, and export. Run the tests before review. Verify capture, region selection, shortcuts, clipboard and dialogs by hand in a built app.

## Commit & Pull Request Guidelines

Git history is unavailable in this checkout. Use concise imperative commit subjects; recommended examples are `fix: clamp capture bounds` and `feat: add annotation tool`. PRs should describe behavior changes, link relevant issues, report validation, and include screenshots for UI changes.

## Privacy & Configuration

Keep captures in memory until explicit copy/save. Never log or upload image data.
