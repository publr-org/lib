//! Work a handler hands to a thread of its own while its request waits (`Context.after`):
//! what takes long on the processor alone, such as making a large image smaller. The
//! connection waits without being read, the loop goes on answering everyone else, and once
//! the work is done the request is routed again, from its first byte, with the work at hand
//! (`Context.worked`). A thread touches only its work: never the server, the request, or
//! anything the loop reads meanwhile.
//!
//! At most `threads_max` works run at once and `works_max` run or wait in all; past that a
//! handler is told `Busy`. While any is there the loop looks at them every `poll_ms`.
const std = @import("std");
const engine_module = @import("engine.zig");
const connection = @import("connection.zig");
const lending = @import("lending.zig");
const socket = @import("platform/socket.zig");

const Engine = engine_module.Engine;
const Slot = engine_module.Slot;

/// Works running at once: each may hold a large image in memory.
pub const threads_max: u32 = 2;
/// Works running or waiting for a thread, at most.
pub const works_max: u32 = 64;
/// How often the loop looks at the works while any is there.
pub const poll_ms: i32 = 4;

/// A piece of work, kept by the app inside a struct of its own (`@fieldParentPtr`).
pub const Work = struct {
    /// Runs on a thread of its own. It reaches only what the work holds.
    run: *const fn (work: *Work) void,
    /// Called on the loop once no one waits for the work: after the request it was made for
    /// has been answered again, or its connection has gone.
    release: *const fn (work: *Work) void,
    /// Works with the same key are one: a request handing over a work whose key one already
    /// handed over has waits for that one instead, and its own is released at once. Empty:
    /// none is the same as another.
    key: []const u8 = "",
    /// Set by the thread once `run` has returned.
    done: std.atomic.Value(bool) = .init(false),
    /// The requests waiting for it or routed again with it, on the loop only.
    holders: u32 = 0,
    /// For a work the loop drives instead of a thread (`Context.watch`): called on the loop
    /// whenever its descriptor `which` can be read, or has closed. True once the work is done
    /// with that descriptor and has closed it; the work is done once it is done with all.
    ready: ?*const fn (work: *Work, which: u32) bool = null,
};

/// `following`: waits for the work another entry runs, which has the same key. `pausing`:
/// no thread, the request only waits until `until_ms` (`Context.again_in`). `watching`: no
/// thread, the loop reads its descriptors for it (`watch.zig`).
pub const Stage = enum { waiting, running, ran, following, pausing, watching };

pub const Entry = struct {
    work: *Work,
    thread: ?std.Thread = null,
    stage: Stage = .waiting,
    /// The slot whose request waits, and its generation then.
    index: u32,
    generation: u32,
    /// When a pausing entry is done.
    until_ms: i64 = 0,
    /// While watching: the descriptors, and which of them are still watched (a bit each).
    fds: [2]socket.Fd = .{ socket.invalid, socket.invalid },
    open: u8 = 0,
};

/// The works of one engine, in the order they were handed over.
pub const Table = struct {
    entries: [works_max]Entry = undefined,
    len: u32 = 0,
    running: u32 = 0,
};

/// The request on `slot` waits for `work`: the slot is not read until it is done, and the
/// response being built is dropped. `Busy` when `works_max` are there already.
pub fn park(server: *Engine, slot: *Slot, work: *Work, pause_ms: ?u32) error{Busy}!void {
    std.debug.assert(slot.state == .reading);
    std.debug.assert(slot.worked == null or slot.worked != work);

    const table = &server.works;

    if (table.len == works_max) {
        return error.Busy;
    }

    const index = server.slot_index(slot);

    server.loop.direct(slot.fd, engine_module.token(index, slot.generation), .none) catch {
        server.counters.event_errors_total += 1;
        return error.Busy;
    };

    const same = if (pause_ms == null) same_key(table, work) else null;

    if (same == null) {
        work.done.store(false, .release);
    }

    table.entries[table.len] = .{
        .work = same orelse work,
        .stage = if (pause_ms != null) .pausing else if (same != null) .following else .waiting,
        .until_ms = if (pause_ms) |ms| engine_module.now_ms() + ms else 0,
        .index = index,
        .generation = slot.generation,
    };
    table.entries[table.len].work.holders += 1;
    table.len += 1;

    // Its own is not needed: the request waits for the one made already.
    if (same != null) {
        work.release(work);
    }

    wait_unread(server, slot);
    start_waiting(server);
}

/// The request on `slot` waits, unread, without its response buffer, until it is routed
/// again: counted once, when it is answered.
pub fn wait_unread(server: *Engine, slot: *Slot) void {
    std.debug.assert(slot.state == .reading);
    std.debug.assert(slot.served > 0);

    slot.served -= 1;
    server.counters.requests_total -= 1;
    slot.state = .working;
    slot.deadline_ms = std.math.maxInt(i64);
    // The response buffer goes back meanwhile; the request routed again takes one.
    lending.give_write(server, slot);
}

/// How long the loop may sleep: no longer than `poll_ms` while any work is there.
pub fn wait_cap_ms(server: *const Engine, timeout_ms: i32) i32 {
    std.debug.assert(timeout_ms >= 0);
    std.debug.assert(server.works.len <= works_max);

    if (server.works.len == 0) {
        return timeout_ms;
    }

    return @min(timeout_ms, poll_ms);
}

/// The works that are done go back to their requests, which are routed again, and the
/// waiting ones get the threads that came free.
pub fn collect(server: *Engine) void {
    const table = &server.works;

    std.debug.assert(table.len <= works_max);
    std.debug.assert(table.running <= threads_max);

    var at: u32 = 0;

    while (at < table.len) {
        const entry = table.entries[at];
        const finished = switch (entry.stage) {
            .waiting, .watching => false,
            .ran => true,
            .running, .following => entry.work.done.load(.acquire),
            .pausing => paused(entry),
        };

        if (!finished) {
            at += 1;
            continue;
        }

        if (entry.thread) |thread| {
            thread.join();
            table.running -= 1;
        }

        const rest = table.entries[at + 1 .. table.len];

        std.mem.copyForwards(Entry, table.entries[at .. table.len - 1], rest);
        table.len -= 1;
        give_back(server, entry);
    }

    start_waiting(server);
}

/// Every work's thread is waited for, and every work released: the engine is going.
pub fn deinit(server: *Engine) void {
    const table = &server.works;

    std.debug.assert(table.len <= works_max);
    std.debug.assert(table.running <= threads_max);

    for (table.entries[0..table.len]) |entry| {
        if (entry.thread) |thread| {
            thread.join();
        }
    }

    for (table.entries[0..table.len]) |entry| {
        drop(entry.work);
    }

    table.len = 0;
    table.running = 0;

    for (server.slots) |*slot| {
        release_worked(slot);
    }
}

/// The work the request was routed again with is released once it has been answered, or
/// once its connection goes.
pub fn release_worked(slot: *Slot) void {
    const work = slot.worked orelse return;

    std.debug.assert(work.done.load(.acquire));
    std.debug.assert(@intFromPtr(work.release) != 0);

    slot.worked = null;
    drop(work);
}

/// One fewer waits for the work: released once none does.
fn drop(work: *Work) void {
    std.debug.assert(work.holders > 0);
    std.debug.assert(@intFromPtr(work.release) != 0);

    work.holders -= 1;

    if (work.holders == 0) {
        work.release(work);
    }
}

/// The work handed over already with the same key as `work`, when there is one.
fn same_key(table: *const Table, work: *const Work) ?*Work {
    std.debug.assert(table.len <= works_max);
    std.debug.assert(work.holders == 0);

    if (work.key.len == 0) {
        return null;
    }

    for (table.entries[0..table.len]) |entry| {
        if (std.mem.eql(u8, entry.work.key, work.key)) {
            return entry.work;
        }
    }

    return null;
}

fn start_waiting(server: *Engine) void {
    const table = &server.works;

    std.debug.assert(table.running <= threads_max);
    std.debug.assert(table.len <= works_max);

    for (table.entries[0..table.len]) |*entry| {
        if (table.running == threads_max) {
            return;
        }

        if (entry.stage != .waiting) {
            continue;
        }

        entry.stage = .running;
        entry.thread = std.Thread.spawn(.{}, run_work, .{entry.work}) catch {
            // No thread to be had: it runs here, the loop waiting, rather than not at all.
            run_work(entry.work);
            entry.stage = .ran;
            continue;
        };
        table.running += 1;
    }
}

/// Whether a pausing entry has waited its time: its work is then done.
fn paused(entry: Entry) bool {
    std.debug.assert(entry.stage == .pausing);
    std.debug.assert(entry.until_ms > 0);

    if (engine_module.now_ms() < entry.until_ms) {
        return false;
    }

    entry.work.done.store(true, .release);

    return true;
}

fn run_work(work: *Work) void {
    std.debug.assert(!work.done.load(.acquire));
    std.debug.assert(@intFromPtr(work.run) != 0);

    work.run(work);
    work.done.store(true, .release);
}

/// The request waiting for the work is routed again, the work at hand; when it went away
/// meanwhile, the work is only released.
fn give_back(server: *Engine, entry: Entry) void {
    std.debug.assert(entry.index < server.slots.len);
    std.debug.assert(entry.work.done.load(.acquire));

    const slot = &server.slots[entry.index];

    if (slot.state != .working or slot.generation != entry.generation) {
        return drop(entry.work);
    }

    slot.worked = entry.work;
    slot.state = .reading;
    slot.deadline_ms = engine_module.now_ms() + server.options.request_timeout_ms;

    const token = engine_module.token(entry.index, slot.generation);

    server.loop.direct(slot.fd, token, .read) catch {
        server.counters.event_errors_total += 1;
        return connection.close_slot(server, slot);
    };

    connection.process_requests(server, slot);
}
