//! One call to MusicBrainz.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The largest answer kept, far above any seen.
const max_body = 16 * 1024 * 1024;

/// The slices live in the arena given to `get`.
pub const Answer = union(enum) {
    found: []const u8,
    not_found: []const u8,
    /// MusicBrainz says that the request itself is wrong.
    refused: []const u8,
    /// Path and query of the address to ask instead.
    moved: []const u8,
};

/// All of them are temporary.
pub const Error = error{ Busy, Unreachable, TimedOut, BadResponse, OutOfMemory, Canceled };

pub const Options = struct { base: []const u8, user_agent: []const u8, timeout: std.Io.Duration };

pub fn get(http: *std.http.Client, arena: Allocator, target: []const u8, options: Options) Error!Answer {
    const Outcome = union(enum) { answer: Error!Answer, deadline: std.Io.Cancelable!void };
    const io = http.io;
    var buffer: [2]Outcome = undefined;
    var select: std.Io.Select(Outcome) = .init(io, &buffer);
    // Joins the loser before returning, so `arena` is no longer in use.
    defer select.cancelDiscard();
    select.concurrent(.answer, call, .{ http, arena, target, options }) catch return error.Unreachable;
    select.concurrent(.deadline, std.Io.sleep, .{ io, options.timeout, .awake }) catch return error.Unreachable;
    return switch (try select.await()) {
        .answer => |answer| answer,
        .deadline => error.TimedOut,
    };
}

fn call(http: *std.http.Client, arena: Allocator, target: []const u8, options: Options) Error!Answer {
    const url = try std.mem.concat(arena, u8, &.{ options.base, target });
    var request = http.request(.GET, std.Uri.parse(url) catch return error.BadResponse, .{
        .headers = .{ .user_agent = .{ .override = options.user_agent }, .accept_encoding = .omit },
        // A redirect is another call, and must wait for its own turn.
        .redirect_behavior = .unhandled,
        // The next call may be hours away, on a connection that is closed by then.
        .keep_alive = false,
    }) catch |err| return transport(err);
    defer request.deinit();
    request.sendBodiless() catch |err| return transport(err);
    var response = request.receiveHead(&.{}) catch |err| return transport(err);
    const status: u16 = @backingInt(response.head.status);
    switch (status) {
        200, 400, 404 => {},
        301, 302, 303, 307, 308 => {
            const location = response.head.location orelse return error.BadResponse;
            return .{ .moved = try arena.dupe(u8, targetOf(options.base, location) orelse return error.BadResponse) };
        },
        429, 503 => return error.Busy,
        else => return if (status >= 500) error.Unreachable else error.BadResponse,
    }
    const body = response.reader(&.{}).allocRemaining(arena, .limited(max_body)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.BadResponse,
        error.ReadFailed => return error.Unreachable,
    };
    if (!try std.json.validate(arena, body)) return error.BadResponse;
    return switch (status) {
        200 => .{ .found = body },
        404 => .{ .not_found = body },
        else => .{ .refused = body },
    };
}

fn transport(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.Unreachable,
    };
}

/// The part of a redirect to ask from `base`; null when it leads elsewhere.
fn targetOf(base: []const u8, location: []const u8) ?[]const u8 {
    const whole = location[0 .. std.mem.findScalar(u8, location, '#') orelse location.len];
    const target = if (std.mem.startsWith(u8, whole, "/")) whole else target: {
        const host = authority(base) orelse return null;
        const other = authority(whole) orelse return null;
        if (!std.ascii.eqlIgnoreCase(host, other)) return null;
        break :target whole[std.mem.find(u8, whole, "://").? + 3 + other.len ..];
    };
    return if (std.mem.startsWith(u8, target, "/ws/2/")) target else null;
}

fn authority(url: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, url, "://") orelse return null) + 3;
    return url[start .. std.mem.findScalarPos(u8, url, start, '/') orelse url.len];
}

test "a redirect stays with MusicBrainz" {
    const base = "https://musicbrainz.org";
    const target = "/ws/2/release/114bdc29-02ca-45e8-83cb-9b2dae354e20?inc=genres&fmt=json";
    try std.testing.expectEqualStrings(target, targetOf(base, "https://musicbrainz.org" ++ target).?);
    try std.testing.expectEqualStrings(target, targetOf(base, target ++ "#top").?);
    for ([_][]const u8{ "https://example.org" ++ target, "https://musicbrainz.org@example.org" ++ target, "//example.org" ++ target, "https://musicbrainz.org/login", "https://musicbrainz.org", "" }) |location| {
        try std.testing.expectEqual(null, targetOf(base, location));
    }
}
