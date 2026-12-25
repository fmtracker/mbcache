//! Turns what a client asked into the one address that is stored and asked upstream.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { entry, search };

pub const Wanted = struct {
    /// Path and query, with the parameters sorted and encoded in one way.
    target: []const u8,
    kind: Kind,
};

pub const Error = error{ UnknownRoute, InvalidQuery, NotJson, NeedsLogin, OutOfMemory };

const entities = std.StaticStringMap(void).initComptime(.{
    .{"area"},  .{"artist"},    .{"event"},   .{"genre"},         .{"instrument"}, .{"label"},
    .{"place"}, .{"recording"}, .{"release"}, .{"release-group"}, .{"series"},     .{"work"},
});

const Param = struct {
    name: []const u8,
    value: []const u8,

    fn lessThan(_: void, a: Param, b: Param) bool {
        return switch (std.mem.order(u8, a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.value, b.value),
        };
    }
};

/// `accept` is the header of that name, the other way to ask MusicBrainz for JSON.
pub fn parse(arena: Allocator, path: []const u8, query: []const u8, accept: ?[]const u8) Error!Wanted {
    const rest = std.mem.cutPrefix(u8, path, "/ws/2/") orelse return error.UnknownRoute;
    const entity, const id = std.mem.cutScalar(u8, rest, '/') orelse .{ rest, null };
    if (!entities.has(entity)) return error.UnknownRoute;

    var target: std.ArrayList(u8) = .empty;
    try target.print(arena, "/ws/2/{s}", .{entity});
    if (id) |text| {
        const is_list = std.mem.eql(u8, entity, "genre") and std.mem.eql(u8, text, "all");
        if (!is_list and !isMbid(text)) return error.UnknownRoute;
        try target.print(arena, "/{s}", .{try std.ascii.allocLowerString(arena, text)});
    }

    var params: std.ArrayList(Param) = .empty;
    var json = if (accept) |types| std.mem.find(u8, types, "application/json") != null else false;
    var kind: Kind = .entry;
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        const name, const value = std.mem.cutScalar(u8, part, '=') orelse .{ part, "" };
        const param: Param = .{ .name = try decode(arena, name), .value = try decode(arena, value) };
        if (std.mem.eql(u8, param.name, "fmt")) {
            if (!std.mem.eql(u8, param.value, "json")) return error.NotJson;
            json = true;
            continue;
        }
        if (std.mem.eql(u8, param.name, "inc")) {
            var includes = std.mem.splitScalar(u8, param.value, ' ');
            // One user's own tags and ratings, which must not reach others.
            while (includes.next()) |include| if (std.mem.startsWith(u8, include, "user-")) return error.NeedsLogin;
        }
        if (id == null and std.mem.eql(u8, param.name, "query")) kind = .search;
        try params.append(arena, param);
    }
    if (!json) return error.NotJson;
    try params.append(arena, .{ .name = "fmt", .value = "json" });
    std.mem.sort(Param, params.items, {}, Param.lessThan);
    for (params.items, 0..) |param, i| {
        try target.append(arena, if (i == 0) '?' else '&');
        try encode(arena, &target, param.name);
        try target.append(arena, '=');
        try encode(arena, &target, param.value);
    }
    return .{ .target = target.items, .kind = kind };
}

fn isMbid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

fn decode(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '+' => out.appendAssumeCapacity(' '),
        '%' => {
            if (i + 2 >= text.len) return error.InvalidQuery;
            const high = std.fmt.charToDigit(text[i + 1], 16) catch return error.InvalidQuery;
            const low = std.fmt.charToDigit(text[i + 2], 16) catch return error.InvalidQuery;
            out.appendAssumeCapacity(high << 4 | low);
            i += 2;
        },
        else => |c| out.appendAssumeCapacity(c),
    };
    return out.items;
}

fn encode(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(arena, c);
        } else try out.print(arena, "%{X:0>2}", .{c});
    }
}

test "spellings of one request share an address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const search = "/ws/2/artist?fmt=json&limit=25&query=tag%3A%22trip%20hop%22";
    const spellings = [_][]const u8{ "query=tag:\"trip+hop\"&limit=25&fmt=json", "fmt=json&limit=25&query=tag%3a%22trip%20hop%22", "&limit=25&&query=tag:%22trip%20hop%22&fmt=json" };
    for (spellings) |query| {
        const wanted = try parse(arena, "/ws/2/artist", query, null);
        try std.testing.expectEqualStrings(search, wanted.target);
        try std.testing.expectEqual(.search, wanted.kind);
    }
    const lookup = try parse(arena, "/ws/2/artist/8F6BD1E4-FBE1-4F50-AA9B-94C450EC0F11", "inc=genres", "application/json");
    try std.testing.expectEqualStrings("/ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11?fmt=json&inc=genres", lookup.target);
    try std.testing.expectEqual(.entry, lookup.kind);
    const genres = try parse(arena, "/ws/2/genre/all", "limit=100&offset=0&fmt=json", null);
    try std.testing.expectEqualStrings("/ws/2/genre/all?fmt=json&limit=100&offset=0", genres.target);
    // An encoded plus and ampersand are part of the value.
    const signs = try parse(arena, "/ws/2/artist", "query=a%2Bb%26c&fmt=json", null);
    try std.testing.expectEqualStrings("/ws/2/artist?fmt=json&query=a%2Bb%26c", signs.target);
}

test "anything else is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = "8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11";
    for ([_][]const u8{ "/", "/ws/2", "/ws/2/", "/ws/1/artist", "/ws/2/collection", "/ws/2/artist/", "/ws/2/artist/all", "/ws/2/artist/" ++ id ++ "/tags", "/ws/2/artist/../release", "/ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f1%" }) |path| {
        try std.testing.expectError(error.UnknownRoute, parse(arena, path, "fmt=json", null));
    }
    for ([_][]const u8{ "", "fmt=xml", "fmt=json&fmt=xml" }) |query| try std.testing.expectError(error.NotJson, parse(arena, "/ws/2/artist", query, "*/*"));
    for ([_][]const u8{ "fmt=json&query=%", "fmt=json&query=%2", "fmt=json&query=%zz" }) |query| try std.testing.expectError(error.InvalidQuery, parse(arena, "/ws/2/artist", query, null));
    try std.testing.expectError(error.NeedsLogin, parse(arena, "/ws/2/artist/" ++ id, "inc=genres+user-tags&fmt=json", null));
}
