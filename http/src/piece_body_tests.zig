//! A body made a piece at a time, and a static file past the response cap, end to end: far
//! larger than the response buffer, byte for byte, made into a head buffer at a time.
const std = @import("std");
const server_module = @import("server.zig");
const router_module = @import("http/router.zig");
const response_module = @import("http/response.zig");
const request_module = @import("http/request.zig");
const static = @import("static.zig");
const harness = @import("testing.zig");
const file_bodies = @import("file_body_tests.zig");

const TestApp = server_module.Server(.{});
const Request = router_module.Request;
const Response = response_module.Response;
const Reader = file_bodies.Reader;

const body_len: u32 = 8 << 20;
const response_bytes: u32 = 64 << 10;

/// Makes `pattern` bytes as they are asked for, and counts what it was asked.
const Maker = struct {
    expected: []const u8,
    made: u64 = 0,
    /// The piece after which `fill` fails, cutting the body short; null for never.
    fail_after: ?u32 = null,
    fills: u32 = 0,
    releases: u32 = 0,
    buffer_len_max: u64 = 0,
    root: []const u8 = "",

    fn fill(context: *anyopaque, buffer: []u8) ?u32 {
        const maker: *Maker = @ptrCast(@alignCast(context));

        std.debug.assert(buffer.len > 0);
        std.debug.assert(maker.made < maker.expected.len);

        if (maker.fail_after) |after| {
            if (maker.fills == after) {
                return null;
            }
        }

        const rest = maker.expected[@intCast(maker.made)..];
        const len = @min(rest.len, buffer.len);

        @memcpy(buffer[0..len], rest[0..len]);
        maker.made += len;
        maker.fills += 1;
        maker.buffer_len_max = @max(maker.buffer_len_max, buffer.len);

        return @intCast(len);
    }

    fn release(context: *anyopaque) void {
        const maker: *Maker = @ptrCast(@alignCast(context));

        std.debug.assert(maker.releases == 0);

        maker.releases += 1;
    }

    fn body(maker: *Maker) response_module.PieceBody {
        return .{
            .context = maker,
            .len = maker.expected.len,
            .fill = &fill,
            .release = &release,
        };
    }
};

const routes = struct {
    fn pieces(_: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        const maker: *Maker = @ptrCast(@alignCast(ctx.user_data.?));

        try res.send_pieces(.ok, "application/octet-stream", maker.body());
    }

    fn static_file(req: *Request, res: *Response, ctx: *TestApp.Context) anyerror!void {
        const maker: *Maker = @ptrCast(@alignCast(ctx.user_data.?));
        const cap = ctx.options.response_bytes_max;

        const inside = req.path()["/static".len..];

        switch (try static.serve_file(maker.root, inside, res, ctx.arena, cap)) {
            .served => {},
            .not_found => try res.text(.not_found, "Not Found"),
        }
    }
};

fn pieces_app(maker: *Maker) !TestApp {
    var options = harness.options(8);

    options.response_bytes_max = response_bytes;
    options.responses_max = 1;

    var app = try TestApp.init(std.testing.allocator, options);

    app.user_data = maker;
    app.router().get("/pieces", &routes.pieces);
    app.router().get("/static/*", &routes.static_file);

    return app;
}

fn exchange(app: *TestApp, request: []const u8, received: []u8) !Reader {
    std.debug.assert(request.len > 0);

    var reader: Reader = .{
        .port = try app.engine.bound_port(),
        .request = request,
        .received = received,
    };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});

    try file_bodies.serve_until_done(app, &.{&reader});
    thread.join();

    return reader;
}

test "a body made in pieces far past the response buffer goes out whole, a head buffer at a time" {
    const bytes = try std.testing.allocator.alloc(u8, body_len);
    defer std.testing.allocator.free(bytes);
    file_bodies.pattern(bytes);

    var maker: Maker = .{
        .expected = bytes,
    };
    var app = try pieces_app(&maker);
    defer app.deinit();

    const received = try std.testing.allocator.alloc(u8, body_len + 4096);
    defer std.testing.allocator.free(received);

    const request = "GET /pieces HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n";
    const reader = try exchange(&app, request, received);

    try std.testing.expect(!reader.failed);
    try std.testing.expect(std.mem.indexOf(u8, received, "Content-Length: 8388608\r\n") != null);
    try std.testing.expectEqualSlices(u8, bytes, try file_bodies.body_of(&reader));
    // Never more than a head buffer at once, whatever the body's length.
    try std.testing.expect(maker.buffer_len_max <= request_module.head_bytes_max);
    try std.testing.expectEqual(@as(u32, 1), maker.releases);
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);
}

test "a piece that cannot be made cuts the body short; HEAD makes none; offline makes all" {
    var bytes: [256 << 10]u8 = undefined;
    file_bodies.pattern(&bytes);

    var maker: Maker = .{
        .expected = &bytes,
        .fail_after = 3,
    };
    var app = try pieces_app(&maker);
    defer app.deinit();

    var received: [(256 << 10) + 4096]u8 = undefined;
    const request = "GET /pieces HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n";
    const cut = try exchange(&app, request, &received);

    try std.testing.expect((try file_bodies.body_of(&cut)).len < bytes.len);
    try std.testing.expectEqual(@as(u32, 1), maker.releases);
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);

    maker = .{
        .expected = &bytes,
    };

    const head_request = "HEAD /pieces HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n";
    const head = try exchange(&app, head_request, &received);

    try std.testing.expectEqual(@as(usize, 0), (try file_bodies.body_of(&head)).len);
    try std.testing.expectEqual(@as(u32, 0), maker.fills);
    try std.testing.expectEqual(@as(u32, 1), maker.releases);

    maker = .{
        .expected = &bytes,
    };

    var offline = TestApp.offline(.{});
    offline.user_data = &maker;
    offline.router().get("/pieces", &routes.pieces);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const parsed = try request_module.parse("GET /pieces HTTP/1.1\r\nHost: h\r\n\r\n");
    var offline_request: Request = .{
        .inner = &parsed.complete,
        .body = "",
    };
    const response = offline.handle(arena_state.allocator(), &offline_request);

    try std.testing.expect(response.pieces == null);
    try std.testing.expectEqualSlices(u8, &bytes, response.body);
    try std.testing.expectEqual(@as(u32, 1), maker.releases);
}

test "a static file past the response cap is sent from disk, byte for byte; a small one whole" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const bytes = try std.testing.allocator.alloc(u8, body_len);
    defer std.testing.allocator.free(bytes);
    file_bodies.pattern(bytes);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "big.bin",
        .data = bytes,
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "small.txt",
        .data = "small",
    });

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temporary.dir.realPath(std.testing.io, &root_buffer);
    var maker: Maker = .{
        .expected = bytes,
        .root = root_buffer[0..root_len],
    };
    var app = try pieces_app(&maker);
    defer app.deinit();

    const received = try std.testing.allocator.alloc(u8, body_len + 4096);
    defer std.testing.allocator.free(received);

    const big = "GET /static/big.bin HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n";
    const reader = try exchange(&app, big, received);

    try std.testing.expect(std.mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expectEqualSlices(u8, bytes, try file_bodies.body_of(&reader));
    try std.testing.expectEqual(@as(u32, 0), app.engine.files_open);

    const small = "GET /static/small.txt HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n";
    const small_reader = try exchange(&app, small, received);

    try std.testing.expectEqualStrings("small", try file_bodies.body_of(&small_reader));
}
