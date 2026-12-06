//! Server-sent events as an extension: an ordinary route whose handler calls
//! `ctx.extensions.events.open(ctx, req, head)` answers `200 text/event-stream` and keeps
//! the connection; the `Stream` it gives back sends events on it later, from any handler
//! (a second request answering the first, say), and closes it. What the client sends after
//! the request is ignored: an event stream speaks one way.
//!
//! A stream lives until it is closed, its peer goes away, or it is silent past the idle
//! timeout (`Options.idle_timeout_ms`); then the slot closes, counted as a time-out. There
//! is no queue: a send while the last one is still draining fails `SlowConsumer`.
const std = @import("std");
const socket = @import("../platform/socket.zig");
const engine_module = @import("../engine.zig");
const router_module = @import("../http/router.zig");
const connection = @import("../connection.zig");

const Engine = engine_module.Engine;
const Slot = engine_module.Slot;

/// A live event stream: a slot index and the generation guarding a recycled slot.
pub const Stream = struct {
    server: *Engine,
    index: u32,
    generation: u32,

    /// Sends `data` as one event (`data: ...` lines, then a blank line), its `event` name
    /// first when given.
    pub fn send(stream: Stream, event: []const u8, data: []const u8) SendError!void {
        const slot = live_slot(stream.server, stream.index, stream.generation) orelse
            return error.NotConnected;

        if (slot.write_pos < slot.write_len) {
            return error.SlowConsumer;
        }

        var writer: std.Io.Writer = .fixed(slot.write_buffer);

        write_event(&writer, event, data) catch return error.MessageTooLarge;

        slot.write_len = @intCast(writer.buffered().len);
        slot.write_pos = 0;
        flush_write(stream.server, slot, .first_write);
    }

    /// Ends the stream once what was sent has drained.
    pub fn close(stream: Stream) void {
        const slot = live_slot(stream.server, stream.index, stream.generation) orelse return;
        const entry = &state_of(stream.server, slot).entries[stream.index];

        if (slot.write_pos < slot.write_len) {
            entry.close_when_drained = true;
            return;
        }

        close_stream(stream.server, slot);
    }

    pub fn eql(stream: Stream, other: Stream) bool {
        return stream.index == other.index and stream.generation == other.generation;
    }
};

pub const SendError = error{
    /// The stream closed, or its slot was recycled since.
    NotConnected,
    /// The last event is still draining; there is no queue.
    SlowConsumer,
    /// The event does not fit the slot's write buffer (`Options.response_bytes_max`).
    MessageTooLarge,
};

/// Called once, right before a stream's slot is recycled, for any reason.
pub const OnClose = *const fn (stream: Stream, ctx: ?*anyopaque) void;

pub const Handlers = struct {
    on_close: ?OnClose = null,
    ctx: ?*anyopaque = null,
};

const Entry = struct {
    generation: u32 = 0,
    handlers: ?Handlers = null,
    close_when_drained: bool = false,
};

pub const State = struct {
    entries: []Entry,

    /// Answers the current request with `200 text/event-stream` and keeps its connection:
    /// `first` (an event already written, `event: ...\ndata: ...\n\n`, or empty) goes out
    /// with the head. Null when the connection cannot be kept (an offline request): the
    /// handler answers as it would without a stream.
    pub fn open(
        state: *State,
        ctx: anytype,
        req: *router_module.Request,
        first_event: []const u8,
        first_data: []const u8,
        handlers: Handlers,
    ) ?Stream {
        const engine: *Engine = ctx.engine;
        const slot: *Slot = ctx.slot;
        const request = req.inner;

        if (slot.state != .reading) {
            return null;
        }

        var writer: std.Io.Writer = .fixed(slot.write_buffer);

        writer.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
            "Cache-Control: no-store\r\nConnection: close\r\nX-Accel-Buffering: no\r\n\r\n") catch
            return null;

        if (first_data.len > 0) {
            write_event(&writer, first_event, first_data) catch return null;
        }

        const index = engine.slot_index(slot);

        state.entries[index] = .{
            .generation = slot.generation,
            .handlers = handlers,
        };
        slot.owner = engine.extension_index(state);
        slot.upgrading = true;

        const consumed: u32 = request.head_len + @as(u32, @intCast(request.content_length));

        connection.start_writing(engine, slot, @intCast(writer.buffered().len), true, consumed);

        return .{
            .server = engine,
            .index = index,
            .generation = slot.generation,
        };
    }
};

fn write_event(writer: *std.Io.Writer, event: []const u8, data: []const u8) !void {
    std.debug.assert(std.mem.indexOfScalar(u8, event, '\n') == null);

    if (event.len > 0) {
        try writer.print("event: {s}\n", .{event});
    }

    var lines = std.mem.splitScalar(u8, data, '\n');

    while (lines.next()) |line| {
        try writer.print("data: {s}\n", .{line});
    }

    try writer.writeAll("\n");
}

pub const extension: engine_module.Extension = .{
    .init = &ext_init,
    .deinit = &ext_deinit,
    .on_readable = &service_readable,
    .on_writable = &service_writable,
};

fn ext_init(gpa: std.mem.Allocator, connections_max: u32) error{OutOfMemory}!*anyopaque {
    const state = try gpa.create(State);
    errdefer gpa.destroy(state);

    state.entries = try gpa.alloc(Entry, connections_max);
    @memset(state.entries, .{});

    return state;
}

fn ext_deinit(gpa: std.mem.Allocator, context: *anyopaque) void {
    const state: *State = @ptrCast(@alignCast(context));

    gpa.free(state.entries);
    gpa.destroy(state);
}

fn state_of(engine: *Engine, slot: *const Slot) *State {
    std.debug.assert(slot.owner < engine.registered_len);

    return @ptrCast(@alignCast(engine.registered[slot.owner].context));
}

/// The peer spoke or went away: anything it sends is dropped; a close ends the stream.
fn service_readable(engine: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .upgraded);

    var scratch: [512]u8 = undefined;

    while (true) {
        _ = socket.recv(slot.fd, &scratch) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return close_stream(engine, slot),
        };
    }
}

fn service_writable(engine: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .upgraded);

    flush_write(engine, slot, .resume_write);
}

const FlushKind = enum { first_write, resume_write };

fn flush_write(engine: *Engine, slot: *Slot, kind: FlushKind) void {
    while (slot.write_pos < slot.write_len) {
        const chunk = slot.write_buffer[slot.write_pos..slot.write_len];
        const sent = socket.send(slot.fd, chunk) catch |err| switch (err) {
            error.WouldBlock => {
                if (kind == .first_write) {
                    const index = engine.slot_index(slot);
                    engine.loop.direct(slot.fd, engine_module.token(index, slot.generation), .write) catch {
                        engine.counters.event_errors_total += 1;
                        close_stream(engine, slot);
                    };
                }
                return;
            },
            else => return close_stream(engine, slot),
        };

        slot.write_pos += sent;
        engine.counters.bytes_written_total += sent;
    }

    const index = engine.slot_index(slot);

    if (state_of(engine, slot).entries[index].close_when_drained) {
        return close_stream(engine, slot);
    }

    if (kind == .resume_write) {
        engine.loop.direct(slot.fd, engine_module.token(index, slot.generation), .read) catch {
            engine.counters.event_errors_total += 1;
            close_stream(engine, slot);
        };
    }
}

fn close_stream(engine: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .upgraded);

    const index = engine.slot_index(slot);
    const entry = &state_of(engine, slot).entries[index];

    if (entry.handlers) |handlers| {
        if (handlers.on_close) |on_close| {
            on_close(.{
                .server = engine,
                .index = index,
                .generation = slot.generation,
            }, handlers.ctx);
        }
    }

    entry.* = .{};
    connection.close_slot(engine, slot);
}

fn live_slot(engine: *Engine, index: u32, generation: u32) ?*Slot {
    if (index >= engine.slots.len) {
        return null;
    }

    const slot = &engine.slots[index];

    if (slot.state != .upgraded or slot.generation != generation) {
        return null;
    }

    return slot;
}

test "an event writes its name and each line of its data, then a blank line" {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try write_event(&writer, "message", "{\"a\":1}\nsecond");
    try std.testing.expectEqualStrings(
        "event: message\ndata: {\"a\":1}\ndata: second\n\n",
        writer.buffered(),
    );
}
