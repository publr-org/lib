//! A response relayed from another server on this machine (`Context.relay`): the request
//! goes to a server on a loopback port, and its answer comes back to the client as it
//! arrives. The other server's socket joins the loop beside the client's: it is connected
//! without waiting, sent the request's head and body, and read for its answer's head, which
//! is passed on with only the hop-by-hop headers left out and this connection's own
//! `Connection`. Its body then goes on one head buffer at a time, read from the other
//! server only as fast as the client takes it: a slow client holds the other server back,
//! a slow server holds the client, and neither holds anything but one head buffer, the
//! request's read buffer until it has gone, and one open socket (counted among
//! `file_bodies_max`). A fast exchange yields after `pieces_per_turn` pieces.
//!
//! The answer must say its length (`Content-Length`): one without it, a chunked one, an
//! informational one, or a head larger than a head buffer is 502, as is a server that does
//! not take the request, closes before its head, or sends nothing for `request_timeout_ms`.
//! Once the head has gone to the client, a server that stops sending, or closes before its
//! body ends, closes the client's connection: the client sees a body shorter than its head
//! said.
const std = @import("std");
const socket = @import("platform/socket.zig");
const event = @import("platform/event.zig");
const engine_module = @import("engine.zig");
const connection = @import("connection.zig");
const lending = @import("lending.zig");
const request_module = @import("http/request.zig");

const Engine = engine_module.Engine;
const Slot = engine_module.Slot;
const Interest = event.Interest;

/// The server a request is relayed to, and the request's head as it goes on.
pub const Origin = struct {
    /// A port on this machine's loopback, `127.0.0.1`.
    port: u16,
    /// The request's head as it goes on, through its blank line; the request's own body
    /// follows it. It should ask `Connection: close`: the answer is read only to its length.
    head: []const u8,
};

pub const Error = error{
    /// `file_bodies_max` bodies are being sent already.
    Busy,
    /// The head is larger than a head buffer.
    TooLarge,
    /// No server takes connections on the port, or its socket could not join the loop.
    Unreachable,
};

/// Where a relay is: connecting, sending the request, reading the answer's head, passing
/// on its body.
pub const Stage = enum { none, connecting, sending, head, body };

/// A slot's relay, while it has one.
pub const Relayed = struct {
    origin: socket.Fd = socket.invalid,
    stage: Stage = .none,
    /// What the loop watches each socket for, so only a change costs a system call.
    origin_interest: Interest = .read,
    visitor_interest: Interest = .read,
    /// The request is HEAD: its answer has no body, whatever its length says.
    head_only: bool = false,
    /// Where the request's body is in the slot's read buffer, and how much has gone.
    body_at: u32 = 0,
    body_len: u32 = 0,
    body_sent: u32 = 0,
    /// Bytes of the answer's body still to come from the other server.
    left: u64 = 0,
};

/// Marks the other server's events in the token's slot half; slots stay below it.
pub const origin_flag: u32 = 1 << 31;
/// Most pieces passed on from one relay in one turn of the loop: a MiB of head buffers.
pub const pieces_per_turn: u32 = 64;
/// Room left in front of the answer's head as it is read, so the head passed on, written
/// from the buffer's start over the one read, never reaches bytes not yet read.
const head_reserve: u32 = 64;

/// What is never passed on from the other server's head: this hop's own, and the length,
/// which is written again.
const hop_by_hop = [_][]const u8{
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-connection",
    "te",
    "trailer",
    "upgrade",
    "content-length",
};

comptime {
    std.debug.assert(origin_flag > engine_module.connections_limit);
    std.debug.assert(head_reserve < request_module.head_bytes_max / 4);
}

/// The request on `slot` goes to `origin`: the slot holds its request, `consumed` bytes of
/// its read buffer with the body's `body_len` last, until it has gone, and the loop goes on.
pub fn start(server: *Engine, slot: *Slot, origin: Origin, consumed: u32, body_len: u32) Error!void {
    std.debug.assert(slot.state == .reading);
    std.debug.assert(slot.relayed.stage == .none);

    if (server.files_open == server.options.file_bodies_max) {
        server.counters.files_refused_total += 1;
        return error.Busy;
    }

    const fits = origin.head.len > 0 and origin.head.len <= request_module.head_bytes_max;

    if (!fits or consumed > slot.read_len or body_len > consumed) {
        return error.TooLarge;
    }

    const fd = try connected_socket(server, slot, origin.port);
    const head_only = std.mem.startsWith(u8, origin.head, "HEAD ");

    server.files_open += 1;
    lending.give_write(server, slot);
    slot.write_buffer = server.heads.take() orelse unreachable;
    slot.write_held = .head;
    @memcpy(slot.write_buffer[0..origin.head.len], origin.head);
    slot.write_len = @intCast(origin.head.len);
    slot.write_pos = 0;
    slot.relayed = .{
        .origin = fd,
        .stage = .connecting,
        .origin_interest = .write,
        .visitor_interest = .none,
        .head_only = head_only,
        .body_at = consumed - body_len,
        .body_len = body_len,
    };
    slot.state = .relaying;
    progressed(server, slot);
}

/// A socket connecting to the port, in the loop for writability, the client's connection
/// no longer read; nothing changed when it fails.
fn connected_socket(server: *Engine, slot: *Slot, port: u16) Error!socket.Fd {
    std.debug.assert(slot.state == .reading);

    if (port == 0) {
        return error.Unreachable;
    }

    const fd = socket.connect_tcp(.{ 127, 0, 0, 1 }, port) catch return error.Unreachable;
    const index = server.slot_index(slot);
    const origin_token = engine_module.token(index | origin_flag, slot.generation);
    const visitor_token = engine_module.token(index, slot.generation);

    errdefer {
        server.counters.event_errors_total += 1;
        server.loop.forget(fd);
        socket.close(fd);
    }

    server.loop.add_connection(fd, origin_token) catch return error.Unreachable;
    server.loop.direct(fd, origin_token, .write) catch return error.Unreachable;
    server.loop.direct(slot.fd, visitor_token, .none) catch return error.Unreachable;

    return fd;
}

/// The other server's socket is ready.
pub fn service_origin(server: *Engine, slot: *Slot, item: event.Event) void {
    std.debug.assert(slot.state == .relaying);
    std.debug.assert(slot.relayed.origin != socket.invalid);

    switch (slot.relayed.stage) {
        .connecting => if (item.writable or item.eof) {
            socket.connect_result(slot.relayed.origin) catch return failed(server, slot);
            slot.relayed.stage = .sending;
            send_request(server, slot);
        },
        .sending => send_request(server, slot),
        .head => read_head(server, slot),
        // Read only while the client has taken the last piece; until then it waits.
        .body => if (slot.relayed.origin_interest == .read) {
            pump(server, slot);
        },
        .none => unreachable,
    }
}

/// The client's socket is ready: only ever watched while it has a piece to take.
pub fn service_visitor(server: *Engine, slot: *Slot, item: event.Event) void {
    std.debug.assert(slot.state == .relaying);
    std.debug.assert(slot.relayed.origin != socket.invalid);

    if (slot.relayed.stage == .body and item.writable) {
        return pump(server, slot);
    }

    if (item.eof) {
        connection.close_slot(server, slot);
    }
}

/// The request's head, then its body, to the other server; once all of it has gone, the
/// request leaves the read buffer and the head buffer waits for the answer.
fn send_request(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.relayed.stage == .sending);
    std.debug.assert(slot.write_pos <= slot.write_len);

    const relayed = &slot.relayed;

    if (!send_all(server, slot, slot.write_buffer[0..slot.write_len], &slot.write_pos)) {
        return;
    }

    const body = slot.read_buffer[relayed.body_at..][0..relayed.body_len];

    if (!send_all(server, slot, body, &relayed.body_sent)) {
        return;
    }

    const consumed = relayed.body_at + relayed.body_len;
    const remaining = slot.read_len - consumed;

    std.mem.copyForwards(u8, slot.read_buffer[0..remaining], slot.read_buffer[consumed..slot.read_len]);
    slot.read_len = remaining;
    lending.settle_read(server, slot);
    slot.write_len = 0;
    slot.write_pos = 0;
    relayed.stage = .head;

    if (want(server, slot, .read, .none)) {
        read_head(server, slot);
    }
}

/// `bytes` from `sent` on to the other server; false while it takes no more, or when it
/// failed (the client answered 502).
fn send_all(server: *Engine, slot: *Slot, bytes: []const u8, sent: *u32) bool {
    std.debug.assert(sent.* <= bytes.len);
    std.debug.assert(slot.relayed.stage == .sending);

    // Bounded by the bytes: every pass sends at least one, or stops.
    while (sent.* < bytes.len) {
        const count = socket.send(slot.relayed.origin, bytes[sent.*..]) catch |err| {
            if (err != error.WouldBlock) {
                failed(server, slot);
            }

            return false;
        };

        sent.* += count;
        progressed(server, slot);
    }

    return true;
}

/// The answer's head, read behind `head_reserve`, until its blank line.
fn read_head(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.relayed.stage == .head);
    std.debug.assert(slot.write_pos == 0);

    const room = slot.write_buffer[head_reserve..];

    // Bounded by the buffer: every pass reads at least a byte, or stops.
    while (slot.write_len < room.len) {
        const got = socket.recv(slot.relayed.origin, room[slot.write_len..]) catch |err| {
            if (err != error.WouldBlock) {
                failed(server, slot);
            }

            return;
        };
        const searched = slot.write_len -| 3;

        slot.write_len += got;
        progressed(server, slot);

        const read = room[0..slot.write_len];
        const end = std.mem.indexOfPos(u8, read, searched, "\r\n\r\n") orelse continue;

        return begin_body(server, slot, @intCast(end + 4));
    }

    failed(server, slot);
}

/// The head read is passed on: written again from the buffer's start, the body's first
/// bytes moved up behind it.
fn begin_body(server: *Engine, slot: *Slot, head_end: u32) void {
    std.debug.assert(slot.relayed.stage == .head);
    std.debug.assert(head_end <= slot.write_len);

    const relayed = &slot.relayed;
    const answer = rewrite(slot.write_buffer, head_end, slot.keep_alive, relayed.head_only) orelse
        return failed(server, slot);
    const read_past = slot.write_len - head_end;
    const taken: u32 = @intCast(@min(read_past, answer.body_len));
    const from = head_reserve + head_end;

    std.debug.assert(answer.head_len <= from);

    std.mem.copyForwards(
        u8,
        slot.write_buffer[answer.head_len..][0..taken],
        slot.write_buffer[from..][0..taken],
    );
    slot.write_len = answer.head_len + taken;
    slot.write_pos = 0;
    relayed.left = answer.body_len - taken;
    relayed.stage = .body;
    pump(server, slot);
}

const Answer = struct {
    head_len: u32,
    body_len: u64,
};

/// The other server's head, `buffer[head_reserve..][0..head_end]`, written again as the
/// client's at the buffer's start: its status line and headers as they came but for
/// `hop_by_hop`, then its length and this connection's `Connection`. Null when it cannot be
/// passed on. Each line is written no further on than it was read, less `head_reserve`, and
/// what is added at the end fits in that reserve, so nothing is overwritten before it is read.
fn rewrite(buffer: []u8, head_end: u32, keep_alive: bool, head_only: bool) ?Answer {
    std.debug.assert(head_end >= 4);
    std.debug.assert(head_reserve + head_end <= buffer.len);

    const lines_end = head_reserve + head_end - 4;
    var lines = std.mem.splitSequence(u8, buffer[head_reserve..lines_end], "\r\n");
    const status = lines.next() orelse return null;
    const code = status_code(status) orelse return null;
    var out: u32 = 0;
    var length: ?u64 = null;

    put(buffer, &out, "HTTP/1.1");
    put(buffer, &out, status[8..]);
    put(buffer, &out, "\r\n");

    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            return null;
        }

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const said = std.fmt.parseInt(u64, value, 10) catch return null;

            if (length != null and length.? != said) {
                return null;
            }

            length = said;
        }

        if (!listed(name)) {
            put(buffer, &out, line);
            put(buffer, &out, "\r\n");
        }
    }

    const bodiless = head_only or code == 204 or code == 304;

    if (length == null and !bodiless) {
        return null;
    }

    var tail_buffer: [head_reserve]u8 = undefined;
    const length_line = if (length) |said|
        std.fmt.bufPrint(&tail_buffer, "Content-Length: {d}\r\n", .{said}) catch unreachable
    else
        "";

    put(buffer, &out, length_line);
    put(buffer, &out, if (keep_alive) "Connection: keep-alive\r\n\r\n" else "Connection: close\r\n\r\n");

    std.debug.assert(out <= head_reserve + head_end);

    return .{
        .head_len = out,
        .body_len = if (bodiless) 0 else length.?,
    };
}

/// The code of a status line `HTTP/1.x NNN reason`: null for any other line, and for an
/// informational answer, which is never passed on.
fn status_code(line: []const u8) ?u16 {
    std.debug.assert(line.len <= request_module.head_bytes_max);

    if (line.len < 12 or !std.mem.startsWith(u8, line, "HTTP/1.") or line[8] != ' ') {
        return null;
    }

    const code = std.fmt.parseInt(u16, line[9..12], 10) catch return null;

    if (code < 200 or code > 999 or (line.len > 12 and line[12] != ' ')) {
        return null;
    }

    return code;
}

fn listed(name: []const u8) bool {
    std.debug.assert(hop_by_hop.len > 0);

    for (hop_by_hop) |one| {
        if (std.ascii.eqlIgnoreCase(one, name)) {
            return true;
        }
    }

    return false;
}

/// `bytes` written at `out`, which is never past where they are read from.
fn put(buffer: []u8, out: *u32, bytes: []const u8) void {
    std.debug.assert(out.* + bytes.len <= buffer.len);

    std.mem.copyForwards(u8, buffer[out.*..][0..bytes.len], bytes);
    out.* += @intCast(bytes.len);
}

/// What the buffer holds goes to the client, then the next piece is read from the other
/// server, until the body has gone, either side takes no more, or the turn's pieces are
/// used.
fn pump(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.relayed.stage == .body);
    std.debug.assert(slot.write_pos <= slot.write_len);

    const relayed = &slot.relayed;
    var pieces: u32 = 0;

    // Bounded by `pieces_per_turn`: a fast exchange yields to the rest of the loop.
    while (pieces < pieces_per_turn) : (pieces += 1) {
        switch (send_queued(server, slot)) {
            .closed => return,
            .blocked => {
                _ = want(server, slot, .none, .write);
                return;
            },
            .drained => {},
        }

        if (relayed.left == 0) {
            return finish(server, slot);
        }

        const room: u32 = @intCast(@min(slot.write_buffer.len, relayed.left));
        const got = socket.recv(relayed.origin, slot.write_buffer[0..room]) catch |err| {
            if (err == error.WouldBlock) {
                _ = want(server, slot, .read, .none);
                return;
            }

            // Cut off: the client's connection closes short of the length it was told.
            return connection.close_slot(server, slot);
        };

        slot.write_len = got;
        slot.write_pos = 0;
        relayed.left -= got;
        progressed(server, slot);
    }

    // The piece read last goes once the client is writable again, on the next turn.
    _ = want(server, slot, .none, .write);
}

const Sent = enum { drained, blocked, closed };

fn send_queued(server: *Engine, slot: *Slot) Sent {
    std.debug.assert(slot.state == .relaying);
    std.debug.assert(slot.write_pos <= slot.write_len);

    // Bounded by the bytes queued: every pass sends at least one, or stops.
    while (slot.write_pos < slot.write_len) {
        const chunk = slot.write_buffer[slot.write_pos..slot.write_len];
        const sent = socket.send(slot.fd, chunk) catch |err| {
            if (err == error.WouldBlock) {
                return .blocked;
            }

            connection.close_slot(server, slot);
            return .closed;
        };

        slot.write_pos += sent;
        server.counters.bytes_written_total += sent;
        progressed(server, slot);
    }

    return .drained;
}

/// The body has gone: the other server's socket closes, and the connection reads its next
/// request, or closes, as after any response.
fn finish(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.relayed.left == 0);
    std.debug.assert(slot.write_pos == slot.write_len);

    release(server, slot);
    slot.state = .writing;
    connection.finish_writing(server, slot, .from_event);
}

/// Before the answer's head has gone: the client gets 502, and the connection closes.
fn failed(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .relaying);
    std.debug.assert(slot.relayed.stage != .body);

    release(server, slot);
    slot.write_len = 0;
    slot.write_pos = 0;
    lending.give_write(server, slot);
    slot.state = .reading;
    connection.respond_error(server, slot, .bad_gateway);
}

/// Nothing moved either way for `request_timeout_ms`.
pub fn expired(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .relaying);
    std.debug.assert(slot.relayed.stage != .none);

    server.counters.timed_out_total += 1;

    if (slot.relayed.stage == .body) {
        return connection.close_slot(server, slot);
    }

    failed(server, slot);
}

/// The other server's socket closes, if the slot has one: the relay is over, or the
/// connection is closing.
pub fn release(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state != .free);
    std.debug.assert(server.files_open <= server.options.file_bodies_max);

    const fd = slot.relayed.origin;

    if (fd == socket.invalid) {
        return;
    }

    std.debug.assert(server.files_open > 0);

    server.loop.forget(fd);
    socket.close(fd);
    server.files_open -= 1;
    slot.relayed = .{};
}

/// What the loop watches each side for; false when that could not be set, and the
/// connection closed.
fn want(server: *Engine, slot: *Slot, origin: Interest, visitor: Interest) bool {
    std.debug.assert(slot.state == .relaying);
    std.debug.assert(origin == .none or visitor == .none);

    const relayed = &slot.relayed;
    const index = server.slot_index(slot);

    if (relayed.origin_interest != origin) {
        const origin_token = engine_module.token(index | origin_flag, slot.generation);

        server.loop.direct(relayed.origin, origin_token, origin) catch return lost(server, slot);
        relayed.origin_interest = origin;
    }

    if (relayed.visitor_interest != visitor) {
        const visitor_token = engine_module.token(index, slot.generation);

        server.loop.direct(slot.fd, visitor_token, visitor) catch return lost(server, slot);
        relayed.visitor_interest = visitor;
    }

    return true;
}

fn lost(server: *Engine, slot: *Slot) bool {
    std.debug.assert(slot.state == .relaying);

    server.counters.event_errors_total += 1;
    connection.close_slot(server, slot);

    return false;
}

/// Any byte moved either way: the deadline is how long it may go without one, not how long
/// the whole exchange may take.
fn progressed(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .relaying);

    slot.deadline_ms = engine_module.now_ms() + server.options.request_timeout_ms;
}

test "an answer's head is written again in place: hop-by-hop out, length and connection ours" {
    var buffer: [512]u8 = undefined;
    const head = "HTTP/1.0 201 Created\r\nContent-Type: text/plain\r\nConnection: close\r\n" ++
        "Set-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 5\r\n\r\n";

    @memcpy(buffer[head_reserve..][0..head.len], head);

    const answer = rewrite(&buffer, head.len, true, false).?;

    try std.testing.expectEqualStrings("HTTP/1.1 201 Created\r\nContent-Type: text/plain\r\n" ++
        "Set-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 5\r\n" ++
        "Connection: keep-alive\r\n\r\n", buffer[0..answer.head_len]);
    try std.testing.expectEqual(@as(u64, 5), answer.body_len);
}

test "an answer that cannot be passed on is refused" {
    var buffer: [512]u8 = undefined;
    const refused = [_][]const u8{
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n",
        "HTTP/1.1 100 Continue\r\n\r\n",
        "SSH-2.0 hello\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n",
    };

    for (refused) |head| {
        @memcpy(buffer[head_reserve..][0..head.len], head);
        try std.testing.expect(rewrite(&buffer, @intCast(head.len), true, false) == null);
    }

    const not_modified = "HTTP/1.1 304 Not Modified\r\nETag: \"x\"\r\n\r\n";

    @memcpy(buffer[head_reserve..][0..not_modified.len], not_modified);

    const answer = rewrite(&buffer, not_modified.len, false, false).?;

    try std.testing.expectEqual(@as(u64, 0), answer.body_len);
    try std.testing.expect(std.mem.endsWith(u8, buffer[0..answer.head_len], "Connection: close\r\n\r\n"));
}
