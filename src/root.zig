//! A cache in front of the MusicBrainz web service.
const std = @import("std");
pub const Config = @import("config.zig").Config;
pub const process = @import("process.zig");
pub const store = @import("store.zig");
pub const app = @import("app.zig");

/// Serves until the process ends.
pub fn run(io: std.Io, gpa: std.mem.Allocator, config: Config) !void {
    const conns = try store.open(io, gpa, config.database_url);
    defer conns.deinit();
    try store.createTable(conns);
    var state: app.App = undefined;
    try state.start(io, gpa, conns, config);
    defer state.stop();
    var server = try app.initServer(&state);
    defer server.deinit();
    std.log.info("listening on {f}", .{config.listen});
    try server.listen();
}

test {
    _ = Config;
    _ = app;
    _ = @import("request.zig");
    _ = @import("upstream.zig");
}
