//! Work the loop drives instead of a thread (`Context.watch`): a handler hands over a work
//! with descriptors to read, such as the output pipes of a process it started, and its
//! request waits unread while the loop calls the work's `ready` each time one of them can be
//! read or has closed. The work reads what is there without waiting and says when it is done
//! with each; once it is done with all, the request is routed again with the work at hand
//! (`Context.worked`), as after `Context.after`. Nothing waits: not the loop, not a thread.
//!
//! The loop reads the descriptors whether the request is still there or not: a client that
//! went away leaves the work to end on its own, then it is released. At most `watches_max`
//! works are watched at once, each with at most `fds_max` descriptors.
const std = @import("std");
const builtin = @import("builtin");
const engine_module = @import("engine.zig");
const later = @import("later.zig");
const socket = @import("platform/socket.zig");

const Engine = engine_module.Engine;
const Slot = engine_module.Slot;
const Work = later.Work;

/// Works watched at once: each keeps its descriptors open.
pub const watches_max: u32 = 16;
/// Descriptors one work may have watched.
pub const fds_max: u32 = 2;
/// Marks a watched descriptor's events in the token's slot half; the bit under it says which.
pub const watch_flag: u32 = 1 << 30;
const which_shift: u5 = 29;

comptime {
    std.debug.assert(watch_flag > engine_module.connections_limit);
    std.debug.assert(@as(u32, 1) << which_shift > engine_module.connections_limit);
    std.debug.assert(fds_max == 2);
}

/// Where descriptors can be watched: not on Windows, whose poll takes only sockets.
pub const supported = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// The request on `slot` waits while the loop reads `fds` for `work`. `Busy` when
/// `watches_max` works are watched, or `later.works_max` wait, already, or the descriptors
/// cannot join the loop.
pub fn start(server: *Engine, slot: *Slot, work: *Work, fds: []const socket.Fd) error{Busy}!void {
    std.debug.assert(slot.state == .reading);
    std.debug.assert(work.ready != null and fds.len > 0 and fds.len <= fds_max);

    const table = &server.works;

    if (table.len == later.works_max or watched(table) == watches_max) {
        return error.Busy;
    }

    const index = server.slot_index(slot);
    var entry: later.Entry = .{
        .work = work,
        .stage = .watching,
        .index = index,
        .generation = slot.generation,
    };

    for (fds, 0..) |fd, which| {
        const marked = index | watch_flag | (@as(u32, @intCast(which)) << which_shift);

        server.loop.add_connection(fd, engine_module.token(marked, slot.generation)) catch {
            server.counters.event_errors_total += 1;
            forget_all(server, &entry);
            return error.Busy;
        };
        entry.fds[which] = fd;
        entry.open |= @as(u8, 1) << @intCast(which);
    }

    server.loop.direct(slot.fd, engine_module.token(index, slot.generation), .none) catch {
        server.counters.event_errors_total += 1;
        forget_all(server, &entry);
        return error.Busy;
    };

    work.done.store(false, .release);
    work.holders += 1;
    table.entries[table.len] = entry;
    table.len += 1;
    later.wait_unread(server, slot);
}

fn watched(table: *const later.Table) u32 {
    std.debug.assert(table.len <= later.works_max);

    var count: u32 = 0;

    for (table.entries[0..table.len]) |entry| {
        count += @intFromBool(entry.stage == .watching);
    }

    return count;
}

fn forget_all(server: *Engine, entry: *later.Entry) void {
    std.debug.assert(entry.stage == .watching);

    for (entry.fds, 0..) |fd, which| {
        if (entry.open & (@as(u8, 1) << @intCast(which)) != 0) {
            server.loop.forget(fd);
        }
    }

    entry.open = 0;
}

/// Whether an event's token is a watched descriptor's.
pub fn is_watched(marked: u32) bool {
    return marked & watch_flag != 0;
}

/// A watched descriptor can be read, or has closed: its work reads it. Its slot may have
/// closed, and been taken again, meanwhile: the entry is found by the slot and generation it
/// was handed over with.
pub fn service(server: *Engine, marked: u32, generation: u32) void {
    std.debug.assert(is_watched(marked));

    const which: u32 = (marked >> which_shift) & 1;
    const index = marked & ~(watch_flag | (@as(u32, 1) << which_shift));
    const table = &server.works;

    for (table.entries[0..table.len]) |*entry| {
        const same = entry.index == index and entry.generation == generation;

        if (!same or entry.stage != .watching) {
            continue;
        }

        const bit = @as(u8, 1) << @intCast(which);

        if (entry.open & bit == 0) {
            return;
        }

        const work = entry.work;

        std.debug.assert(work.ready != null);

        if (!work.ready.?(work, which)) {
            return;
        }

        // Closed by the work already: only the poll backend keeps a registration to drop.
        server.loop.forget(entry.fds[which]);
        entry.open &= ~bit;

        if (entry.open == 0) {
            work.done.store(true, .release);
            entry.stage = .ran;
        }

        return;
    }
}
