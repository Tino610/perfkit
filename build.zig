const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    });
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "perfkit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/perfkit_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = .static,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run perfkit");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    const test_modules = [_][]const u8{
        "src/perfkit_main.zig",
        "src/perfkit_data.zig",
        "src/perfkit_process.zig",
        "src/perfkit_analysis.zig",
    };
    for (test_modules) |path| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    const integration_test = b.addSystemCommand(&.{ "python3", "tests/process_tree_cleanup.py" });
    integration_test.addArtifactArg(exe);
    const integration_step = b.step("test-integration", "Run process-tree integration tests");
    integration_step.dependOn(&integration_test.step);
}
