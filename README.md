# Screenshot for Windows

A local screenshot tool written in Zig with [myzig](https://github.com/hunghg255/myzig)'s native UI, with global shortcuts, frozen region selection, and a pixel-resolution annotation editor. Images stay in memory until you explicitly copy or save them.

## Download and install

Open [GitHub Releases](https://github.com/hunghg255/windows-screenshot/releases), choose a release, expand **Assets**, and download `Screenshot-Setup-<version>-windows-x64.exe`. Run the installer and launch Screenshot from its shortcut. Node.js is not required. GitHub's **Source code** ZIP/tar.gz files are not installers.

The installer is for Windows x64 and is currently unsigned, so Windows may show an unknown-publisher warning. Optional integrity check: compare `Get-FileHash .\Screenshot-Setup-<version>-windows-x64.exe -Algorithm SHA256` with the accompanying `SHA256SUMS.txt`. Updates are installed manually from Releases; in-app auto-update is not included.

## Publish a release

The **Windows release** workflow runs when a tag starting with `v` is pushed. It validates the tag against `package.json.version`, runs the tests, builds a Windows x64 NSIS installer, and publishes the installer plus its SHA-256 checksum to GitHub Releases. Stable tags produce normal releases; tags such as `v0.2.0-beta.1` produce prereleases that are not marked Latest.

1. Ensure the workflow and release scripts are committed. Update `package.json.version` to the version being released, for example `0.2.0`. Keep the lockfile consistent if dependencies change.
2. Run `pnpm test` and `myzig build`; commit the release changes and push the commit.
3. Create and push the matching tag (replace this example version with your package version):

```powershell
git tag -a v0.2.0 -m "Release v0.2.0"
git push origin v0.2.0
```

Use `vMAJOR.MINOR.PATCH` or a SemVer prerelease, without build metadata. Tag/version mismatches fail before dependency installation. Branch pushes do not publish. Do not move an already published version tag; release a new version instead.

Check **Actions → Windows release** for progress and failures. Build failures do not publish a release. An upload failure leaves a draft; use **Re-run failed jobs** to continue it. A complete published release is left unchanged on rerun; a published release missing assets fails for maintainer review rather than replacing public binaries.

Enable GitHub Actions and allow the publish job's `contents: write` permission under repository/organization policy. The workflow uses the built-in `GITHUB_TOKEN`; no personal access token is required. The repository must be public for everyone to download without repository access. Code signing is a separate future setup.

## Development

Use Windows x64 with **Zig 0.17.0**. Clone [myzig](https://github.com/hunghg255/myzig) next to this repository (`build.zig.zon` depends on `../myzig`), build its CLI with `cd ../myzig/cli && zig build -Doptimize=ReleaseSafe`, and put `cli/zig-out/bin` on the `PATH`. [NSIS](https://nsis.sourceforge.io/) makes the installer. Node **22.12+** and **pnpm 8.15.9** are only needed for the release scripts.

```powershell
zig build test
myzig dev
myzig build
```

`myzig dev` builds and runs the app, and restarts it when its code changes. `myzig build` creates `build/windows-x86_64/Screenshot/Screenshot.exe` and an unsigned NSIS installer, `screenshot-setup-<version>-x86_64.exe`. The version comes from `build.zig.zon`; keep it equal to `package.json`'s.

## Usage

- **Ctrl+Alt+F:** capture all connected displays, including taskbars, as one image.
- **Ctrl+Alt+R:** drag one region across connected displays. Release on any screen to open the editor; Escape cancels all overlays.
- Home and tray use the same whole-desktop capture as hotkeys, without a display chooser. Screens are arranged as in Windows, including negative positions and vertical layouts. Gaps are black. Every screen is captured at its physical resolution. Maximum: 32 megapixels for the desktop and total source frames, 16384 pixels per output edge; larger configurations report an error before capture.
- Change shortcuts in Settings by focusing either field and pressing a combination, then Apply. Unavailable shortcuts are rejected and previous registrations restored.
- Draw straight lines, arrows, rectangles, circles, freehand strokes or blur. Hold Shift for a square. Color and size affect the next stroke; color also updates a selected colored object.
- Choose Select, click an outline/stroke and press Delete or use the trash button. Blur is selectable and removable.
- **Text:** click the image, enter text and choose Done or Ctrl+Enter. Enter adds a line; Escape discards the draft. Double-click existing text in Select to edit it. Text supports 2,000 Unicode code points, 20 lines, and sizes 12–160 image pixels; select it to change color/size or delete it.
- **Emoji:** pick an offline emoji, then click the image to place it. Select it to resize (16–256 image pixels) or delete. The palette uses the available colored Segoe UI Emoji glyphs; emoji colors are preserved. Escape dismisses the picker or pending placement first.
- **Detect text (OCR):** click the scan-text button on the toolbar (or Ctrl+T) to find the text of the screenshot with Windows' own OCR (`Windows.Media.Ocr`, in the languages of your Windows profile). Windows has no OCR for Vietnamese, so the app reads it with Tesseract, which is built in: it is the default when Vietnamese is among your Windows languages, and the Language list in the panel switches. The screenshot dims and the text stands out; drag over it to select (a press near the text starts there too), double-click for a line, triple-click or Ctrl+A for all, then Ctrl+C (or Copy) to copy the text. The left panel shows all the text and follows the selection both ways: what you select there shows on the screenshot. Escape clears the selection, then hides the text; choosing a tool hides it as well. The text is read from the original capture on this device, on a background thread; nothing is uploaded. If no language has OCR, add one with its OCR feature in Settings > Time & language.
- **Move and resize:** choose Select and drag an object or the inside of its selection frame to move it. Drag any of the **four corners or four edge handles** to resize. This works for arrows, shapes, freehand, blur, Text and Emoji. Shapes/strokes stretch freely; Shift on a corner keeps their ratio. Text/Emoji always keep their ratio and existing size limits. Blur moves its mask onto the new background.
- **Rotate screenshot:** click the clockwise arrow on the toolbar to rotate the whole screenshot and its annotations by 90°. Four clicks restore the original orientation. The canvas fits the new dimensions, annotations remain editable, and Copy/Save use the displayed orientation at original pixel resolution. Each new capture starts unrotated.
- **Rotate object:** select a line, arrow, rectangle/square, Text or Emoji, then drag the round handle above its frame to rotate freely through 360° in either direction. The angle is shown above the handle; hold Shift to snap to 15° steps. The eight resize handles follow the rotated axes. Text editing and size changes retain the angle. Shapes can rotate past an image edge; preview and output clip the same area.
- Lines, arrows, rectangles/squares, circles/ellipses and freehand retain a fixed stroke width in original image pixels when resized. Arrowheads are rebuilt symmetrically at the current Size, fitting shorter shafts when necessary; changing Size keeps the rotated shaft in place. Freehand caps, joins and single-point dots stay round. Select an object and use Size to change its stroke thickness. Circles can stretch into ellipses; Shift plus a corner preserves the current ratio. Blur retains its existing mask scaling.
- Release the mouse to apply a move/resize/rotation. Escape or interrupted pointer capture discards the current drag. Copy/Save and tool changes are disabled during dragging. Selection handles keep their on-screen size at any zoom and are excluded from exported images.
- Escape first discards an in-progress stroke, otherwise closes the capture. Copy/Save keep the editor open.
- Closing Settings leaves the app in the system tray. Right-click the tray icon to capture, open Settings, or Quit.

**Sharpness:** the screenshot is never resampled on export. A background (Color, Gradient, Image) grows the image around it: padding is a percentage of the output on each side, so 1920 × 1080 with 12% padding exports as 2526 × 1421 with the screenshot pixel for pixel at whole-pixel offsets. Only an output past 16384 px a side or 64 megapixels shrinks the screenshot instead (the footer then says "Screenshot scaled to fit"). The editor shows at most one screenshot pixel per screen pixel, so it looks as sharp at 125%, 150% or 200% display scaling as on the screen it came from; it shrinks to fit only when the window is smaller.

Annotations remain in original image pixels regardless of zoom. Blur uses a blurred original and a union of stroke masks; colored annotations are always above blur. Preview and PNG export share one renderer, while selection decoration is preview-only.

## Structure and privacy

`desktop/` is the whole app: capture, region selection, settings, and in `desktop/editor/` the annotation editor, drawn by Direct2D in myzig windows.

Only shortcut settings and the last successful save directory are stored in `%AppData%\Screenshot\settings.json`. Capture images are not logged, uploaded, or written to temporary files.

See [Windows QA](docs/windows-qa.md) for the validation of earlier versions. Native capture, shortcuts and dialogs need manual QA.

## Insert image

Use **Insert image** on the editor toolbar to choose a local PNG, JPG/JPEG, SVG or WebP. The image becomes a separate selectable object above the screenshot. Drag it to move, use its eight handles to resize, or use the rotation handle for 360-degree rotation (Shift snaps to 15 degrees). Shift plus a corner resize preserves the current aspect ratio. W/H accept original-image pixel dimensions; their aspect-ratio lock starts enabled. Delete removes the selected image. Copy and Save include inserted images and keep transparent pixels.

WebP needs Windows' WebP Image Extensions. Animation is imported as its first frame. JPEG EXIF orientation is applied. SVG is drawn by myzig's own rasterizer: shapes, paths and gradients; it runs no scripts and loads nothing. Export text to paths. SVG is an image object, not an editable path collection. Save still produces a flattened PNG.

Imports are limited to 20 MiB per file, 24 megapixels and 16384 pixels per edge, with a 128 MiB decoded-image/cache budget. SVG files are at most 1 MB. Images and caches remain in memory and are released on delete or session close. Blur continues to affect the original screenshot, not inserted image layers.

The editor's toolbar is one row, or two in a narrow window. Copy/Save/Cancel stay at the top right as icon buttons with tooltips. Successful Copy/Save messages appear in bold green at the bottom right.
