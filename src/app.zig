//! The HTTP side: stored answers at once, everything else through the fetcher.
const std = @import("std");
const httpz = @import("httpz");
const pg = @import("pg");
const Config = @import("config.zig").Config;
const fetcher = @import("fetcher.zig");
const request = @import("request.zig");
const store = @import("store.zig");

const log = std.log.scoped(.app);

/// Each takes about 260 KB from the start.
const threads = 40;
/// The other threads keep serving stored answers.
const max_clients = 32;

pub const Server = httpz.Server(*App);

pub const App = struct {
    io: std.Io,
    pool: *pg.Pool,
    config: Config,
    fetcher: fetcher.Fetcher,

    pub fn start(app: *App, io: std.Io, allocator: std.mem.Allocator, pool: *pg.Pool, config: Config) !void {
        app.io = io;
        app.pool = pool;
        app.config = config;
        try app.fetcher.start(io, allocator, pool, config);
    }

    /// The server must have stopped.
    pub fn stop(app: *App) void {
        app.fetcher.stop();
    }

    pub fn handle(app: *App, req: *httpz.Request, res: *httpz.Response) void {
        app.answer(req, res) catch |err| {
            log.warn("could not answer: {t}", .{err});
            app.unavailable(res, "temporarily unavailable");
        };
    }

    fn answer(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
        const deadline: std.Io.Clock.Timestamp = .fromNow(app.io, .{ .raw = app.config.max_wait, .clock = .awake });
        if (req.method != .GET) {
            res.header("Allow", "GET");
            return send(res, 405, "{\"error\":\"only GET is supported\"}");
        }
        // Not 404, which would say that MusicBrainz does not have it.
        const wanted = request.parse(res.arena, req.url.path, req.url.query, req.header("accept")) catch |err| return switch (err) {
            error.OutOfMemory => err,
            error.UnknownRoute => send(res, 400, "{\"error\":\"this cache does not serve that route\"}"),
            error.InvalidQuery => send(res, 400, "{\"error\":\"malformed percent escape\"}"),
            error.NotJson => send(res, 400, "{\"error\":\"only fmt=json is supported\"}"),
            error.NeedsLogin => send(res, 400, "{\"error\":\"data of one user is not supported\"}"),
        };
        const counts = &app.fetcher.counts;
        if (try store.get(app.pool, res.arena, wanted.target)) |entry| {
            if (fetcher.isFresh(app.config, wanted, entry)) {
                _ = counts.hits.fetchAdd(1, .monotonic);
            } else {
                _ = counts.stale.fetchAdd(1, .monotonic);
                app.fetcher.refresh(wanted) catch |err| log.warn("could not queue a refresh: {t}", .{err});
            }
            return send(res, entry.status, entry.body);
        }
        _ = counts.misses.fetchAdd(1, .monotonic);
        switch (try app.fetcher.fetch(res.arena, wanted, deadline, max_clients)) {
            .answer => |found| send(res, found.status, found.body),
            .failed => app.unavailable(res, "MusicBrainz is not available"),
            .pending => app.unavailable(res, "still asking MusicBrainz, try again"),
            .full => app.unavailable(res, "too many requests are waiting"),
        }
    }

    fn unavailable(app: *App, res: *httpz.Response, comptime message: []const u8) void {
        send(res, 503, "{\"error\":\"" ++ message ++ "\"}");
        // About when a fetch that starts to wait now is done.
        res.header("Retry-After", std.fmt.allocPrint(res.arena, "{d}", .{app.fetcher.waiting() + 2}) catch "2");
    }

    fn send(res: *httpz.Response, status: u16, body: []const u8) void {
        res.status = status;
        res.header("Content-Type", "application/json; charset=utf-8");
        res.body = body;
    }
};

pub fn initServer(app: *App) !Server {
    return .init(app.io, app.fetcher.allocator, .{
        .address = .{ .ip = app.config.listen },
        // Room for a long search in the request line.
        .request = .{ .max_body_size = 1024, .buffer_size = 16 * 1024 },
        .thread_pool = .{ .count = threads },
        .timeout = .{ .request = 10, .keepalive = 60 },
    }, app);
}
