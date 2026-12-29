//! An answer relayed from another server (`relay.zig`, `Context.relay`), end to end: far
//! larger than the response buffer, byte for byte; a client that takes nothing holds the
//! other server back instead of filling memory; a server that pauses keeps no one else
//! waiting; one that dies mid-body closes the client's connection short.
const std = @import("std");
const server_module = @import("server.zig");
const router_module = @import("http/router.zig");
const response_module = @import("http/response.zig");
const harness = @import("testing.zig");
const files = @import("file_body_tests.zig");

const TestApp = server_module.Server(.{});
const Request = router_module.Request;
const Response = response_module.Response;
const Reader = files.Reader;

const response_bytes: u32 = 64 << 10;

/// A server on a loopback port answering one request with `body`, which it may stop
/// sending partway until told to go on, or cut off.
const Origin = struct {
    server: std.Io.net.Server,
    body: []const u8,
    /// Waits here, `written` bytes into the body, until `go` is set.
    pause_at: ?u32 = null,
    go: std.atomic.Value(bool) = .init(false),
    /// Closes here, this many bytes into the body; before its head when 0.
    die_at: ?u32 = null,
    written: std.atomic.Value(u32) = .init(0),
    received: [4096]u8 = undefined,
    received_len: u32 = 0,

    fn port(origin: *const Origin) u16 {
        return origin.server.socket.address.getPort();
    }

    fn serve_once(origin: *Origin) void {
        origin.exchange() catch {};
    }

    fn exchange(origin: *Origin) !void {
        std.debug.assert(origin.body.len > 0);

        const io = std.testing.io;
        const stream = try origin.server.accept(io);
        defer stream.close(io);

        var in_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);

        while (!ends_request(origin.received[0..origin.received_len])) {
            origin.received[origin.received_len] = try reader.interface.takeByte();
            origin.received_len += 1;
        }

        if (origin.die_at == 0) {
            return;
        }

        var out_buffer: [16 << 10]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);

        try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n" ++
            "X-Origin: yes\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{origin.body.len});
        try writer.interface.flush();
        try origin.send_body(&writer.interface);
    }

    fn send_body(origin: *Origin, writer: *std.Io.Writer) !void {
        const piece: u32 = 64 << 10;
        var at: u32 = 0;

        while (at < origin.body.len) {
            if (origin.die_at) |die_at| if (at >= die_at) return;

            if (origin.pause_at) |pause_at| if (at >= pause_at) wait_for(&origin.go);

            const end: u32 = @intCast(@min(origin.body.len, at + piece));

            try writer.writeAll(origin.body[at..end]);
            try writer.flush();
            at = end;
            origin.written.store(at, .release);
        }
    }

    fn ends_request(bytes: []const u8) bool {
        const end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return false;
        const marker = "Content-Length: ";
        const at = std.mem.indexOf(u8, bytes[0..end], marker) orelse return true;
        const rest = bytes[at + marker.len .. end];
        const stop = std.mem.indexOf(u8, rest, "\r\n") orelse rest.len;
        const length = std.fmt.parseInt(u32, rest[0..stop], 10) catch return true;

        return bytes.len >= end + 4 + length;
    }
};

fn wait_for(flag: *const std.atomic.Value(bool)) void {
    var waited: u32 = 0;

    while (!flag.load(.acquire) and waited < 1000) : (waited += 1) {
        harness.sleep_ms(10);
    }
}

const State = struct {
    port: u16,
};

const routes = struct {
    fn relayed(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        const state: *State = @ptrCast(@alignCast(ctx.user_data.?));
        const head = if (req.body.len > 0)
            "POST /there HTTP/1.1\r\nHost: o\r\nContent-Length: 4\r\nConnection: close\r\n\r\n"
        else
            "GET /there HTTP/1.1\r\nHost: o\r\nConnection: close\r\n\r\n";
        const sent = ctx.relay(req, .{
            .port = state.port,
            .head = head,
        }) catch |err| return res.text(.bad_gateway, @errorName(err));

        if (!sent) {
            try res.text(.ok, "not relayed");
        }
    }

    fn small(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        _ = req;
        _ = ctx;
        try res.text(.ok, "small");
    }
};

fn relay_app(state: *State) !TestApp {
    var options = harness.options(8);

    options.response_bytes_max = response_bytes;
    // One response buffer: a client taking a relayed body slowly must not hold it.
    options.responses_max = 1;

    var app = try TestApp.init(std.testing.allocator, options);

    app.user_data = state;
    app.router().get("/relayed", &routes.relayed);
    app.router().post("/relayed", &routes.relayed);
    app.router().get("/small", &routes.small);

    return app;
}

fn listening() !std.Io.net.Server {
    const at = try std.Io.net.IpAddress.parse("127.0.0.1", 0);

    return at.listen(std.testing.io, .{
        .reuse_address = true,
    });
}

fn patterned(len: u32) ![]u8 {
    const bytes = try std.testing.allocator.alloc(u8, len);

    files.pattern(bytes);

    return bytes;
}

fn serve_for(app: *TestApp, ticks: u32) !void {
    var done: u32 = 0;

    while (done < ticks) : (done += 1) {
        try app.engine.tick(5);
    }
}

test "a relayed body far larger than the response buffer comes back whole, byte for byte" {
    const bytes = try patterned(9 << 20);
    defer std.testing.allocator.free(bytes);
    var origin: Origin = .{
        .server = try listening(),
        .body = bytes,
    };
    defer origin.server.deinit(std.testing.io);
    var state: State = .{
        .port = origin.port(),
    };
    var app = try relay_app(&state);
    defer app.deinit();

    const received = try std.testing.allocator.alloc(u8, bytes.len + 4096);
    defer std.testing.allocator.free(received);
    var reader: Reader = .{
        .port = try app.engine.bound_port(),
        .request = "POST /relayed HTTP/1.1\r\nHost: h\r\nContent-Length: 4\r\n" ++
            "Connection: close\r\n\r\nping",
        .received = received,
    };
    const origin_thread = try std.Thread.spawn(.{}, Origin.serve_once, .{&origin});
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    try files.serve_until_done(&app, &.{&reader});
    thread.join();
    origin_thread.join();

    const sent = origin.received[0..origin.received_len];

    try std.testing.expect(!reader.failed);
    try std.testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\nping"));
    try std.testing.expect(std.mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, received, "X-Origin: yes\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, received, "Connection: close\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, received, "Content-Length: 9437184\r\n") != null);
    try std.testing.expectEqualSlices(u8, bytes, try files.body_of(&reader));
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);
}

test "a client that takes nothing holds the other server back, and keeps no one waiting" {
    const bytes = try patterned(32 << 20);
    defer std.testing.allocator.free(bytes);
    var origin: Origin = .{
        .server = try listening(),
        .body = bytes,
    };
    defer origin.server.deinit(std.testing.io);
    var state: State = .{
        .port = origin.port(),
    };
    var app = try relay_app(&state);
    defer app.deinit();

    const port = try app.engine.bound_port();
    const received = try std.testing.allocator.alloc(u8, bytes.len + 4096);
    defer std.testing.allocator.free(received);
    var small_received: [1024]u8 = undefined;
    var go: std.atomic.Value(bool) = .init(false);
    var big: Reader = .{
        .port = port,
        .request = "GET /relayed HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .go = &go,
        .received = received,
    };
    var small: Reader = .{
        .port = port,
        .request = "GET /small HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &small_received,
    };
    const origin_thread = try std.Thread.spawn(.{}, Origin.serve_once, .{&origin});
    const big_thread = try std.Thread.spawn(.{}, Reader.run, .{&big});

    try serve_for(&app, 100);

    const small_thread = try std.Thread.spawn(.{}, Reader.run, .{&small});
    try files.serve_until_done(&app, &.{&small});
    small_thread.join();
    try serve_for(&app, 100);

    // What the other server could send is what the sockets on the way hold, not the body.
    const held = origin.written.load(.acquire);

    try std.testing.expect(held < bytes.len / 2);
    try std.testing.expect(std.mem.endsWith(u8, small_received[0..small.received_len], "small"));

    go.store(true, .release);
    try files.serve_until_done(&app, &.{&big});
    big_thread.join();
    origin_thread.join();

    try std.testing.expect(!big.failed);
    try std.testing.expectEqualSlices(u8, bytes, try files.body_of(&big));
}

test "a server that stops partway keeps no one waiting, and its body then comes whole" {
    const bytes = try patterned(4 << 20);
    defer std.testing.allocator.free(bytes);
    var origin: Origin = .{
        .server = try listening(),
        .body = bytes,
        .pause_at = 1 << 20,
    };
    defer origin.server.deinit(std.testing.io);
    var state: State = .{
        .port = origin.port(),
    };
    var app = try relay_app(&state);
    defer app.deinit();

    const port = try app.engine.bound_port();
    const received = try std.testing.allocator.alloc(u8, bytes.len + 4096);
    defer std.testing.allocator.free(received);
    var small_received: [1024]u8 = undefined;
    var big: Reader = .{
        .port = port,
        .request = "GET /relayed HTTP/1.1\r\nHost: h\r\n\r\n",
        .received = received,
    };
    var small: Reader = .{
        .port = port,
        .request = "GET /small HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &small_received,
    };
    const origin_thread = try std.Thread.spawn(.{}, Origin.serve_once, .{&origin});
    const big_thread = try std.Thread.spawn(.{}, Reader.run, .{&big});

    try serve_for(&app, 100);

    const small_thread = try std.Thread.spawn(.{}, Reader.run, .{&small});
    try files.serve_until_done(&app, &.{&small});
    small_thread.join();

    try std.testing.expect(!big.done.load(.acquire));
    try std.testing.expect(std.mem.endsWith(u8, small_received[0..small.received_len], "small"));

    origin.go.store(true, .release);
    // Kept alive: once the body has gone the connection waits for its next request, and
    // closes as the server stops.
    var ticks: u32 = 0;
    while (ticks < 5000 and (ticks < 10 or app.engine.files_open > 0)) : (ticks += 1) {
        try app.engine.tick(5);
    }
    origin_thread.join();
    app.engine.stop();
    try harness.serve_until(&app, 100);
    big_thread.join();

    try std.testing.expect(std.mem.indexOf(u8, received, "Connection: keep-alive\r\n") != null);
    try std.testing.expectEqualSlices(u8, bytes, try files.body_of(&big));
}

test "a server that dies mid-body cuts the client off short; one that dies first is 502" {
    const bytes = try patterned(4 << 20);
    defer std.testing.allocator.free(bytes);
    var origin: Origin = .{
        .server = try listening(),
        .body = bytes,
        .die_at = 1 << 20,
    };
    defer origin.server.deinit(std.testing.io);
    var state: State = .{
        .port = origin.port(),
    };
    var app = try relay_app(&state);
    defer app.deinit();

    const port = try app.engine.bound_port();
    const received = try std.testing.allocator.alloc(u8, bytes.len + 4096);
    defer std.testing.allocator.free(received);
    var cut: Reader = .{
        .port = port,
        .request = "GET /relayed HTTP/1.1\r\nHost: h\r\n\r\n",
        .received = received,
    };
    var origin_thread = try std.Thread.spawn(.{}, Origin.serve_once, .{&origin});
    var thread = try std.Thread.spawn(.{}, Reader.run, .{&cut});
    try files.serve_until_done(&app, &.{&cut});
    thread.join();
    origin_thread.join();

    const body = try files.body_of(&cut);

    try std.testing.expect(std.mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(body.len < bytes.len);
    try std.testing.expectEqualSlices(u8, bytes[0..body.len], body);
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);

    origin.die_at = 0;
    origin.received_len = 0;

    var first_received: [1024]u8 = undefined;
    var first: Reader = .{
        .port = port,
        .request = "GET /relayed HTTP/1.1\r\nHost: h\r\n\r\n",
        .received = &first_received,
    };
    origin_thread = try std.Thread.spawn(.{}, Origin.serve_once, .{&origin});
    thread = try std.Thread.spawn(.{}, Reader.run, .{&first});
    try files.serve_until_done(&app, &.{&first});
    thread.join();
    origin_thread.join();

    try std.testing.expect(std.mem.startsWith(u8, &first_received, "HTTP/1.1 502 Bad Gateway\r\n"));
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);
}

test "a port nothing listens on is 502, and an offline app answers some other way" {
    var spare = try listening();
    const unused = spare.socket.address.getPort();
    spare.deinit(std.testing.io);

    var state: State = .{
        .port = unused,
    };
    var app = try relay_app(&state);
    defer app.deinit();

    var received: [1024]u8 = undefined;
    var reader: Reader = .{
        .port = try app.engine.bound_port(),
        .request = "GET /relayed HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &received,
    };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    try files.serve_until_done(&app, &.{&reader});
    thread.join();

    try std.testing.expect(std.mem.startsWith(u8, &received, "HTTP/1.1 502 Bad Gateway\r\n"));

    var offline = TestApp.offline(.{});
    offline.user_data = &state;
    offline.router().get("/relayed", &routes.relayed);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const head = try @import("http/request.zig").parse("GET /relayed HTTP/1.1\r\nHost: h\r\n\r\n");
    var request: Request = .{
        .inner = &head.complete,
        .body = "",
    };
    const answered = offline.handle(arena_state.allocator(), &request);

    try std.testing.expectEqualStrings("not relayed", answered.body);
}
