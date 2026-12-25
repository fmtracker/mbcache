//! Shared fixtures: a fresh database per test on the server named by TEST_DATABASE_URL.
const std = @import("std");
const pg = @import("pg");
const mbcache = @import("mbcache");

const io = std.testing.io;
const Allocator = std.mem.Allocator;

pub const TestDb = struct {
    allocator: Allocator,
    name: []const u8,
    url: []const u8,

    pub fn create(allocator: Allocator) !TestDb {
        const admin = std.testing.environ.getPosix("TEST_DATABASE_URL") orelse {
            std.debug.print("TEST_DATABASE_URL is not set; run through scripts/with-postgres.sh\n", .{});
            return error.MissingTestDatabaseUrl;
        };
        var random: [8]u8 = undefined;
        io.random(&random);
        const name = try std.fmt.allocPrint(allocator, "mbcache_t_{x}", .{&random});
        errdefer allocator.free(name);
        const slash = std.mem.findScalarLast(u8, admin, '/') orelse return error.InvalidTestDatabaseUrl;
        const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ admin[0..slash], name });
        errdefer allocator.free(url);
        try adminExec(allocator, "create database {s}", name);
        return .{ .allocator = allocator, .name = name, .url = url };
    }

    pub fn destroy(db: *TestDb) void {
        adminExec(db.allocator, "drop database if exists {s} with (force)", db.name) catch |err| std.debug.print("could not drop {s}: {t}\n", .{ db.name, err });
        db.allocator.free(db.url);
        db.allocator.free(db.name);
    }

    pub fn pool(db: *const TestDb) !*pg.Pool {
        return mbcache.store.open(io, db.allocator, db.url);
    }

    fn adminExec(allocator: Allocator, comptime format: []const u8, name: []const u8) !void {
        const admin = std.testing.environ.getPosix("TEST_DATABASE_URL").?;
        const conns = try pg.Pool.initUri(io, allocator, try std.Uri.parse(admin), .{ .size = 1, .connect_on_init_count = 0 });
        defer conns.deinit();
        // Database names cannot be parameters; this one is generated above.
        const sql = try std.fmt.allocPrint(allocator, format, .{name});
        defer allocator.free(sql);
        _ = try conns.exec(sql, .{});
    }
};

pub const Response = struct {
    status: u16,
    /// The raw response head.
    head: []const u8,
    body: []const u8,

    pub fn header(response: Response, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, response.head, "\r\n");
        _ = lines.next(); // status line
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }
};

/// A real server on a free localhost port.
pub const TestApp = struct {
    allocator: Allocator,
    pool: *pg.Pool,
    app: mbcache.app.App,
    server: mbcache.app.Server,
    thread: std.Thread,
    port: u16,

    /// Fields of `Config` a test may change. Calls follow each other fast unless a test asks for the real pace.
    pub const Options = struct {
        min_interval: std.Io.Duration = .fromMilliseconds(1),
        max_wait: std.Io.Duration = .fromSeconds(8),
        call_timeout: std.Io.Duration = .fromSeconds(30),
        queue_size: u32 = 100,
    };

    pub fn start(db: *const TestDb, upstream_url: []const u8, options: Options) !*TestApp {
        const allocator = db.allocator;
        const self = try allocator.create(TestApp);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.pool = try db.pool();
        errdefer self.pool.deinit();
        try mbcache.store.createTable(self.pool);

        var config: mbcache.Config = .{
            .database_url = db.url,
            .contact = "tests@example.org",
            .listen = .{ .ip4 = .loopback(0) },
            .upstream_url = upstream_url,
        };
        inline for (@typeInfo(Options).@"struct".field_names) |name| @field(config, name) = @field(options, name);
        try self.app.start(io, allocator, self.pool, config);
        errdefer self.app.stop();
        self.server = try mbcache.app.initServer(&self.app);
        errdefer self.server.deinit();
        self.thread = try self.server.listenInNewThread();

        var address: std.os.linux.sockaddr.in = undefined;
        var length: std.os.linux.socklen_t = @sizeOf(std.os.linux.sockaddr.in);
        if (std.os.linux.getsockname(self.server._listener.?, @ptrCast(&address), &length) != 0) return error.ServerNotListening;
        self.port = std.mem.bigToNative(u16, address.port);
        return self;
    }

    pub fn stop(self: *TestApp) void {
        self.server.stop();
        self.thread.join();
        self.server.deinit();
        self.app.stop();
        self.pool.deinit();
        self.allocator.destroy(self);
    }

    pub fn get(self: *TestApp, arena: Allocator, path: []const u8) !Response {
        return self.request(arena, .GET, path);
    }

    pub fn request(self: *TestApp, arena: Allocator, method: std.http.Method, path: []const u8) !Response {
        var client: std.http.Client = .{ .io = io, .allocator = self.allocator };
        defer client.deinit();
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ self.port, path });
        var outgoing = try client.request(method, try std.Uri.parse(url), .{
            .redirect_behavior = .unhandled,
            .headers = .{ .accept_encoding = .omit },
            .keep_alive = false,
        });
        defer outgoing.deinit();
        if (method.requestHasBody()) try outgoing.sendBodyComplete(&.{}) else try outgoing.sendBodiless();
        var incoming = try outgoing.receiveHead(&.{});
        const head = try arena.dupe(u8, incoming.head.bytes);
        const status: u16 = @backingInt(incoming.head.status);
        if (method == .HEAD) return .{ .status = status, .head = head, .body = "" };
        return .{ .status = status, .head = head, .body = try incoming.reader(&.{}).allocRemaining(arena, .unlimited) };
    }

    /// Makes every stored answer this much older.
    pub fn age(self: *TestApp, seconds: i32) !void {
        _ = try self.pool.exec("update responses set fetched_at = fetched_at - make_interval(secs => $1)", .{@as(f64, @floatFromInt(seconds))});
    }

    pub fn stored(self: *TestApp) !i64 {
        var row = (try self.pool.row("select count(*) from responses", .{})).?;
        const value = try row.get(i64, 0);
        try row.deinit();
        return value;
    }
};
