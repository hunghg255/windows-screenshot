# Tesseract

Reads Vietnamese in the app (`desktop/tesseract.zig`): Windows' own OCR has no Vietnamese.

- `build.zig` builds [Tesseract](https://github.com/tesseract-ocr/tesseract) 5.5.2 (Apache-2.0) and [Leptonica](https://github.com/DanBloomberg/leptonica) 1.86.0 (BSD-2-Clause) from source, fetched as `build.zig.zon` pins them. The first build takes a few minutes; then it is cached.
- `sources.zig`: their source files, from their CMake lists. Update it with the versions.
- `vie.traineddata`: the Vietnamese model, from [tessdata_fast](https://github.com/tesseract-ocr/tessdata_fast) (Apache-2.0).
