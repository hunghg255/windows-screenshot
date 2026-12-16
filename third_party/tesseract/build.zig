//! Builds Tesseract and Leptonica from source into one static library:
//! only what reading a picture in memory takes, so no image formats, no
//! network, no legacy engine, no viewer.
const std = @import("std");
const sources = @import("sources.zig");

/// The library, for `module` to link. Optimized whatever the app is:
/// unoptimized, reading a capture takes minutes.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const tess = b.dependency("tesseract", .{});
    const lept = b.dependency("leptonica", .{});
    const mod = b.createModule(.{
        .target = target,
        .optimize = .fast,
        .strip = true,
        .link_libc = true,
        .link_libcpp = true,
    });

    const gen = b.addWriteFiles();
    _ = gen.add("config_auto.h",
        \\#define HAVE_LIBJPEG 0
        \\#define HAVE_LIBTIFF 0
        \\#define HAVE_LIBPNG 0
        \\#define HAVE_LIBZ 0
        \\#define HAVE_LIBGIF 0
        \\#define HAVE_LIBUNGIF 0
        \\#define HAVE_LIBWEBP 0
        \\#define HAVE_LIBWEBP_ANIM 0
        \\#define HAVE_LIBJP2K 0
        \\#define HAVE_FMEMOPEN 0
        \\#define HAVE_FSTATAT 0
        \\#define HAVE_DIRFD 0
        \\
    );
    _ = gen.add("endianness.h", "#define L_LITTLE_ENDIAN\n");
    _ = gen.add("tesseract/version.h",
        \\#pragma once
        \\#define TESSERACT_MAJOR_VERSION 5
        \\#define TESSERACT_MINOR_VERSION 5
        \\#define TESSERACT_MICRO_VERSION 2
        \\#define TESSERACT_VERSION ((5 << 16) | (5 << 8) | 2)
        \\#define TESSERACT_VERSION_STR "5.5.2"
        \\
    );
    addIncludes(b, mod, gen, tess, lept);

    mod.addCSourceFiles(.{ .root = lept.path("src"), .files = &sources.leptonica, .flags = &.{ "-DHAVE_CONFIG_H", "-w", "-fno-sanitize=undefined" } });

    const x86 = target.result.cpu.arch == .x86_64;
    const base = [_][]const u8{ "-std=c++17", "-DHAVE_CONFIG_H", "-DDISABLED_LEGACY_ENGINE", "-DGRAPHICS_DISABLED", "-DNOMINMAX", "-D_USE_MATH_DEFINES", "-w", "-fno-sanitize=undefined" };
    const simd = [_][]const u8{ "-DHAVE_AVX", "-DHAVE_AVX2", "-DHAVE_FMA", "-DHAVE_SSE4_1" };
    const flags: []const []const u8 = if (x86) &(base ++ simd) else &base;
    const root = tess.path("");
    mod.addCSourceFiles(.{ .root = root, .files = &sources.tesseract, .flags = flags });
    mod.addCSourceFiles(.{ .root = root, .files = &.{ "src/arch/dotproduct.cpp", "src/arch/simddetect.cpp", "src/arch/intsimdmatrix.cpp" }, .flags = flags });
    // Chosen at run time by what the processor has (simddetect.cpp). Each
    // is built for a processor that has it: the flags alone (-mavx2) don't
    // turn on what the app's target leaves out.
    if (x86) for ([_]struct { []const u8, []const std.Target.x86.Feature }{
        .{ "dotproductsse", &.{.sse4_1} },
        .{ "intsimdmatrixsse", &.{.sse4_1} },
        .{ "dotproductavx", &.{.avx} },
        .{ "intsimdmatrixavx2", &.{.avx2} },
        .{ "dotproductfma", &.{ .avx, .fma } },
    }) |file| {
        var query = target.query;
        query.cpu_features_add.addFeatureSet(std.Target.x86.featureSet(file[1]));
        const one = b.createModule(.{
            .target = b.resolveTargetQuery(query),
            .optimize = .fast,
            .strip = true,
            .link_libc = true,
            .link_libcpp = true,
        });
        addIncludes(b, one, gen, tess, lept);
        one.addCSourceFile(.{ .file = tess.path(b.fmt("src/arch/{s}.cpp", .{file[0]})), .flags = flags });
        mod.addObject(b.addObject(.{ .name = file[0], .root_module = one }));
    };
    if (target.result.os.tag == .windows) mod.linkSystemLibrary("ws2_32", .{});
    return b.addLibrary(.{ .name = "tesseract", .linkage = .static, .root_module = mod });
}

fn addIncludes(b: *std.Build, mod: *std.Build.Module, gen: *std.Build.Step.WriteFile, tess: *std.Build.Dependency, lept: *std.Build.Dependency) void {
    mod.addIncludePath(gen.getDirectory());
    mod.addIncludePath(lept.path("src"));
    mod.addIncludePath(tess.path("include"));
    for ([_][]const u8{ "api", "arch", "ccmain", "ccstruct", "ccutil", "classify", "cutil", "dict", "lstm", "textord", "viewer", "wordrec" }) |dir|
        mod.addIncludePath(tess.path(b.fmt("src/{s}", .{dir})));
}
