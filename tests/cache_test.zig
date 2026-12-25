const std = @import("std");
const harness = @import("harness.zig");
const fake = @import("fake.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectString = std.testing.expectEqualStrings;

const portishead = "/ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11?inc=genres&fmt=json";
const roads = "/ws/2/recording/8a49dba0-253a-4535-b87f-78bb035336ce?inc=artist-credits+releases+release-groups+genres&fmt=json";
const genres = "/ws/2/genre/all?limit=100&offset=0&fmt=json";
const roads_search = "/ws/2/recording?query=recording%3A%22Roads%22%20AND%20artist%3A%22Portishead%22&limit=25&fmt=json";
const tag_search = "/ws/2/artist?query=tag%3A%22trip%20hop%22&limit=25&fmt=json";

const missing_body = "{\"help\":\"For usage, please see: https://musicbrainz.org/development/mmd\",\"error\":\"Not Found\"}";

/// The service with an empty database, in front of a fake MusicBrainz.
const Setup = struct {
    arena: std.heap.ArenaAllocator,
    db: harness.TestDb,
    upstream: *fake.Fake,
    app: *harness.TestApp,

    fn init(routes: []const fake.Route, options: harness.TestApp.Options) !Setup {
        var db = try harness.TestDb.create(gpa);
        errdefer db.destroy();
        const upstream = try fake.Fake.start(gpa, routes);
        errdefer upstream.deinit();
        const app = try harness.TestApp.start(&db, upstream.url, options);
        return .{ .arena = .init(gpa), .db = db, .upstream = upstream, .app = app };
    }

    fn deinit(s: *Setup) void {
        s.app.stop();
        s.upstream.deinit();
        s.db.destroy();
        s.arena.deinit();
    }

    fn get(s: *Setup, path: []const u8) !harness.Response {
        return s.app.get(s.arena.allocator(), path);
    }

    fn calls(s: *Setup) !usize {
        return s.upstream.count("");
    }

    fn waitForCalls(s: *Setup, wanted: usize) !void {
        for (0..500) |_| {
            if (try s.calls() >= wanted) return;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TooFewCalls;
    }
};

/// Asks for all `paths` at once and returns the statuses.
fn together(app: *harness.TestApp, comptime count: usize, paths: [count][]const u8) ![count]u16 {
    const Client = struct {
        fn run(target: *harness.TestApp, path: []const u8, status: *u16) void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            status.* = if (target.get(arena.allocator(), path)) |response| response.status else |_| 0;
        }
    };
    var statuses: [count]u16 = undefined;
    var clients: [count]std.Thread = undefined;
    for (&clients, &statuses, paths) |*client, *status, path| client.* = try .spawn(.{}, Client.run, .{ app, path, status });
    for (clients) |client| client.join();
    return statuses;
}

test "a second identical request makes no outgoing call" {
    const routes = [_]fake.Route{
        .{ .match = "/ws/2/artist/", .body = @embedFile("fixtures/artist-portishead.json") },
        .{ .match = "/ws/2/recording/", .body = @embedFile("fixtures/recording-roads.json") },
        .{ .match = "/ws/2/genre/all", .body = @embedFile("fixtures/genres.json") },
        .{ .match = "/ws/2/recording?", .body = @embedFile("fixtures/search-roads-dummy.json") },
        .{ .match = "/ws/2/artist?", .body = @embedFile("fixtures/search-tag-trip-hop.json") },
    };
    var s: Setup = try .init(&routes, .{});
    defer s.deinit();
    for ([_][]const u8{ portishead, roads, genres, roads_search, tag_search }, routes, 1..) |path, route, calls| {
        for (0..2) |_| {
            const response = try s.get(path);
            try expectEqual(200, response.status);
            try expectString(route.body, response.body);
            try expectString("application/json; charset=utf-8", response.header("content-type").?);
            try expectEqual(calls, try s.calls());
        }
    }
    // The same request, spelled in another way.
    try expectEqual(200, (try s.get("/ws/2/artist?fmt=json&limit=25&query=tag:%22trip+hop%22")).status);
    try expectEqual(5, try s.calls());
    for (s.upstream.requests()) |seen| try expectString("mbcache/0.1.0 ( tests@example.org )", seen.user_agent);
    try expectString("/ws/2/artist?fmt=json&limit=25&query=tag%3A%22trip%20hop%22", s.upstream.requests()[4].target);
}

test "20 concurrent misses for one key make one call" {
    var s: Setup = try .init(&.{
        .{ .match = "/ws/2/artist/", .delay_ms = 300 },
        .{ .match = "/ws/2/genre/", .status = 500, .delay_ms = 300 },
    }, .{});
    defer s.deinit();
    try expectEqual(@as([20]u16, @splat(200)), try together(s.app, 20, @splat(portishead)));
    try expectEqual(1, try s.calls());
    // A failure is shared too.
    try expectEqual(@as([20]u16, @splat(503)), try together(s.app, 20, @splat(genres)));
    try expectEqual(2, try s.calls());
}

test "outgoing calls are never closer than one second" {
    const merged = "/ws/2/artist/00000000-0000-4000-8000-000000000001?fmt=json";
    var s: Setup = try .init(&.{
        .{ .match = "000000000001", .status = 301, .location = portishead },
        .{ .match = "/ws/2/artist/" },
        .{ .match = "/ws/2/genre/", .status = 503, .times = 1 },
        .{ .match = "/ws/2/genre/" },
        .{ .match = "/ws/2/recording", .delay_ms = 500 },
    }, .{ .min_interval = .fromSeconds(1), .max_wait = .fromSeconds(20) });
    defer s.deinit();
    try expectEqual([4]u16{ 200, 200, 200, 200 }, try together(s.app, 4, .{ merged, genres, roads, roads_search }));
    const seen = s.upstream.requests();
    try expectEqual(6, seen.len);
    for (seen[0 .. seen.len - 1], seen[1..]) |earlier, later| {
        const gap = earlier.at.durationTo(later.at).toMilliseconds();
        // The second starts after the answer to the first, which takes half a second here.
        const slow = std.mem.startsWith(u8, earlier.target, "/ws/2/recording");
        if (gap < @as(i64, if (slow) 1500 else 1000)) {
            std.debug.print("{d} ms between {s} and {s}\n", .{ gap, earlier.target, later.target });
            return error.TooClose;
        }
    }
}

test "a slow miss answers 503 and the retry is a hit" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/artist/", .body = "{\"name\":\"Portishead\"}", .delay_ms = 900 }}, .{ .max_wait = .fromMilliseconds(300) });
    defer s.deinit();
    const start: std.Io.Timestamp = .now(io, .awake);
    const slow = try s.get(portishead);
    const waited = start.untilNow(io, .awake).toMilliseconds();
    try expectEqual(503, slow.status);
    try expectString("2", slow.header("retry-after").?);
    if (waited < 300 or waited > 800) return error.WrongWait;

    try io.sleep(.fromMilliseconds(1200), .awake);
    const retry = try s.get(portishead);
    try expectEqual(200, retry.status);
    try expectString("{\"name\":\"Portishead\"}", retry.body);
    try expectEqual(1, try s.calls());
}

test "an expired entry is served while MusicBrainz is down" {
    var s: Setup = try .init(&.{
        .{ .match = "/ws/2/artist/", .body = "{\"v\":1}", .times = 1 },
        .{ .match = "/ws/2/artist/", .status = 503, .body = "{\"error\":\"busy\"}" },
    }, .{});
    defer s.deinit();
    _ = try s.get(portishead);
    try s.app.age(31 * 86400);
    for (0..3) |_| {
        const response = try s.get(portishead);
        try expectEqual(200, response.status);
        try expectString("{\"v\":1}", response.body);
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    if (try s.calls() < 2) return error.NotRefreshed;

    // Now nothing answers at all.
    s.upstream.stop();
    for (0..3) |_| {
        try expectString("{\"v\":1}", (try s.get(portishead)).body);
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try expectEqual(503, (try s.get(genres)).status);
}

test "an expired entry is refreshed in the background" {
    var s: Setup = try .init(&.{
        .{ .match = "/ws/2/", .body = "{\"v\":1}", .times = 2 },
        .{ .match = "/ws/2/", .body = "{\"v\":2}", .delay_ms = 400 },
    }, .{});
    defer s.deinit();
    _ = try s.get(portishead);
    _ = try s.get(tag_search);

    // Seven days are too many for a search, and few for an entry.
    try s.app.age(7 * 86400 + 5);
    try expectString("{\"v\":1}", (try s.get(portishead)).body);
    const start: std.Io.Timestamp = .now(io, .awake);
    try expectString("{\"v\":1}", (try s.get(tag_search)).body);
    if (start.untilNow(io, .awake).toMilliseconds() > 300) return error.WaitedForRefresh;
    try expectString("{\"v\":1}", (try s.get(tag_search)).body);
    try io.sleep(.fromMilliseconds(800), .awake);
    try expectString("{\"v\":2}", (try s.get(tag_search)).body);
    try expectEqual(3, try s.calls());

    try s.app.age(23 * 86400);
    try expectString("{\"v\":1}", (try s.get(portishead)).body);
    try s.waitForCalls(4);
}

test "a failure is not stored and answers 503" {
    var s: Setup = try .init(&.{
        .{ .match = "/ws/2/artist/", .status = 503, .body = "{\"error\":\"busy\"}", .times = 5 },
        .{ .match = "/ws/2/artist/", .status = 429, .body = "{}", .times = 5 },
        .{ .match = "/ws/2/artist/", .status = 500, .body = "{}", .times = 1 },
        .{ .match = "/ws/2/artist/", .status = 403, .body = "{}", .times = 1 },
        .{ .match = "/ws/2/artist/", .body = "{\"name\":\"Porti", .times = 1 },
        .{ .match = "/ws/2/artist/", .body = "", .times = 1 },
        .{ .match = "/ws/2/artist/", .status = 404, .body = "<html>no such page</html>", .times = 1 },
        .{ .match = "/ws/2/artist/", .status = 301, .location = "https://example.org/ws/2/artist", .times = 1 },
        .{ .match = "/ws/2/artist/", .delay_ms = 600, .times = 1 },
        .{ .match = "/ws/2/artist/", .body = "{\"name\":\"Portishead\"}" },
    }, .{ .call_timeout = .fromMilliseconds(300) });
    defer s.deinit();
    // A busy MusicBrainz is asked five times.
    for ([_]usize{ 5, 10, 11, 12, 13, 14, 15, 16, 17 }) |calls| {
        const response = try s.get(portishead);
        try expectEqual(503, response.status);
        if (response.header("retry-after") == null) return error.NoRetryAfter;
        try expectEqual(calls, try s.calls());
        try expectEqual(0, try s.app.stored());
    }
    try expectString("{\"name\":\"Portishead\"}", (try s.get(portishead)).body);
    try expectEqual(1, try s.app.stored());
}

test "MusicBrainz's own 404 is kept for a day" {
    var s: Setup = try .init(&.{
        .{ .match = "/ws/2/artist/", .status = 404, .body = missing_body, .times = 1 },
        .{ .match = "/ws/2/artist/", .body = "{\"name\":\"new\"}" },
    }, .{});
    defer s.deinit();
    for (0..2) |_| {
        const response = try s.get(portishead);
        try expectEqual(404, response.status);
        try expectString(missing_body, response.body);
    }
    try expectEqual(1, try s.calls());
    try s.app.age(86400);
    try expectEqual(404, (try s.get(portishead)).status);
    try s.waitForCalls(2);
    try io.sleep(.fromMilliseconds(200), .awake);
    try expectEqual(200, (try s.get(portishead)).status);
}

test "a request that MusicBrainz refuses is passed on, not stored" {
    const body = "{\"error\":\"bogus is not a valid inc parameter for the artist resource.\"}";
    var s: Setup = try .init(&.{.{ .match = "/ws/2/artist/", .status = 400, .body = body }}, .{});
    defer s.deinit();
    const response = try s.get(portishead);
    try expectEqual(400, response.status);
    try expectString(body, response.body);
    try expectEqual(0, try s.app.stored());
}

test "a merged MBID is stored under the requested key" {
    const merged = "/ws/2/artist/00000000-0000-4000-8000-000000000001?fmt=json&inc=genres";
    const loop = "/ws/2/artist/00000000-0000-4000-8000-000000000002?fmt=json";
    var s: Setup = try .init(&.{
        .{ .match = "000000000001", .status = 301, .location = portishead, .body = "{\"from\":\"redirect\"}" },
        .{ .match = "000000000002", .status = 301, .location = loop },
        .{ .match = "/ws/2/artist/8f6bd1e4", .body = "{\"name\":\"Portishead\"}" },
    }, .{});
    defer s.deinit();
    for (0..2) |_| try expectString("{\"name\":\"Portishead\"}", (try s.get(merged)).body);
    try expectEqual(2, try s.calls());
    // The target was not asked for, so it is not stored.
    _ = try s.get(portishead);
    try expectEqual(3, try s.calls());

    try expectEqual(503, (try s.get(loop)).status);
    try expectEqual(7, try s.calls());
}

test "a full queue answers 503 at once" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/", .delay_ms = 1000 }}, .{ .queue_size = 2, .max_wait = .fromMilliseconds(100) });
    defer s.deinit();
    const path = "/ws/2/artist/00000000-0000-4000-8000-00000000000{d}?fmt=json";
    // The first one is being fetched and two more wait.
    inline for (0..3) |i| {
        const response = try s.get(std.fmt.comptimePrint(path, .{i}));
        try expectEqual(503, response.status);
        try expectString("{\"error\":\"still asking MusicBrainz, try again\"}", response.body);
    }
    const response = try s.get(std.fmt.comptimePrint(path, .{3}));
    try expectEqual(503, response.status);
    try expectString("{\"error\":\"too many requests are waiting\"}", response.body);
    try expectString("4", response.header("retry-after").?);
    // One that waits already is not turned away.
    try expectString("{\"error\":\"still asking MusicBrainz, try again\"}", (try s.get(std.fmt.comptimePrint(path, .{2}))).body);
}

test "only GET and known routes are served" {
    var s: Setup = try .init(&.{}, .{});
    defer s.deinit();
    for ([_]std.http.Method{ .POST, .PUT, .DELETE, .HEAD }) |method| {
        const response = try s.app.request(s.arena.allocator(), method, portishead);
        try expectEqual(405, response.status);
        try expectString("GET", response.header("allow").?);
    }
    for ([_][]const u8{ "/", "/ws/2/collection?fmt=json", "/ws/2/artist/x?fmt=json", "/ws/2/artist?query=x", "/ws/2/artist?query=%zz&fmt=json" }) |path| {
        try expectEqual(400, (try s.get(path)).status);
    }
    try expectEqual(0, try s.calls());
}

test "stored answers are served while many clients wait" {
    var s: Setup = try .init(&.{
        .{ .match = "/ws/2/artist/", .body = "{\"v\":1}" },
        .{ .match = "/ws/2/genre/", .delay_ms = 2500 },
    }, .{});
    defer s.deinit();
    _ = try s.get(portishead);
    const Crowd = struct {
        fn run(app: *harness.TestApp) void {
            _ = together(app, 150, @splat(genres)) catch {};
        }
    };
    const crowd: std.Thread = try .spawn(.{}, Crowd.run, .{s.app});
    defer crowd.join();
    try io.sleep(.fromMilliseconds(1000), .awake);
    const start: std.Io.Timestamp = .now(io, .awake);
    try expectEqual(200, (try s.get(portishead)).status);
    if (start.untilNow(io, .awake).toMilliseconds() > 500) return error.HitHadToWait;
}

test "a second service serves stored answers but makes no calls" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/", .body = "{\"v\":1}" }}, .{});
    defer s.deinit();
    _ = try s.get(portishead);
    const arena = s.arena.allocator();
    const second = try harness.TestApp.start(&s.db, s.upstream.url, .{});
    defer second.stop();
    try expectEqual(200, (try second.get(arena, portishead)).status);
    try expectEqual(503, (try second.get(arena, genres)).status);
    try expectEqual(1, try s.calls());
}

test "the service recovers when its database connections drop" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/", .body = "{\"v\":1}" }}, .{});
    defer s.deinit();
    _ = try s.get(portishead);
    const admin = try s.db.pool();
    defer admin.deinit();
    _ = try admin.exec("select pg_terminate_backend(pid) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid()", .{});
    for (0..10) |_| {
        if ((try s.get(genres)).status == 200) return expectEqual(2, try s.calls());
    }
    return error.DidNotRecover;
}

test "clients that arrive as a fetch ends make no second call" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/" }}, .{});
    defer s.deinit();
    const keys = 60;
    for (0..keys) |i| {
        const path = try std.fmt.allocPrint(s.arena.allocator(), "/ws/2/artist?query={d}&fmt=json", .{i});
        try expectEqual(@as([16]u16, @splat(200)), try together(s.app, 16, @splat(path)));
    }
    try expectEqual(keys, try s.calls());
}

test "a busy MusicBrainz is asked again" {
    const merged = "/ws/2/artist/00000000-0000-4000-8000-000000000001?fmt=json&inc=genres";
    var s: Setup = try .init(&.{
        .{ .match = "000000000001", .status = 503, .times = 2 },
        .{ .match = "000000000001", .status = 301, .location = portishead },
        .{ .match = "/ws/2/artist/8f6bd1e4", .status = 429, .times = 2 },
        .{ .match = "/ws/2/artist/8f6bd1e4", .body = "{\"name\":\"Portishead\"}" },
    }, .{});
    defer s.deinit();
    try expectString("{\"name\":\"Portishead\"}", (try s.get(merged)).body);
    // The redirect is not asked for again.
    try expectEqual(6, try s.calls());
}

test "a stuck database does not hold up a client" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/" }}, .{});
    defer s.deinit();
    _ = try s.get(portishead);
    const admin = try s.db.pool();
    defer admin.deinit();
    const conn = try admin.acquire();
    defer admin.release(conn);
    try conn.begin();
    _ = try conn.exec("lock table responses", .{});
    const start: std.Io.Timestamp = .now(io, .awake);
    try expectEqual(503, (try s.get(portishead)).status);
    if (start.untilNow(io, .awake).toMilliseconds() > 3000) return error.HeldUp;
    try conn.rollback();
    try expectEqual(200, (try s.get(portishead)).status);
}

test "expired entries are refreshed with the smallest queue too" {
    var s: Setup = try .init(&.{.{ .match = "/ws/2/" }}, .{ .queue_size = 1 });
    defer s.deinit();
    _ = try s.get(portishead);
    try s.app.age(31 * 86400);
    _ = try s.get(portishead);
    try s.waitForCalls(2);
}
