const std = @import("std");
const lib = @import("mbcache");

pub const std_options: std.Options = .{ .logFn = lib.process.log };

pub fn main(init: std.process.Init) !void {
    lib.process.avoidHugePages();
    const config = lib.Config.fromEnv(init.environ_map) catch |err| {
        std.debug.print("configuration error: {t}\n", .{err});
        std.process.exit(2);
    };
    try lib.run(init.io, init.gpa, config);
}
