//! The one queue of calls to MusicBrainz, and the thread that works through it.
const std = @import("std");
const build_options = @import("build_options");
const pg = @import("pg");
const Config = @import("config.zig").Config;
const Wanted = @import("request.zig").Wanted;
const store = @import("store.zig");
const upstream = @import("upstream.zig");

const log = std.log.scoped(.fetcher);
const Allocator = std.mem.Allocator;

const max_redirects = 3;
/// Calls for one answer while MusicBrainz is busy, which it often is for everyone at once.
const max_tries = 5;

/// What happened since the last line in the log.
pub const Counts = struct {
    hits: std.atomic.Value(u64) = .init(0),
    stale: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),
};

pub const Answer = struct { status: u16, body: []const u8 };

const Job = struct {
    /// Owns the job, its target and its answer.
    arena: std.heap.ArenaAllocator,
    wanted: Wanted,
    /// The fetcher and every waiting client. Guarded by the mutex of the fetcher.
    users: usize = 1,
    done: std.Io.Event = .unset,
    /// Null after a failure. Written before `done` is set.
    answer: ?Answer = null,
};

pub const Fetcher = struct {
    io: std.Io,
    allocator: Allocator,
    pool: *pg.Pool,
    config: Config,
    user_agent: []const u8,
    http: std.http.Client,
    thread: std.Thread,
    counts: Counts = .{},

    /// Guards everything up to `stopping`.
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// Every job that waits or runs, by target.
    jobs: std.StringHashMapUnmanaged(*Job) = .empty,
    misses: std.ArrayList(*Job) = .empty,
    refreshes: std.ArrayList(*Job) = .empty,
    clients: usize = 0,
    stopping: bool = false,

    // Used by the thread only.
    /// The session holding the lock that makes this the only service calling MusicBrainz.
    session: ?*pg.Conn = null,
    last_call: std.Io.Timestamp,
    reported: std.Io.Timestamp,
    failures: u64 = 0,
    last_failure: ?anyerror = null,

    pub fn start(f: *Fetcher, io: std.Io, allocator: Allocator, pool: *pg.Pool, config: Config) !void {
        const now: std.Io.Timestamp = .now(io, .awake);
        const user_agent = try std.fmt.allocPrint(allocator, "mbcache/{s} ( {s} )", .{ build_options.version, config.contact });
        errdefer allocator.free(user_agent);
        f.* = .{
            .io = io,
            .allocator = allocator,
            .pool = pool,
            .config = config,
            .user_agent = user_agent,
            .http = .{ .io = io, .allocator = allocator },
            .thread = undefined,
            .last_call = now,
            .reported = now,
        };
        f.thread = try .spawn(.{}, run, .{f});
    }

    /// Finishes the current call and gives up on the rest. No client may be waiting any more.
    pub fn stop(f: *Fetcher) void {
        f.mutex.lockUncancelable(f.io);
        f.stopping = true;
        f.mutex.unlock(f.io);
        f.changed.broadcast(f.io);
        f.thread.join();
        for ([_]*std.ArrayList(*Job){ &f.misses, &f.refreshes }) |list| {
            for (list.items) |job| f.finish(job);
            list.deinit(f.allocator);
        }
        f.jobs.deinit(f.allocator);
        if (f.session) |conn| {
            _ = conn.exec("select pg_advisory_unlock(58831)", .{}) catch |err| log.warn("unlock failed: {t}", .{err});
            f.pool.release(conn);
        }
        f.http.deinit();
        f.allocator.free(f.user_agent);
    }

    pub const Reply = union(enum) {
        /// The body lives in the arena given to `fetch`.
        answer: Answer,
        failed,
        /// Not there in time; the fetch goes on.
        pending,
        full,
    };

    /// Waits until `deadline` for MusicBrainz to answer. Clients with the same target share one call.
    pub fn fetch(f: *Fetcher, arena: Allocator, wanted: Wanted, deadline: std.Io.Clock.Timestamp, max_clients: usize) !Reply {
        const job = job: {
            try f.mutex.lock(f.io);
            defer f.mutex.unlock(f.io);
            const job = try f.join(wanted, &f.misses, f.config.queue_size) orelse return .full;
            // Its thread is needed for answers that are stored.
            if (f.clients >= max_clients) return .pending;
            f.clients += 1;
            job.users += 1;
            break :job job;
        };
        defer {
            f.mutex.lockUncancelable(f.io);
            f.clients -= 1;
            f.drop(job);
            f.mutex.unlock(f.io);
        }
        job.done.waitTimeout(f.io, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Timeout => return .pending,
            error.Canceled => return error.Canceled,
        };
        const answer = job.answer orelse return .failed;
        return .{ .answer = .{ .status = answer.status, .body = try arena.dupe(u8, answer.body) } };
    }

    /// Asks again for an expired answer, unless the queue is busy.
    pub fn refresh(f: *Fetcher, wanted: Wanted) !void {
        try f.mutex.lock(f.io);
        defer f.mutex.unlock(f.io);
        // Half the queue stays free for answers that nobody has yet.
        _ = try f.join(wanted, &f.refreshes, @max(1, f.config.queue_size / 2));
    }

    /// How many fetches wait for their turn.
    pub fn waiting(f: *Fetcher) usize {
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        return f.misses.items.len + f.refreshes.items.len;
    }

    /// The job for `wanted`, added to `list` when there is none. Null when `limit` jobs wait already.
    fn join(f: *Fetcher, wanted: Wanted, list: *std.ArrayList(*Job), limit: usize) !?*Job {
        if (f.jobs.get(wanted.target)) |job| return job;
        if (f.misses.items.len + f.refreshes.items.len >= limit) return null;
        try list.ensureUnusedCapacity(f.allocator, 1);
        try f.jobs.ensureUnusedCapacity(f.allocator, 1);
        var arena: std.heap.ArenaAllocator = .init(f.allocator);
        errdefer arena.deinit();
        const job = try arena.allocator().create(Job);
        const target = try arena.allocator().dupe(u8, wanted.target);
        job.* = .{ .arena = arena, .wanted = .{ .target = target, .kind = wanted.kind } };
        f.jobs.putAssumeCapacityNoClobber(target, job);
        list.appendAssumeCapacity(job);
        f.changed.signal(f.io);
        return job;
    }

    /// Needs the mutex.
    fn drop(f: *Fetcher, job: *Job) void {
        _ = f;
        job.users -= 1;
        if (job.users > 0) return;
        // The job is inside its own arena.
        const arena = job.arena;
        arena.deinit();
    }

    fn finish(f: *Fetcher, job: *Job) void {
        job.done.set(f.io);
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        _ = f.jobs.remove(job.wanted.target);
        f.drop(job);
    }

    fn run(f: *Fetcher) void {
        while (f.next()) |job| {
            if (f.answerFor(job)) |answer| {
                job.answer = answer;
            } else |err| {
                f.failures += 1;
                f.last_failure = err;
            }
            f.finish(job);
        }
    }

    /// Blocks until there is a job. Null once stopping.
    fn next(f: *Fetcher) ?*Job {
        const io = f.io;
        while (true) {
            f.report();
            f.mutex.lockUncancelable(io);
            defer f.mutex.unlock(io);
            if (f.stopping) return null;
            if (f.misses.items.len > 0) return f.misses.orderedRemove(0);
            if (f.refreshes.items.len > 0) return f.refreshes.orderedRemove(0);
            // Wakes up by itself for the report.
            f.changed.waitTimeout(io, &f.mutex, .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } }) catch {};
        }
    }

    fn answerFor(f: *Fetcher, job: *Job) !Answer {
        const arena = job.arena.allocator();
        // Another fetch may have stored it after the client looked.
        if (try store.get(f.pool, arena, job.wanted.target)) |entry| {
            if (isFresh(f.config, job.wanted, entry)) return .{ .status = entry.status, .body = entry.body };
        }
        var target = job.wanted.target;
        var redirects: usize = 0;
        var refusals: usize = 0;
        while (true) {
            try f.waitForTurn();
            // Counted from its end, because only then has MusicBrainz surely received it.
            defer f.last_call = .now(f.io, .awake);
            // The client reads the clock only once, and would refuse every certificate issued after that.
            if (f.http.now != null) f.http.now = .now(f.io, .real);
            const reply = upstream.get(&f.http, arena, target, .{
                .base = f.config.upstream_url,
                .user_agent = f.user_agent,
                .timeout = f.config.call_timeout,
            }) catch |err| {
                refusals += 1;
                if (err == error.Busy and refusals < max_tries) continue;
                return err;
            };
            const answer: Answer = switch (reply) {
                .moved => |other| {
                    redirects += 1;
                    if (redirects > max_redirects) return error.TooManyRedirects;
                    target = other;
                    continue;
                },
                // Not stored: it says nothing about MusicBrainz's data.
                .refused => |body| return .{ .status = 400, .body = body },
                .found => |body| .{ .status = 200, .body = body },
                .not_found => |body| .{ .status = 404, .body = body },
            };
            // The clients get the answer even when it cannot be stored.
            store.put(f.pool, job.wanted.target, answer.status, answer.body) catch |err| log.warn("could not store an answer: {t}", .{err});
            return answer;
        }
    }

    fn waitForTurn(f: *Fetcher) !void {
        while (true) {
            const left = f.config.min_interval.nanoseconds - f.last_call.untilNow(f.io, .awake).nanoseconds;
            if (left > 0) try f.io.sleep(.fromNanoseconds(left), .awake);
            if (try f.keepLock()) return;
            // Whoever had the lock before may have called a moment ago.
            f.last_call = .now(f.io, .awake);
        }
    }

    /// True when this service still had the lock, false when it has only just taken it.
    fn keepLock(f: *Fetcher) !bool {
        if (f.session) |conn| {
            if (conn.exec("select 1", .{})) |_| return true else |_| {
                f.session = null;
                f.pool.release(conn);
            }
        }
        const conn = try f.pool.acquire();
        errdefer f.pool.release(conn);
        var row = (try conn.row("select pg_try_advisory_lock(58831)", .{})).?;
        const locked = try row.get(bool, 0);
        try row.deinit();
        if (!locked) return error.AnotherServiceIsCalling;
        f.session = conn;
        return false;
    }

    /// One line a minute, when there is something to say. It never names what was asked.
    fn report(f: *Fetcher) void {
        if (f.reported.untilNow(f.io, .awake).toMilliseconds() < 60_000) return;
        f.reported = .now(f.io, .awake);
        const hits = f.counts.hits.swap(0, .monotonic);
        const stale = f.counts.stale.swap(0, .monotonic);
        const misses = f.counts.misses.swap(0, .monotonic);
        if (hits + stale + misses + f.failures == 0) return;
        log.info("hits {d}, expired {d}, misses {d}, fetches without an answer {d}, queue {d}", .{ hits, stale, misses, f.failures, f.waiting() });
        if (f.last_failure) |err| log.warn("the last fetch without an answer: {t}", .{err});
        f.failures = 0;
        f.last_failure = null;
    }
};

pub fn isFresh(config: Config, wanted: Wanted, entry: store.Entry) bool {
    const ttl = if (entry.status == 404) config.not_found_ttl else switch (wanted.kind) {
        .entry => config.entry_ttl,
        .search => config.search_ttl,
    };
    return entry.age_s < ttl;
}
