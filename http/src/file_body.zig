//! A response body sent from a file (`Response.send_file`) or made a piece at a time
//! (`Response.send_pieces`): the head goes out of the connection's response buffer as any
//! response's does; then that buffer goes back to the pool and the body goes out of one of
//! the connection's own head buffers, filled from the file (or by the piece maker) and sent,
//! again and again, as the client takes it. A body of any size costs a head buffer, never
//! waited for, and a slow reader holds nothing anyone else needs: it waits for writability
//! like any short write, and a fast one yields after `refills_per_turn` pieces so it cannot
//! keep the loop to itself. Reads are positioned (`pread`), so nothing but the disk is
//! waited on.
const std = @import("std");
const socket = @import("platform/socket.zig");
const engine_module = @import("engine.zig");
const response_module = @import("http/response.zig");
const lending = @import("lending.zig");

const Engine = engine_module.Engine;
const Slot = engine_module.Slot;
const Response = response_module.Response;

/// Most pieces one connection sends from its file in one turn of the loop: a MiB of head
/// buffers.
pub const refills_per_turn: u32 = 64;

/// Hands the response's file or piece maker to the slot, which sends the body once the head
/// has gone, or lets it go when no body goes out (a HEAD request, a 204 or 304). False when
/// `file_bodies_max` bodies are being sent already: it is let go, and the response must be
/// refused.
pub fn attach(server: *Engine, slot: *Slot, response: *Response, head_only: bool) bool {
    std.debug.assert(slot.file == null and slot.pieces == null);
    std.debug.assert(server.files_open <= server.options.file_bodies_max);

    const len = body_len(response) orelse return true;
    const bodiless = response.status == .no_content or response.status == .not_modified;

    if (head_only or bodiless or len == 0) {
        response_module.drop_file(response);
        return true;
    }

    if (server.files_open == server.options.file_bodies_max) {
        response_module.drop_file(response);
        server.counters.files_refused_total += 1;
        return false;
    }

    server.files_open += 1;
    slot.file_left = len;

    if (response.file) |file| {
        slot.file = file.handle;
        slot.file_offset = file.offset;
        response.file = null;
    } else {
        slot.pieces = response.pieces;
        response.pieces = null;
    }

    return true;
}

fn body_len(response: *const Response) ?u64 {
    std.debug.assert(response.file == null or response.pieces == null);

    if (response.file) |file| {
        return file.len;
    }

    if (response.pieces) |pieces| {
        return pieces.len;
    }

    return null;
}

/// The next piece of the body, in the slot's head buffer for writing, once what was there
/// (the head, at first) has gone; false when it cannot be read or made, or the body ends
/// before the length its head promised, and the connection must close.
pub fn refill(server: *Engine, slot: *Slot) bool {
    std.debug.assert(slot.write_pos == slot.write_len);
    std.debug.assert(slot.file_left > 0 and slot.write_buffer.len > 0);

    if (slot.write_held != .head) {
        lending.write_from_head(server, slot);
    }

    const room: u32 = @intCast(@min(slot.write_buffer.len, slot.file_left));
    const got = next_piece(slot, slot.write_buffer[0..room]) orelse return false;

    if (got == 0 or got > room) {
        return false;
    }

    slot.file_offset += got;
    slot.file_left -= got;
    slot.write_len = got;
    slot.write_pos = 0;
    progressed(server, slot);

    return true;
}

fn next_piece(slot: *Slot, buffer: []u8) ?u32 {
    std.debug.assert(buffer.len > 0);
    std.debug.assert(slot.file == null or slot.pieces == null);

    if (slot.file) |handle| {
        return socket.read_at(handle, buffer, slot.file_offset);
    }

    const pieces = slot.pieces orelse return null;

    return pieces.fill(pieces.context, buffer);
}

/// A body sent from a file may take long to a slow reader: its deadline is how long it
/// may go without any of it taken, not how long it may take in all.
pub fn progressed(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .writing);

    if (slot.file != null or slot.pieces != null) {
        slot.deadline_ms = engine_module.now_ms() + server.options.request_timeout_ms;
    }
}

/// Closes the slot's file, or lets its piece maker go, if it has one: the body went out, or
/// the connection is closing.
pub fn release(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state != .free);
    std.debug.assert(server.files_open <= server.options.file_bodies_max);

    if (slot.file) |handle| {
        socket.close_file(handle);
        server.files_open -= 1;
    }

    if (slot.pieces) |pieces| {
        slot.pieces = null;
        pieces.release(pieces.context);
        server.files_open -= 1;
    }

    slot.file = null;
    slot.file_offset = 0;
    slot.file_left = 0;
}

/// Where there is no connection (an app made by `offline`): the file read whole, or every
/// piece made, into `arena` and set as the body, so `handle` returns what the wire would
/// have carried.
pub fn read_whole(response: *Response, arena: std.mem.Allocator) void {
    std.debug.assert(response.headers_len <= response_module.headers_max);

    const len = body_len(response) orelse return;

    std.debug.assert(response.body.len == 0);

    defer response_module.drop_file(response);

    if (response.status == .no_content or response.status == .not_modified) {
        return;
    }

    if (len > response_module.body_bytes_max) {
        return failed(response);
    }

    const buffer = arena.alloc(u8, @intCast(len)) catch return failed(response);
    var filled: u64 = 0;

    // Bounded by the length: every pass reads at least a byte, or stops.
    while (filled < len) {
        const rest = buffer[@intCast(filled)..];
        const got = whole_piece(response, rest, filled) orelse return failed(response);

        if (got == 0 or got > rest.len) {
            return failed(response);
        }

        filled += got;
    }

    response.body = buffer;
}

fn whole_piece(response: *const Response, buffer: []u8, filled: u64) ?u32 {
    std.debug.assert(buffer.len > 0);
    std.debug.assert(response.file != null or response.pieces != null);

    if (response.file) |file| {
        return socket.read_at(file.handle, buffer, file.offset + filled);
    }

    const pieces = response.pieces.?;
    const room = buffer[0..@min(buffer.len, std.math.maxInt(u32))];

    return pieces.fill(pieces.context, room);
}

fn failed(response: *Response) void {
    std.debug.assert(response.file != null or response.pieces != null);

    response.status = .internal_server_error;
    response.body = "";
}
