//! The stored answers.
const std = @import("std");
const pg = @import("pg");
const Allocator = std.mem.Allocator;

pub const Entry = struct { status: u16, body: []const u8, age_s: i64 };

/// A client gives up after 10 s, so neither a busy nor a stuck database may use that up.
pub fn open(io: std.Io, allocator: Allocator, url: []const u8) !*pg.Pool {
    var parameters: std.StringHashMap([]const u8) = .init(allocator);
    defer parameters.deinit();
    try parameters.put("statement_timeout", "1000");
    return pg.Pool.initUri(io, allocator, try std.Uri.parse(url), .{
        .size = 16,
        .timeout = 1000,
        .connect_on_init_count = 0,
        .auth = .{ .startup_parameters = parameters },
    });
}

pub fn createTable(pool: *pg.Pool) !void {
    const conn = try pool.acquire();
    defer pool.release(conn);
    // Two services starting at once would both try to create it.
    _ = try conn.exec("select pg_advisory_lock(58830)", .{});
    defer _ = conn.exec("select pg_advisory_unlock(58830)", .{}) catch |err| std.log.warn("unlock failed: {t}", .{err});
    // The hash is the key because an index cannot hold every search.
    _ = try conn.exec(
        \\create table if not exists responses (
        \\  target_hash bytea primary key, target text not null, status smallint not null,
        \\  body bytea not null, fetched_at timestamptz not null default now())
    , .{});
}

pub fn get(pool: *pg.Pool, arena: Allocator, target: []const u8) !?Entry {
    const conn = try pool.acquire();
    defer pool.release(conn);
    const key = hash(target);
    var row = try conn.row(
        \\select status, body, extract(epoch from now() - fetched_at)::bigint
        \\from responses where target_hash = $1
    , .{&key}) orelse return null;
    const entry: Entry = entry: {
        errdefer row.deinit() catch {};
        break :entry .{
            .status = @intCast(try row.get(i16, 0)),
            .body = try arena.dupe(u8, try row.get([]const u8, 1)),
            .age_s = try row.get(i64, 2),
        };
    };
    try row.deinit();
    return entry;
}

pub fn put(pool: *pg.Pool, target: []const u8, status: u16, body: []const u8) !void {
    const key = hash(target);
    _ = try pool.exec(
        \\insert into responses (target_hash, target, status, body) values ($1, $2, $3, $4)
        \\on conflict (target_hash) do update
        \\set status = excluded.status, body = excluded.body, fetched_at = excluded.fetched_at
    , .{ &key, target, @as(i16, @intCast(status)), body });
}

fn hash(target: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(target, &out, .{});
    return out;
}
