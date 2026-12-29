//! A body sent from a file, end to end: far larger than the response buffer, byte for byte,
//! while a reader that takes nothing keeps no one else waiting.
const std = @import("std");
const server_module = @import("server.zig");
const router_module = @import("http/router.zig");
const response_module = @import("http/response.zig");
const harness = @import("testing.zig");

const TestApp = server_module.Server(.{});
const Request = router_module.Request;
const Response = response_module.Response;

const big_name = "big.bin";
const big_len: u32 = 8 << 20;
const response_bytes: u32 = 64 << 10;

const Files = struct {
    dir: std.Io.Dir,
};

const routes = struct {
    fn big(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        std.debug.assert(ctx.user_data != null);

        const files: *Files = @ptrCast(@alignCast(ctx.user_data.?));
        const file = try files.dir.openFile(std.testing.io, big_name, .{});
        const size = (try file.stat(std.testing.io)).size;
        const offset: u64 = if (req.param("part") != null) 10 else 0;
        const len: u64 = if (req.param("part") != null) 100 else size;

        try res.send_file(.ok, "application/octet-stream", .{
            .handle = file.handle,
            .offset = offset,
            .len = len,
        });
    }

    fn small(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        _ = req;
        _ = ctx;
        try res.text(.ok, "small");
    }
};

pub fn pattern(buffer: []u8) void {
    std.debug.assert(buffer.len > 0);

    for (buffer, 0..) |*byte, index| {
        byte.* = @truncate(index *% 7 +% index / 251);
    }
}

/// A client that sends one request and reads the whole answer, after waiting for `go` when
/// it is given: a reader that takes nothing for as long as the other one is served.
pub const Reader = struct {
    port: u16,
    request: []const u8,
    go: ?*const std.atomic.Value(bool) = null,
    done: std.atomic.Value(bool) = .init(false),
    received: []u8,
    received_len: u64 = 0,
    failed: bool = false,

    pub fn run(reader: *Reader) void {
        reader.exchange() catch {
            reader.failed = true;
        };
        reader.done.store(true, .release);
    }

    fn exchange(reader: *Reader) !void {
        std.debug.assert(reader.port > 0);
        std.debug.assert(reader.received.len > 0);

        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", reader.port);
        const stream = try address.connect(std.testing.io, .{
            .mode = .stream,
            .protocol = .tcp,
        });
        defer stream.close(std.testing.io);

        var write_buffer: [256]u8 = undefined;
        var writer = stream.writer(std.testing.io, &write_buffer);
        try writer.interface.writeAll(reader.request);
        try writer.interface.flush();

        if (reader.go) |go| {
            var waited: u32 = 0;
            while (!go.load(.acquire)) : (waited += 1) {
                if (waited == 500) return error.Timeout;
                harness.sleep_ms(10);
            }
        }

        var read_buffer: [64 << 10]u8 = undefined;
        var stream_reader = stream.reader(std.testing.io, &read_buffer);
        reader.received_len = try stream_reader.interface.readSliceShort(reader.received);
    }
};

pub fn serve_until_done(app: *TestApp, readers: []const *Reader) !void {
    std.debug.assert(readers.len > 0);

    var ticks: u32 = 0;

    while (ticks < 5000) : (ticks += 1) {
        var all = true;
        for (readers) |reader| all = all and reader.done.load(.acquire);
        if (all) return;
        try app.engine.tick(5);
    }

    return error.Timeout;
}

pub fn body_of(reader: *const Reader) ![]const u8 {
    const received = reader.received[0..@intCast(reader.received_len)];
    const at = std.mem.indexOf(u8, received, "\r\n\r\n") orelse return error.NoHead;

    return received[at + 4 ..];
}

fn big_app(files: *Files) !TestApp {
    var options = harness.options(8);

    options.response_bytes_max = response_bytes;
    // One response buffer: a reader taking a file's body slowly must not hold it.
    options.responses_max = 1;

    var app = try TestApp.init(std.testing.allocator, options);

    app.user_data = files;
    app.router().get("/big", &routes.big);
    app.router().get("/big/:part", &routes.big);
    app.router().get("/small", &routes.small);

    return app;
}

test "a body from a file far larger than the response buffer goes out whole, byte for byte" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const bytes = try std.testing.allocator.alloc(u8, big_len);
    defer std.testing.allocator.free(bytes);
    pattern(bytes);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = big_name,
        .data = bytes,
    });

    var files: Files = .{
        .dir = temporary.dir,
    };
    var app = try big_app(&files);
    defer app.deinit();

    const received = try std.testing.allocator.alloc(u8, big_len + 4096);
    defer std.testing.allocator.free(received);

    var reader: Reader = .{
        .port = try app.engine.bound_port(),
        .request = "GET /big HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = received,
    };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    try serve_until_done(&app, &.{&reader});
    thread.join();

    try std.testing.expect(!reader.failed);
    try std.testing.expect(std.mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, received, "Content-Length: 8388608\r\n") != null);
    try std.testing.expectEqualSlices(u8, bytes, try body_of(&reader));
}

test "a reader that takes nothing keeps no one else waiting, and then gets every byte" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const bytes = try std.testing.allocator.alloc(u8, big_len);
    defer std.testing.allocator.free(bytes);
    pattern(bytes);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = big_name,
        .data = bytes,
    });

    var files: Files = .{
        .dir = temporary.dir,
    };
    var app = try big_app(&files);
    defer app.deinit();

    const port = try app.engine.bound_port();
    const big_received = try std.testing.allocator.alloc(u8, big_len + 4096);
    defer std.testing.allocator.free(big_received);
    var small_received: [1024]u8 = undefined;

    var small: Reader = .{
        .port = port,
        .request = "GET /small HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &small_received,
    };
    // The big reader reads nothing until the small one has its whole answer.
    var slow: Reader = .{
        .port = port,
        .request = "GET /big HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .go = &small.done,
        .received = big_received,
    };

    const slow_thread = try std.Thread.spawn(.{}, Reader.run, .{&slow});
    // Let the big answer start and fill the socket's buffers before the small one asks.
    var ticks: u32 = 0;
    while (ticks < 40) : (ticks += 1) try app.engine.tick(5);
    const small_thread = try std.Thread.spawn(.{}, Reader.run, .{&small});

    try serve_until_done(&app, &.{ &slow, &small });
    slow_thread.join();
    small_thread.join();

    try std.testing.expect(!small.failed and !slow.failed);
    try std.testing.expectEqualStrings("small", try body_of(&small));
    try std.testing.expectEqualSlices(u8, bytes, try body_of(&slow));
}

test "HEAD sends the length and no body; an offline app reads the file into the body" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var bytes: [4096]u8 = undefined;
    pattern(&bytes);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = big_name,
        .data = &bytes,
    });

    var files: Files = .{
        .dir = temporary.dir,
    };
    var app = try big_app(&files);
    defer app.deinit();

    var received: [1024]u8 = undefined;
    var reader: Reader = .{
        .port = try app.engine.bound_port(),
        .request = "HEAD /big HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &received,
    };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    try serve_until_done(&app, &.{&reader});
    thread.join();

    try std.testing.expect(std.mem.indexOf(u8, &received, "Content-Length: 4096\r\n") != null);
    try std.testing.expectEqual(@as(usize, 0), (try body_of(&reader)).len);

    var offline = TestApp.offline(.{});
    offline.user_data = &files;
    offline.router().get("/big/:part", &routes.big);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const head = try @import("http/request.zig").parse("GET /big/part HTTP/1.1\r\nHost: h\r\n\r\n");
    var request: Request = .{
        .inner = &head.complete,
        .body = "",
    };
    const response = offline.handle(arena_state.allocator(), &request);

    try std.testing.expect(response.file == null);
    try std.testing.expectEqualSlices(u8, bytes[10..110], response.body);
}

test "past the bodies sent from files at once, a response with one is refused with 503" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const bytes = try std.testing.allocator.alloc(u8, big_len);
    defer std.testing.allocator.free(bytes);
    pattern(bytes);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = big_name,
        .data = bytes,
    });

    var files: Files = .{
        .dir = temporary.dir,
    };
    var app = try big_app(&files);
    defer app.deinit();
    app.engine.options.file_bodies_max = 1;

    const port = try app.engine.bound_port();
    const big_received = try std.testing.allocator.alloc(u8, big_len + 4096);
    defer std.testing.allocator.free(big_received);
    var refused_received: [1024]u8 = undefined;

    var refused: Reader = .{
        .port = port,
        .request = "GET /big HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .received = &refused_received,
    };
    var slow: Reader = .{
        .port = port,
        .request = "GET /big HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n",
        .go = &refused.done,
        .received = big_received,
    };

    const slow_thread = try std.Thread.spawn(.{}, Reader.run, .{&slow});
    var ticks: u32 = 0;
    while (ticks < 40) : (ticks += 1) try app.engine.tick(5);
    const refused_thread = try std.Thread.spawn(.{}, Reader.run, .{&refused});

    try serve_until_done(&app, &.{ &slow, &refused });
    slow_thread.join();
    refused_thread.join();

    try std.testing.expect(std.mem.startsWith(u8, &refused_received, "HTTP/1.1 503"));
    try std.testing.expectEqual(@as(u64, 1), app.engine.counters.files_refused_total);
    try std.testing.expectEqualSlices(u8, bytes, try body_of(&slow));
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);
}
