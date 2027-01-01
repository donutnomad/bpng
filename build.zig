const std = @import("std");

const Platform = struct { query: std.Target.Query, go: ?[]const u8 = null, rust: []const u8 };
const platforms = [_]Platform{
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .go = "go/libbpng_darwin_arm64.a", .rust = "rust/prebuilt/libbpng_macos_aarch64.a" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .cpu_model = v2 }, .go = "go/libbpng_darwin_amd64.a", .rust = "rust/prebuilt/libbpng_macos_x86_64.a" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu, .glibc_version = glibc }, .go = "go/libbpng_linux_arm64.a", .rust = "rust/prebuilt/libbpng_linux_aarch64.a" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu, .glibc_version = glibc, .cpu_model = v2 }, .go = "go/libbpng_linux_amd64.a", .rust = "rust/prebuilt/libbpng_linux_x86_64.a" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu, .cpu_model = v2 }, .go = "go/libbpng_windows_amd64.a", .rust = "rust/prebuilt/libbpng_windows_x86_64.a" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .msvc, .cpu_model = v2 }, .rust = "rust/prebuilt/libbpng_windows_x86_64_msvc.a" },
};
/// Processors since about 2009.
const v2: std.Target.Query.CpuModel = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 };
const glibc: std.SemanticVersion = .{ .major = 2, .minor = 17, .patch = 0 };

fn clib(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "bpng",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
            .pic = true,
            // Threads must be made by the C library of the program this ends up in.
            .link_libc = target.result.os.tag != .windows,
        }),
    });
    // The linker of Visual Studio rejects Zig's compiler_rt, and its own runtime has all that is needed.
    lib.bundle_compiler_rt = target.result.abi != .msvc;
    return lib;
}

fn cli(b: *std.Build, lib: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, lab: bool) *std.Build.Step.Compile {
    const config = b.addOptions();
    config.addOption(bool, "lab", lab);
    return b.addExecutable(.{
        .name = if (lab) "bpng-lab" else "bpng",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "bpng", .module = lib }, .{ .name = "config", .module = config.createModule() } },
        }),
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // An encoder is only useful optimised, so plain `zig build` means the fast mode.
    const optimize = b.option(std.builtin.Optimize, "optimize", "debug, safe, fast (default) or small") orelse .fast;

    const lib = b.addModule("bpng", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(cli(b, lib, target, optimize, false));
    // `zig build lab`: the same program with more options for the scripts in bench/.
    b.step("lab", "Build bpng-lab, for tuning and measuring").dependOn(&b.addInstallArtifact(cli(b, lib, target, optimize, true), .{}).step);

    // `zig build lib`: the static library behind lib/c/bpng.h, for one target. `zig build sdk` builds it
    // for every platform the Go and Rust packages in lib/ come with, and puts it there.
    const one = b.step("lib", "Build the C library for one target into zig-out/lib");
    one.dependOn(&b.addInstallArtifact(clib(b, target, optimize), .{}).step);
    one.dependOn(&b.addInstallHeaderFile(b.path("lib/c/bpng.h"), "bpng.h").step);
    const sdk = b.step("sdk", "Build the C library for all platforms into lib/go and lib/rust");
    for (platforms) |p| {
        var bin = clib(b, b.resolveTargetQuery(p.query), .fast).getEmittedBin();
        if (p.query.os_tag != .macos) {
            // Packed again by name, because these archives remember where on this computer their parts were.
            const apart = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "x" });
            const parts = apart.addPrefixedOutputDirectoryArg("--output=", "parts");
            apart.addFileArg(bin);
            const pack = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcsD" });
            bin = pack.addOutputFileArg("libbpng.a");
            for ([_][]const u8{ "bpng_zcu", "compiler_rt" }) |part| {
                if (p.query.abi == .msvc and part[0] == 'c') continue;
                pack.addFileArg(parts.path(b, b.fmt("{s}{s}", .{ part, if (p.query.os_tag == .windows) ".obj" else ".o" })));
            }
        }
        for ([_]?[]const u8{ p.go, p.rust }) |name| {
            if (name) |n| sdk.dependOn(&b.addInstallFileWithDir(bin, .{ .custom = "../lib" }, n).step);
        }
    }
    sdk.dependOn(&b.addInstallFileWithDir(b.path("lib/c/bpng.h"), .{ .custom = "../lib" }, "go/bpng.h").step);

    // `zig build web`: the library for browsers, used by the page in docs/.
    const wasm = b.addExecutable(.{
        .name = "bpng",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .simd128, .bulk_memory, .sign_ext, .nontrapping_fptoint }),
            }),
            .optimize = .fast,
            .strip = true,
            .single_threaded = true,
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    wasm.stack_size = 4 << 20;
    b.step("web", "Build the WebAssembly module into docs/").dependOn(&b.addInstallFileWithDir(wasm.getEmittedBin(), .{ .custom = "../docs" }, "bpng.wasm").step);

    // Tests always run with safety checks on.
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .safe,
    }) });
    b.step("test", "Run the unit and round-trip tests").dependOn(&b.addRunArtifact(tests).step);
}
