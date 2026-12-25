const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const httpz = b.dependency("httpz", .{ .target = target, .optimize = optimize }).module("httpz");
    const pg = b.dependency("pg", .{ .target = target, .optimize = optimize }).module("pg");
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);
    const mod = b.addModule("mbcache", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "httpz", .module = httpz }, .{ .name = "pg", .module = pg } },
    });
    mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "mbcache",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "mbcache", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "Run the service").dependOn(&run_cmd.step);

    const integration = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mbcache", .module = mod },
            .{ .name = "httpz", .module = httpz },
            .{ .name = "pg", .module = pg },
        },
    });

    const test_step = b.step("test", "Run tests (needs TEST_DATABASE_URL, see scripts/with-postgres.sh)");
    const filters = b.option([]const []const u8, "test-filter", "Run only tests with this in their name") orelse &.{};
    const check_step = b.step("check", "Compile without installing or running");
    check_step.dependOn(&exe.step);

    for ([_]*std.Build.Module{ mod, integration }) |module| {
        const tests = b.addTest(.{ .root_module = module, .filters = filters });
        check_step.dependOn(&tests.step);
        const run_tests = b.addRunArtifact(tests);
        // The database is an input the build graph cannot see, so never reuse a result.
        run_tests.has_side_effects = true;
        test_step.dependOn(&run_tests.step);
    }
}
