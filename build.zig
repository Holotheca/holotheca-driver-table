const std = @import("std");

// holotheca-driver-table: delimited table payload, one row per page.
//
// The plugin's contract types come from the `holo_sdk` module (translate-c of
// the pinned spec header plus the SDK primitives); this build only wires that
// dependency and proves the plugin two ways: in-source unit tests, and a real
// dynamic load of the built DLL through the SDK's `plugin-host`.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const spec_dir = b.option([]const u8, "spec", "path to holotheca-spec") orelse "../holotheca-spec";
    const sdk_dir = b.option([]const u8, "sdk", "path to holotheca-sdk") orelse "../holotheca-sdk";
    const platform_dir = b.option([]const u8, "platform", "path to holotheca-platform") orelse "../holotheca-platform";

    const spec_inc = b.path(b.pathJoin(&.{ spec_dir, "include" }));
    const sdk_inc = b.path(b.pathJoin(&.{ sdk_dir, "include" }));
    const c_flags = &.{ "-fno-sanitize=all", "-std=c11" };

    const translate = b.addTranslateC(.{
        .root_source_file = b.path(b.pathJoin(&.{ sdk_dir, "include/holotheca/sdk.h" })),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(sdk_inc);
    translate.addIncludePath(spec_inc);
    const holo_c = translate.createModule();

    const sdk_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path(b.pathJoin(&.{ sdk_dir, "src/holo_sdk.zig" })),
    });
    sdk_module.addImport("holo_c", holo_c);

    const module = b.createModule(.{
        .root_source_file = b.path("src/table.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("holo_sdk", sdk_module);

    const lib = b.addLibrary(.{ .name = "table", .linkage = .dynamic, .root_module = module });
    b.installArtifact(lib);

    const unit_tests = b.addTest(.{ .name = "table-tests", .root_module = module });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const host_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    host_module.addIncludePath(sdk_inc);
    host_module.addIncludePath(spec_inc);
    host_module.addIncludePath(b.path(b.pathJoin(&.{ platform_dir, "include" })));
    host_module.addCSourceFiles(.{
        .root = b.path(b.pathJoin(&.{ sdk_dir, "tests" })),
        .files = &.{"plugin_host.c"},
        .flags = c_flags,
    });
    host_module.addCSourceFiles(.{
        .root = b.path(b.pathJoin(&.{ platform_dir, "src" })),
        .files = &.{"platform.c"},
        .flags = c_flags,
    });
    const host = b.addExecutable(.{ .name = "plugin-host", .root_module = host_module });

    const dll = lib.getEmittedBin();
    const unit_dir = b.path("tests/fixtures/unit-table");

    const describe = [_][]const u8{
        "--expect-abi", "4", "--expect-id", "\"driver-table\"", "--expect-live", "0",
    };
    const probe = [_][]const u8{
        "--op", "probe", "--expect-rc", "0", "--expect-frame-count", "1",
        "--expect-frame-names", "object_lookup.v1", "--expect-balanced",
    };
    const absent = [_][]const u8{
        "--op", "absent", "--expect-rc", "0", "--expect-frame-count", "0", "--expect-balanced",
    };
    const header_row = [_][]const u8{
        "--op", "get_page", "--args", "01000000", "--stream", "--expect-blocks", "1",
        "--expect-rc", "0", "--expect-len", "7",
        "--expect-out", "69642c6e616d65", "--expect-balanced",
    };
    const data_row = [_][]const u8{
        "--op", "get_page", "--args", "02000000", "--expect-rc", "0", "--expect-len", "7",
        "--expect-out", "312c616c706861", "--expect-balanced",
    };
    const last_row = [_][]const u8{
        "--op", "get_page", "--args", "03000000", "--expect-rc", "0", "--expect-len", "6",
        "--expect-out", "322c62657461", "--expect-balanced",
    };
    const page_zero = [_][]const u8{
        "--op", "get_page", "--args", "00000000", "--expect-rc", "2",
        "--expect-msg", "page not found", "--expect-balanced",
    };
    const missing_page = [_][]const u8{
        "--op", "get_page", "--args", "09000000", "--expect-rc", "2",
        "--expect-msg", "page not found", "--expect-balanced",
    };
    const unknown_op = [_][]const u8{
        "--op", "search", "--expect-rc", "3", "--expect-balanced",
    };
    const repeated = [_][]const u8{
        "--op", "get_page", "--args", "02000000", "--repeat", "3", "--expect-rc", "0",
        "--expect-balanced",
    };
    const test_step = b.step("test", "In-source unit tests plus a real dynamic-load test");
    test_step.dependOn(&run_unit_tests.step);
    const host_cases = [_][]const []const u8{
        &describe, &probe, &absent, &header_row, &data_row, &last_row, &page_zero,
        &missing_page, &unknown_op, &repeated,
    };
    for (host_cases) |case_args| {
        const run = b.addRunArtifact(host);
        run.addFileArg(dll);
        run.addDirectoryArg(unit_dir);
        run.addArgs(case_args);
        test_step.dependOn(&run.step);
    }
}
