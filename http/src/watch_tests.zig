//! Work the loop drives (`watch.zig`, `Context.watch`): a process's output read as it comes
//! while everyone else is answered, the request routed again with the work once it ends.
const std = @import("std");
const builtin = @import("builtin");
const server_module = @import("server.zig");
const router_module = @import("http/router.zig");
const response_module = @import("http/response.zig");
const later = @import("later.zig");
const watch = @import("watch.zig");
const harness = @import("testing.zig");
const files = @import("file_body_tests.zig");

const TestApp = server_module.Server(.{});
const Request = router_module.Request;
const Response = response_module.Response;

const output_len: u32 = 20 << 20;

/// A shell writing `output_len` bytes of `abc…`, then a line to its errors, exiting 3.
const script = "yes abcdefghijklmno | head -c 20971520; echo oops >&2; exit 3";

const Run = struct {
    work: later.Work = .{
        .run = &never,
        .release = &release,
        .ready = &ready,
    },
    child: std.process.Child,
    out_len: u64 = 0,
    out_right: bool = true,
    err: [64]u8 = undefined,
    err_len: u32 = 0,
    code: u8 = 0,
    released: *std.atomic.Value(u32),

    fn of(work: *later.Work) *Run {
        return @fieldParentPtr("work", work);
    }

    fn never(work: *later.Work) void {
        std.debug.assert(work.ready != null);
        unreachable;
    }

    fn release(work: *later.Work) void {
        const run = of(work);

        _ = run.released.fetchAdd(1, .acq_rel);
        run.child.kill(std.testing.io);
        std.testing.allocator.destroy(run);
    }

    /// What is in the pipe now, without waiting; true once it ended (and is closed).
    fn ready(work: *later.Work, which: u32) bool {
        const run = of(work);
        const pipe = if (which == 0) &run.child.stdout else &run.child.stderr;
        var buffer: [64 << 10]u8 = undefined;
        var reads: u32 = 0;

        while (reads < 16) : (reads += 1) {
            const got = std.posix.read(pipe.*.?.handle, &buffer) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => 0,
            };

            if (got == 0) {
                pipe.*.?.close(std.testing.io);
                pipe.* = null;
                run.ended();
                return true;
            }

            run.took(which, buffer[0..got]);
        }

        return false;
    }

    fn took(run: *Run, which: u32, bytes: []const u8) void {
        if (which == 1) {
            const room = @min(bytes.len, run.err.len - run.err_len);

            @memcpy(run.err[run.err_len..][0..room], bytes[0..room]);
            run.err_len += @intCast(room);
            return;
        }

        for (bytes, 0..) |byte, at| {
            const expected = "abcdefghijklmno\n"[@intCast((run.out_len + at) % 16)];

            run.out_right = run.out_right and byte == expected;
        }

        run.out_len += bytes.len;
    }

    fn ended(run: *Run) void {
        if (run.child.stdout != null or run.child.stderr != null) {
            return;
        }

        const term = run.child.wait(std.testing.io) catch return;

        run.code = switch (term) {
            .exited => |code| code,
            else => 255,
        };
    }
};

const State = struct {
    released: std.atomic.Value(u32) = .init(0),
};

fn nonblocking(file: std.Io.File) void {
    const system = std.posix.system;
    const flags = system.fcntl(file.handle, std.posix.F.GETFL, @as(usize, 0));

    _ = system.fcntl(file.handle, std.posix.F.SETFL, @as(usize, @intCast(flags)) |
        @as(usize, 1 << @bitOffsetOf(std.posix.O, "NONBLOCK")));
}

const routes = struct {
    fn command(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        _ = req;
        const state: *State = @ptrCast(@alignCast(ctx.user_data.?));

        if (ctx.worked()) |work| {
            const run = Run.of(work);
            const text = try std.fmt.allocPrint(ctx.arena, "out={d} right={} code={d} err={s}", .{
                run.out_len,
                run.out_right,
                run.code,
                run.err[0..run.err_len],
            });

            return res.text(.ok, text);
        }

        const run = try std.testing.allocator.create(Run);

        run.* = .{
            .child = try std.process.spawn(std.testing.io, .{
                .argv = &.{ "/bin/sh", "-c", script },
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .pipe,
            }),
            .released = &state.released,
        };
        nonblocking(run.child.stdout.?);
        nonblocking(run.child.stderr.?);

        if (try ctx.watch(&run.work, &.{ run.child.stdout.?.handle, run.child.stderr.?.handle })) {
            return;
        }

        run.work.release(&run.work);
        try res.text(.ok, "not watched");
    }

    fn small(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        _ = req;
        _ = ctx;
        try res.text(.ok, "small");
    }
};

fn watch_app(state: *State) !TestApp {
    var app = try TestApp.init(std.testing.allocator, harness.options(8));

    app.user_data = state;
    app.router().get("/command", &routes.command);
    app.router().get("/small", &routes.small);

    return app;
}

test "a process's output is read as it comes while others are answered, then the request ends" {
    if (!watch.supported) return error.SkipZigTest;

    var state: State = .{};
    var app = try watch_app(&state);
    defer app.deinit();

    const port = try app.engine.bound_port();
    var received: [1024]u8 = undefined;
    var small_received: [1024]u8 = undefined;
    var command: files.Reader = .{
        .port = port,
        .request = "GET /command HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &received,
    };
    var small: files.Reader = .{
        .port = port,
        .request = "GET /small HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &small_received,
    };
    const thread = try std.Thread.spawn(.{}, files.Reader.run, .{&command});

    // The process is writing: a request meanwhile is answered at once.
    var ticks: u32 = 0;
    while (ticks < 1000 and app.engine.works.len == 0) : (ticks += 1) try app.engine.tick(5);

    const small_thread = try std.Thread.spawn(.{}, files.Reader.run, .{&small});
    try files.serve_until_done(&app, &.{&small});
    small_thread.join();

    try std.testing.expect(std.mem.endsWith(u8, small_received[0..small.received_len], "small"));

    try files.serve_until_done(&app, &.{&command});
    thread.join();

    const answer = try files.body_of(&command);

    try std.testing.expectEqualStrings("out=20971520 right=true code=3 err=oops\n", answer);
    try std.testing.expectEqual(@as(u32, 1), state.released.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), app.engine.works.len);
}

test "a client that goes while its process runs leaves the process to end, then releases it" {
    if (!watch.supported) return error.SkipZigTest;

    var state: State = .{};
    var app = try watch_app(&state);
    defer app.deinit();

    var received: [16]u8 = undefined;
    var command: files.Reader = .{
        .port = try app.engine.bound_port(),
        .request = "GET /command HTTP/1.1\r\nHost: h\r\n\r\n",
        .received = &received,
    };
    const thread = try std.Thread.spawn(.{}, files.Reader.run, .{&command});
    var ticks: u32 = 0;
    while (ticks < 1000 and app.engine.works.len == 0) : (ticks += 1) try app.engine.tick(5);

    // A reader that reads nothing: the connection is closed under it.
    for (app.engine.slots) |*slot| {
        if (slot.state == .working) @import("connection.zig").close_slot(&app.engine, slot);
    }

    ticks = 0;
    while (ticks < 4000 and state.released.load(.acquire) == 0) : (ticks += 1) {
        try app.engine.tick(5);
    }
    thread.join();

    try std.testing.expectEqual(@as(u32, 1), state.released.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), app.engine.works.len);
}

test "an offline app watches nothing" {
    var state: State = .{};
    var app = TestApp.offline(.{});
    app.user_data = &state;
    app.router().get("/command", &routes.command);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const head = try @import("http/request.zig").parse("GET /command HTTP/1.1\r\nHost: h\r\n\r\n");
    var request: Request = .{
        .inner = &head.complete,
        .body = "",
    };
    const answered = app.handle(arena_state.allocator(), &request);

    try std.testing.expectEqualStrings("not watched", answered.body);
    try std.testing.expect(builtin.os.tag == .windows or state.released.load(.acquire) == 1);
}
