const std = @import("std");
const tesseract = @import("third_party/tesseract/build.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Set by `myzig build`: release builds without debug information, and
    // Windows' icon, manifest and version information.
    const strip = b.option(bool, "strip", "Strip debug information");
    const win32_res = b.option([]const u8, "win32-res", "A compiled resource file (.res) to link on Windows");

    const myzig = b.dependency("myzig", .{ .target = target, .optimize = optimize }).module("myzig");
    const root = b.createModule(.{
        .root_source_file = b.path("desktop/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "myzig", .module = myzig }},
    });
    // Reads Vietnamese, which Windows' OCR does not (desktop/tesseract.zig).
    const tess = tesseract.add(b, target);
    addTesseract(b, root, tess);
    if (win32_res) |res| if (target.result.os.tag == .windows) root.addObjectFile(.{ .cwd_relative = res });

    const exe = b.addExecutable(.{ .name = "screenshot", .root_module = root });
    // Set by `myzig build`: a Windows app that opens no console.
    if (b.option(bool, "windows-gui", "A Windows app without a console") orelse false) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the app").dependOn(&run.step);

    const tests_root = b.createModule(.{
        .root_source_file = b.path("desktop/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "myzig", .module = myzig }},
    });
    addTesseract(b, tests_root, tess);
    const tests = b.addTest(.{ .root_module = tests_root });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}

fn addTesseract(b: *std.Build, module: *std.Build.Module, lib: *std.Build.Step.Compile) void {
    module.linkLibrary(lib);
    module.addAnonymousImport("vie.traineddata", .{ .root_source_file = b.path("third_party/tesseract/vie.traineddata") });
}
