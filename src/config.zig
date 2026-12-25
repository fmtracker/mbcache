const std = @import("std");
const Environ = std.process.Environ;

const day = std.time.s_per_day;

pub const Config = struct {
    database_url: []const u8,
    /// An email address or URL for the User-Agent, which MusicBrainz asks for.
    contact: []const u8,
    listen: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 5883 } },
    upstream_url: []const u8 = "https://musicbrainz.org",
    /// How long an answer counts as fresh, in seconds.
    entry_ttl: i64 = 30 * day,
    search_ttl: i64 = 7 * day,
    not_found_ttl: i64 = 1 * day,
    /// How many fetches may wait for their turn.
    queue_size: u32 = 100,

    // Not in the environment: MusicBrainz and the first client set these.
    /// From the end of one outgoing call to the start of the next.
    min_interval: std.Io.Duration = .fromSeconds(1),
    /// How long a client waits for an answer that is not stored.
    max_wait: std.Io.Duration = .fromSeconds(8),
    /// How long one outgoing call may take.
    call_timeout: std.Io.Duration = .fromSeconds(30),

    pub const Error = error{ MissingDatabaseUrl, MissingContact, InvalidValue };

    /// The returned slices borrow from `map`. An empty variable counts as unset.
    pub fn fromEnv(map: *const Environ.Map) Error!Config {
        var config: Config = .{
            .database_url = get(map, "MBCACHE_DATABASE_URL") orelse return error.MissingDatabaseUrl,
            .contact = get(map, "MBCACHE_CONTACT") orelse return error.MissingContact,
        };
        // It becomes part of a header.
        for (config.contact) |c| if (!std.ascii.isPrint(c)) return error.InvalidValue;
        if (get(map, "MBCACHE_LISTEN")) |v| config.listen = std.Io.net.IpAddress.parseLiteral(v) catch return error.InvalidValue;
        if (get(map, "MBCACHE_UPSTREAM_URL")) |v| {
            config.upstream_url = std.mem.trimEnd(u8, v, "/");
            const uri = std.Uri.parse(config.upstream_url) catch return error.InvalidValue;
            if (uri.host == null) return error.InvalidValue;
        }
        if (get(map, "MBCACHE_ENTRY_DAYS")) |v| config.entry_ttl = try days(v);
        if (get(map, "MBCACHE_SEARCH_DAYS")) |v| config.search_ttl = try days(v);
        if (get(map, "MBCACHE_NOT_FOUND_DAYS")) |v| config.not_found_ttl = try days(v);
        if (get(map, "MBCACHE_QUEUE_SIZE")) |v| {
            config.queue_size = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
            if (config.queue_size == 0) return error.InvalidValue;
        }
        return config;
    }

    fn days(value: []const u8) Error!i64 {
        return @as(i64, std.fmt.parseInt(u16, value, 10) catch return error.InvalidValue) * day;
    }

    fn get(map: *const Environ.Map, key: []const u8) ?[]const u8 {
        const value = map.get(key) orelse return null;
        return if (value.len == 0) null else value;
    }
};

test "the database and a contact are required and the rest has defaults" {
    var map = Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try map.put("DATABASE_URL", "postgresql://other@127.0.0.1/other");
    try std.testing.expectError(error.MissingDatabaseUrl, Config.fromEnv(&map));
    try map.put("MBCACHE_DATABASE_URL", "postgresql://mbcache@127.0.0.1/mbcache");
    try std.testing.expectError(error.MissingContact, Config.fromEnv(&map));
    try map.put("MBCACHE_CONTACT", "me@example.org");

    const config = try Config.fromEnv(&map);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, config.listen.ip4.bytes);
    try std.testing.expectEqualStrings("https://musicbrainz.org", config.upstream_url);
    try std.testing.expectEqual(2_592_000, config.entry_ttl);
    try std.testing.expectEqual(604_800, config.search_ttl);
    try std.testing.expectEqual(86_400, config.not_found_ttl);
    try std.testing.expectEqual(1000, config.min_interval.toMilliseconds());
    try std.testing.expectEqual(8000, config.max_wait.toMilliseconds());
}

test "variables override the defaults and bad values are rejected" {
    var map = Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try map.put("MBCACHE_DATABASE_URL", "postgresql://x");
    try map.put("MBCACHE_CONTACT", "me@example.org");
    try map.put("MBCACHE_UPSTREAM_URL", "http://127.0.0.1:9/");
    try map.put("MBCACHE_SEARCH_DAYS", "2");
    const config = try Config.fromEnv(&map);
    try std.testing.expectEqualStrings("http://127.0.0.1:9", config.upstream_url);
    try std.testing.expectEqual(172_800, config.search_ttl);

    const bad = [_][2][]const u8{ .{ "MBCACHE_LISTEN", "localhost" }, .{ "MBCACHE_CONTACT", "a\r\nb" }, .{ "MBCACHE_ENTRY_DAYS", "-1" }, .{ "MBCACHE_QUEUE_SIZE", "0" }, .{ "MBCACHE_UPSTREAM_URL", "musicbrainz" } };
    for (bad) |pair| {
        var copy = try map.clone(std.testing.allocator);
        defer copy.deinit();
        try copy.put(pair[0], pair[1]);
        try std.testing.expectError(error.InvalidValue, Config.fromEnv(&copy));
    }
}
