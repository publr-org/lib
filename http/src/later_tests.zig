//! Work on a thread of its own while its request waits (`later.zig`, `Context.after`).

const std = @import("std");
const server_module = @import("server.zig");
const router_module = @import("http/router.zig");
const response_module = @import("http/response.zig");
const later = @import("later.zig");
const engine_module = @import("engine.zig");
const harness = @import("testing.zig");

const TestApp = server_module.Server(.{});
const Request = router_module.Request;
const Response = response_module.Response;

/// What the slow route hands to its thread: a wait, then an answer of its own.
const Job = struct {
    work: later.Work = .{
        .run = &run,
        .release = &release,
    },
    pause_ms: u32,
    answer: [16]u8 = undefined,
    answer_len: u32 = 0,
    released: *std.atomic.Value(u32),
    ran: *std.atomic.Value(u32),

    fn of(work: *later.Work) *Job {
        return @fieldParentPtr("work", work);
    }

    fn run(work: *later.Work) void {
        const job = of(work);

        std.debug.assert(job.pause_ms > 0);

        harness.sleep_ms(job.pause_ms);
        _ = job.ran.fetchAdd(1, .acq_rel);

        const written = std.fmt.bufPrint(&job.answer, "made {d}", .{job.pause_ms}) catch
            unreachable;

        job.answer_len = @intCast(written.len);
    }

    fn release(work: *later.Work) void {
        const job = of(work);

        _ = job.released.fetchAdd(1, .acq_rel);
        std.testing.allocator.destroy(job);
    }
};

const State = struct {
    released: std.atomic.Value(u32) = .init(0),
    ran: std.atomic.Value(u32) = .init(0),
    inline_runs: u32 = 0,
};

const routes = struct {
    fn slow(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        const state: *State = @ptrCast(@alignCast(ctx.user_data.?));

        if (ctx.worked()) |work| {
            const job = Job.of(work);

            return res.text(.ok, job.answer[0..job.answer_len]);
        }

        const job = try std.testing.allocator.create(Job);

        job.* = .{
            .pause_ms = 300,
            .released = &state.released,
            .ran = &state.ran,
        };
        // `/same` asked twice is made once.
        if (std.mem.eql(u8, req.path(), "/same")) {
            job.work.key = "same";
        }

        if (try ctx.after(&job.work)) {
            return;
        }

        state.inline_runs += 1;
        job.work.run(&job.work);
        try res.text(.ok, try ctx.arena.dupe(u8, job.answer[0..job.answer_len]));
        job.work.release(&job.work);
    }

    /// Not ready the first time: asked again in 200 ms, without a thread.
    fn again(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        _ = req;
        const state: *State = @ptrCast(@alignCast(ctx.user_data.?));

        if (ctx.worked() != null) {
            return res.text(.ok, "ready");
        }

        const job = try std.testing.allocator.create(Job);

        job.* = .{
            .pause_ms = 1,
            .released = &state.released,
            .ran = &state.ran,
        };

        if (!try ctx.again_in(&job.work, 200)) {
            job.work.release(&job.work);
            return res.text(.ok, "offline");
        }
    }

    fn small(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        _ = req;
        _ = ctx;
        try res.text(.ok, "small");
    }
};

/// A client that sends one request and reads the answer, and when it came.
const Timed = struct {
    client: harness.Client,
    done: std.atomic.Value(bool) = .init(false),
    took_ms: i64 = 0,

    fn run(timed: *Timed) void {
        const start = engine_module.now_ms();

        timed.client.run();
        timed.took_ms = engine_module.now_ms() - start;
        timed.done.store(true, .release);
    }

    fn body(timed: *const Timed) []const u8 {
        const received = timed.client.response[0..timed.client.response_len];
        const at = std.mem.indexOf(u8, received, "\r\n\r\n") orelse return "";

        return received[at + 4 ..];
    }
};

fn test_app(state: *State) !TestApp {
    var app = try TestApp.init(std.testing.allocator, harness.options(8));

    app.user_data = state;
    app.router().get("/slow", &routes.slow);
    app.router().get("/same", &routes.slow);
    app.router().get("/again", &routes.again);
    app.router().get("/small", &routes.small);

    return app;
}

fn serve_until_done(app: *TestApp, clients: []const *Timed) !void {
    std.debug.assert(clients.len > 0);

    var ticks: u32 = 0;

    while (ticks < 2000) : (ticks += 1) {
        var all = true;
        for (clients) |client| all = all and client.done.load(.acquire);
        if (all) return;
        try app.engine.tick(5);
    }

    return error.Timeout;
}

test "work on a thread keeps no one waiting, and its request is answered once it is done" {
    var state: State = .{};
    var app = try test_app(&state);
    defer app.deinit();

    const port = try app.bound_port();
    var slow: Timed = .{
        .client = .{
            .port = port,
            .request = "GET /slow HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        },
    };
    var small: Timed = .{
        .client = .{
            .port = port,
            .request = "GET /small HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        },
    };

    const slow_thread = try std.Thread.spawn(.{}, Timed.run, .{&slow});
    // The slow request is in before the small one asks.
    for (0..20) |_| try app.engine.tick(5);
    const small_thread = try std.Thread.spawn(.{}, Timed.run, .{&small});

    try serve_until_done(&app, &.{ &slow, &small });
    slow_thread.join();
    small_thread.join();

    try std.testing.expect(!slow.client.failed and !small.client.failed);
    try std.testing.expectEqualStrings("made 300", slow.body());
    try std.testing.expectEqualStrings("small", small.body());
    try std.testing.expect(small.took_ms < 150);
    try std.testing.expect(slow.took_ms >= 300);
    try std.testing.expectEqual(@as(u32, 1), state.released.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), state.inline_runs);
    try std.testing.expectEqual(@as(u64, 2), app.engine.counters.requests_total);
    try std.testing.expectEqual(@as(u32, 0), app.engine.works.len);
}

test "a connection gone while its work runs: the work is released once done" {
    var state: State = .{};
    var app = try test_app(&state);
    defer app.deinit();

    const port = try app.bound_port();
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const stream = try address.connect(std.testing.io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(std.testing.io, &write_buffer);

    try writer.interface.writeAll("GET /slow HTTP/1.1\r\nHost: h\r\n\r\n");
    try writer.interface.flush();

    for (0..20) |_| try app.engine.tick(5);
    try std.testing.expectEqual(@as(u32, 1), app.engine.works.len);
    stream.close(std.testing.io);

    var ticks: u32 = 0;

    while (state.released.load(.acquire) == 0 and ticks < 400) : (ticks += 1) {
        try app.engine.tick(5);
    }

    try std.testing.expectEqual(@as(u32, 1), state.released.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), app.engine.works.len);
}

test "an offline app has nothing to wait on: the handler does the work at once" {
    var state: State = .{};
    var app = TestApp.offline(harness.options(1));

    app.user_data = &state;
    app.router().get("/slow", &routes.slow);

    const parsed = try @import("http/request.zig").parse("GET /slow HTTP/1.1\r\nHost: h\r\n\r\n");
    var req: Request = .{
        .inner = &parsed.complete,
        .body = "",
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const response = app.handle(arena_state.allocator(), &req);

    try std.testing.expectEqual(@as(u32, 1), state.inline_runs);
    try std.testing.expectEqualStrings("made 300", response.body);
    try std.testing.expectEqual(@as(u32, 1), state.released.load(.acquire));
}

test "two requests for the same work wait for one: it runs once, and both are answered" {
    var state: State = .{};
    var app = try test_app(&state);
    defer app.deinit();

    const port = try app.bound_port();
    var first: Timed = .{
        .client = .{
            .port = port,
            .request = "GET /same HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        },
    };
    var second: Timed = .{
        .client = .{
            .port = port,
            .request = "GET /same HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        },
    };

    const first_thread = try std.Thread.spawn(.{}, Timed.run, .{&first});
    for (0..10) |_| try app.engine.tick(5);
    const second_thread = try std.Thread.spawn(.{}, Timed.run, .{&second});

    try serve_until_done(&app, &.{ &first, &second });
    first_thread.join();
    second_thread.join();

    try std.testing.expectEqualStrings("made 300", first.body());
    try std.testing.expectEqualStrings("made 300", second.body());
    try std.testing.expectEqual(@as(u32, 1), state.ran.load(.acquire));
    // The second request's own work, released at once, and the one both waited for.
    try std.testing.expectEqual(@as(u32, 2), state.released.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), app.engine.works.len);
}

test "a request asked again in a while waits without a thread, and no one else waits" {
    var state: State = .{};
    var app = try test_app(&state);
    defer app.deinit();

    const port = try app.bound_port();
    var again: Timed = .{
        .client = .{
            .port = port,
            .request = "GET /again HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        },
    };
    var small: Timed = .{
        .client = .{
            .port = port,
            .request = "GET /small HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        },
    };

    const again_thread = try std.Thread.spawn(.{}, Timed.run, .{&again});
    for (0..10) |_| try app.engine.tick(5);
    const small_thread = try std.Thread.spawn(.{}, Timed.run, .{&small});

    try serve_until_done(&app, &.{ &again, &small });
    again_thread.join();
    small_thread.join();

    try std.testing.expectEqualStrings("ready", again.body());
    try std.testing.expectEqualStrings("small", small.body());
    try std.testing.expect(again.took_ms >= 200);
    try std.testing.expect(small.took_ms < 100);
    try std.testing.expectEqual(@as(u32, 0), state.ran.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), state.released.load(.acquire));
}
