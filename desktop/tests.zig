//! The unit tests: `zig build test`.
test {
    _ = @import("com.zig");
    _ = @import("d2d.zig");
    _ = @import("editor/assets.zig");
    _ = @import("editor/editor.zig");
    _ = @import("editor/model.zig");
    _ = @import("editor/scene.zig");
    _ = @import("editor/text_layer.zig");
    _ = @import("editor/view.zig");
    _ = @import("geometry.zig");
    _ = @import("image.zig");
    _ = @import("ocr.zig");
    _ = @import("tesseract.zig");
    _ = @import("overlay.zig");
    _ = @import("settings.zig");
    _ = @import("settings_view.zig");
    _ = @import("win32.zig");
}
