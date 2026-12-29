//! The engine: a fixed-capacity, single-threaded HTTP/1.1 event loop over kqueue/epoll
//! readiness. Non-generic and routing-agnostic — parsing, framing, slots, timeouts,
//! shutdown, and extension plumbing live here, while routing and handler invocation
//! live in the comptime layer (server.zig), which reaches back in through the single
//! `on_request` hook.
//!
//! A handler never touches the engine: `ctx.counters` and `ctx.options` point into
//! it, and that is all a handler needs. An extension taking over a connection
//! (extensions/websocket.zig) works with `Slot`, `Extension`, `slot_index`, and
//! `extension_index`. Nothing here is called directly by an app — `http.Server(...)`
//! wraps it — and none of it is public outside this library.
//!
//! All memory is allocated once at init: one slot per connection with static read/write
//! buffers, one shared handler arena (dispatch is synchronous, so responses never outlive
//! the serialization that follows), an O(1) free-slot stack, a pending list for slots
//! whose pipelined requests exceeded their fairness budget, and the state of every
//! registered extension. The hot path (request in, response out) performs zero
//! event-interest syscalls: write interest is enabled only when a response hits a short
//! write, and disabled once it drains.
const std = @import("std");
const event = @import("platform/event.zig");
const socket = @import("platform/socket.zig");
const request_module = @import("http/request.zig");
const connection = @import("connection.zig");
const arena_trace = @import("arena_trace.zig");
const pool_module = @import("pool.zig");
const lending = @import("lending.zig");
const later = @import("later.zig");
const relay = @import("relay.zig");
const watch = @import("watch.zig");

pub const connections_limit: u32 = 1 << 18;
/// After this many requests on one keep-alive connection the engine answers the next
/// one with `Connection: close` — a cheap guard against a client holding a slot
/// forever, not a throughput limit.
pub const requests_per_connection_max: u32 = 100_000;

const accept_batch: u32 = 64;
/// Most pipelined requests served from one connection in one `tick`; anything past
/// it waits on the pending list until the next tick, so one eager client cannot
/// starve the rest.
pub const pipeline_batch: u32 = 16;
const events_max: u32 = 256;
const arena_bytes_min: u32 = 256 << 10;
const backlog_min: u31 = 128;
const backlog_max: u31 = 4096;
const scan_interval_ms: u32 = 500;
const fd_margin: u32 = 64;
/// Descriptors of works the loop reads for (`watch.zig`): process output pipes, say.
const watched_fds: u32 = watch.fds_max * watch.watches_max;

/// Debug builds serve this machine only; release builds serve all interfaces.
const address_default: [4]u8 = if (@import("builtin").mode == .debug)
    .{ 127, 0, 0, 1 }
else
    .{ 0, 0, 0, 0 };

/// The single configuration surface: the same struct whether filled from code, from a
/// .zon config file (which parses directly into it), or from CLI flags. Buffer sizes,
/// backlog, and event-loop internals are derived from these, never set directly.
pub const Options = struct {
    /// The default bind is decided at compile time by the build mode: a Debug build is
    /// a dev build and binds 127.0.0.1 (private to the machine, no firewall prompts);
    /// a release build is a deployment artifact and binds 0.0.0.0 (reachable out of
    /// the box, the nginx convention). `--address` overrides either way, and the
    /// startup banner always prints what was bound.
    address: [4]u8 = address_default,
    /// TCP port to listen on. `0` asks the kernel for an ephemeral port, which is
    /// how this library's own tests avoid colliding.
    port: u16 = 8080,
    /// Connections open at once, each a slot allocated up front. A slot owns no buffers:
    /// it borrows them from the pools below while it reads or sends, so an idle
    /// keep-alive connection costs only its slot. When every slot is taken the listener
    /// is not read until one frees, and new connections wait in the kernel's queue
    /// (counted in `Counters.paused_total`). Also sizes the listen backlog and the
    /// open-file limit `init` asks the OS for.
    connections_max: u32 = 4096,
    /// Caps one request, head plus body. A head is read into a head buffer of
    /// `request_module.head_bytes_max`; a request whose head exceeds it gets 431. A
    /// body that does not fit beside its head is moved into a body buffer of this size;
    /// one whose declared length would exceed it gets 413.
    request_bytes_max: u32 = 16 << 10,
    /// Caps one serialized response, headers plus body: the size of a response buffer. A
    /// handler response that does not fit becomes a 500.
    response_bytes_max: u32 = 32 << 10,
    /// Body buffers, for requests whose body does not fit beside its head, being read at
    /// once. A request that needs one while all are lent waits, unread, until one is
    /// given back. None are made when `request_bytes_max` fits in a head buffer.
    bodies_max: u32 = 4,
    /// Response buffers: responses being built and sent at once. Most are sent the moment
    /// they are built and their buffer is back before the next request; only those whose
    /// reader is slow keep one. A request ready while all are lent waits, unanswered, until
    /// one is given back.
    responses_max: u32 = 64,
    /// Response bodies sent from a file (`Response.send_file`), made in pieces
    /// (`send_pieces`) or relayed from another server (`Context.relay`) at once, each
    /// keeping its file or socket open (a body in pieces may hold one too) and a head
    /// buffer, never a response buffer. A response with one past it is answered 503
    /// instead, counted in `Counters.files_refused_total`, so open files stay under what
    /// `files_needed` asks of the OS.
    file_bodies_max: u32 = 64,
    /// The per-request arena; 0 for twice `response_bytes_max`. One buffer serves every
    /// slot, as dispatch runs one request at a time.
    arena_bytes: u32 = 0,
    /// How long a keep-alive connection may sit with no request in progress
    /// before the engine closes it. Counted in `Counters.timed_out_total`.
    idle_timeout_ms: u32 = 15_000,
    /// Deadline for one request to arrive in full and its response to drain:
    /// armed when the first byte of a request lands, re-armed when the response
    /// starts writing. A slow-loris sender or a stalled reader is closed when it
    /// expires.
    request_timeout_ms: u32 = 30_000,
    /// After `stop` (or a shutdown signal), how long in-flight responses get to
    /// finish before the engine stops regardless.
    shutdown_timeout_ms: u32 = 5_000,
};

/// User-space memory `init` will reserve up front — the slots, the pools and the handler
/// arena — for the CLI's startup banner. What becomes resident is what was in use at the
/// busiest moment, as pools lend their most recently returned buffers first.
pub fn memory_bytes(options: *const Options) u64 {
    const connections: u64 = options.connections_max;
    const slots = connections * (@sizeOf(Slot) + @sizeOf(u32) + 2 * @sizeOf(u64));
    const heads = connections * 2 * (request_module.head_bytes_max + @sizeOf(u32));
    const bodies = @as(u64, bodies_count(options)) * options.request_bytes_max;
    const responses = @as(u64, options.responses_max) * options.response_bytes_max;

    return slots + heads + bodies + responses + arena_bytes(options);
}

/// Body buffers made: none when every request fits in a head buffer.
pub fn bodies_count(options: *const Options) u32 {
    std.debug.assert(options.bodies_max <= connections_limit);

    if (options.request_bytes_max <= request_module.head_bytes_max) {
        return 0;
    }

    return options.bodies_max;
}

/// `options` with as many connections as the open-file hard limit allows, when it allows fewer
/// than asked: a process started with a low limit (PID 1 in a small VM gets 4096) serves fewer
/// connections rather than not at all. `engine.options.connections_max` says how many.
pub fn fitted_to_files(files_max: u64, options: Options) Error!Options {
    std.debug.assert(options.connections_max > 0);
    std.debug.assert(files_max > 0);

    if (files_needed(&options) <= files_max) {
        return options;
    }

    const kept: u64 = @as(u64, fd_margin) + options.file_bodies_max + watched_fds;

    if (files_max <= kept + 1) {
        return error.FileLimitTooLow;
    }

    var fitted = options;

    fitted.connections_max = @intCast(@min(files_max - kept, connections_limit));

    std.debug.assert(files_needed(&fitted) <= files_max);

    return fitted;
}

/// Open-file descriptors the server needs: one per connection slot, one per body sent from a
/// file or relayed (`file_bodies_max`), the descriptors of works the loop reads for, plus a
/// fixed margin for the listener, the event queue, and the application's own files. `init`
/// raises the process's soft limit to this; the CLI banner prints it.
pub fn files_needed(options: *const Options) u64 {
    return @as(u64, options.connections_max) + options.file_bodies_max + fd_margin +
        watched_fds;
}

/// A slot buffer or the arena: reserved, not written. The generic `alloc` fills new memory
/// with `undefined`, which safe builds write out byte by byte, so every buffer would be
/// resident from startup whether a connection ever used it or not. The raw path leaves
/// the pages untouched until the first request lands in them; `memory_bytes` is then
/// the ceiling, and what is resident is what has been used.
fn reserve(gpa: std.mem.Allocator, len: usize) error{OutOfMemory}![]u8 {
    const ptr = gpa.rawAlloc(len, buffer_alignment, @returnAddress()) orelse
        return error.OutOfMemory;
    return ptr[0..len];
}

fn release(gpa: std.mem.Allocator, memory: []u8) void {
    gpa.rawFree(memory, buffer_alignment, @returnAddress());
}

const buffer_alignment: std.mem.Alignment = .@"16";

const pool_memory: pool_module.Memory = .{
    .reserve = &reserve,
    .release = &release,
};

/// Handler scratch arena: enough to build a response body before serialization, never
/// less than a fixed floor so small response caps do not starve handlers.
pub fn arena_bytes(options: *const Options) u32 {
    if (options.arena_bytes > 0) {
        return @max(arena_bytes_min, options.arena_bytes);
    }

    return @max(arena_bytes_min, std.math.mul(u32, options.response_bytes_max, 2) catch
        std.math.maxInt(u32));
}

/// Listen backlog follows capacity within kernel-realistic bounds.
pub fn backlog(options: *const Options) u31 {
    const clamped = std.math.clamp(options.connections_max, backlog_min, backlog_max);
    return @intCast(clamped);
}

/// Always-on tallies the engine records as it serves — pure integer increments on
/// paths that just did a syscall, so effectively free. Handlers read them as
/// `ctx.counters`, embedders as `app.engine.counters`; the CLI prints them as the
/// exit summary. They never touch the wire unless a handler serves them.
///
/// The `/stats` endpoint, in full:
///
/// ```zig
/// fn stats(req: *http.Request, res: *http.Response, ctx: *App.Context) !void {
///     _ = req;
///     try res.json(.ok, .{ .server = ctx.counters.*, .pid = http.process.id() });
/// }
/// ```
pub const Counters = struct {
    /// Connections accepted into a slot over the server's life.
    accepted_total: u64 = 0,
    /// Times every slot was taken and the listener stopped being read: the connections
    /// that arrived meanwhile waited in the kernel's queue until a slot freed.
    paused_total: u64 = 0,
    /// Requests that waited for a body or response buffer to be given back.
    waited_total: u64 = 0,
    /// Connections closed by `idle_timeout_ms` or `request_timeout_ms` expiring.
    timed_out_total: u64 = 0,
    /// Complete requests handed to the router, pipelined ones included.
    requests_total: u64 = 0,
    /// Bytes received from clients, HTTP and WebSocket alike.
    bytes_read_total: u64 = 0,
    /// Bytes sent to clients, HTTP and WebSocket alike.
    bytes_written_total: u64 = 0,
    /// `accept()` calls that failed — typically the process at its open-file
    /// limit, which `connections_max` is meant to keep under the hard limit.
    accept_errors_total: u64 = 0,
    /// Event-interest registrations that failed; each one cost a connection.
    event_errors_total: u64 = 0,
    /// Responses refused with 503 because `Options.file_bodies_max` bodies were being sent
    /// from files or made in pieces already.
    files_refused_total: u64 = 0,
    /// Connections open right now.
    active: u32 = 0,
    /// The highest `active` has been.
    active_peak: u32 = 0,
};

/// Everything `init`, `listen`, `tick`, `bound_port`, and `enable_shutdown_signals`
/// can fail with. Spelled out rather than merged from the platform layer so the set
/// is the contract, not an accident of whatever the OS binding happens to define:
/// every member below is one the engine genuinely returns.
///
/// Per-connection failures (a peer resetting, a full kernel buffer) are not here —
/// the engine absorbs those on the spot, closing the slot or waiting for
/// writability, and counts them in `Counters`.
pub const Error = error{
    /// An option is out of range: see the bounds in `init`. Checked at run time
    /// in every build mode, since an embedder may fill `Options` from input.
    InvalidOptions,
    /// `socket()` itself refused: the kernel would not hand out a TCP socket.
    SocketFailed,
    /// `bind()` failed for a reason other than the port being taken — an address
    /// this host does not own, or a privileged port without the rights for it.
    BindFailed,
    /// `listen()` failed after a successful bind.
    ListenFailed,
    /// Another process already holds the port. The CLI reports this one by name
    /// with the port number.
    AddressInUse,
    /// Opening a descriptor hit the process's open-file limit. `init` raises the
    /// soft limit toward what `Options.files_needed` asks for first, so this means
    /// the hard limit is lower than that.
    FileLimitReached,
    /// The open-file limit cannot be raised to what the connections need, or the hard limit
    /// is too low for even one connection beside the server's own files. Below the hard
    /// limit, `init` serves fewer connections instead (`fitted_to_files`). The CLI reports
    /// this one by name with the number needed.
    FileLimitTooLow,
    /// The kernel refused to create the readiness queue (kqueue/epoll), or the
    /// shutdown-signal registration failed.
    EventInitFailed,
    /// Registering or changing interest on a descriptor failed. From `init`, the
    /// listener could not be registered.
    EventChangeFailed,
    /// The readiness wait itself failed, from `tick` (and so from `listen`). Not
    /// the same as an error on one connection, which is handled per slot.
    EventWaitFailed,
    /// `init` could not allocate the slot pool, buffers, or an extension's state.
    OutOfMemory,
    /// A syscall failed in a way the platform layer has no specific name for.
    Unexpected,
};

/// Where the engine is in its life. Read it as `app.engine.phase` when driving
/// `tick` by hand, to know when to stop.
pub const Phase = enum {
    /// Accepting and serving.
    running,
    /// `stop` (or a shutdown signal) has been seen: the listener is closed, idle
    /// connections are gone, in-flight responses finish, and the next `tick` after
    /// the last one drains — or after `shutdown_timeout_ms` — moves to `stopped`.
    draining,
    /// Done; `listen` has returned and `tick` must not be called again.
    stopped,
};

/// `.working`: the request waits for work on a thread of its own (`later.zig`), not read.
/// `.relaying`: its answer comes from another server, passed on as it arrives (`relay.zig`).
const State = enum { free, reading, streaming, writing, upgraded, working, relaying };

/// One connection's state from accept to close — the engine-side record an extension
/// works with after taking the connection over. Slots are preallocated, one per
/// `Options.connections_max`, and recycled through the free stack with a bumped
/// `generation` each time. Handlers see one as `ctx.slot` but have no reason to
/// touch it.
pub const Slot = struct {
    /// The connection's descriptor; `socket.invalid` while the slot is free.
    fd: socket.Fd = socket.invalid,
    /// Where the connection is in its life. `.upgraded` hands its events to the
    /// extension in `owner` instead of the HTTP pipeline.
    state: State = .free,
    /// Bumped on every close and packed into the event token, so a readiness
    /// event for a connection that was closed and the slot reused is ignored.
    generation: u32 = 0,
    /// What the connection reads into: a head or body buffer lent while there is input
    /// in it, empty otherwise (`lending.zig`).
    read_buffer: []u8 = &.{},
    /// Which pool `read_buffer` came from.
    read_held: lending.Held = .none,
    /// Bytes of `read_buffer` holding input not yet consumed.
    read_len: u32 = 0,
    /// What the connection writes from: a response buffer lent while a response is built
    /// and sent, `error_text` for an error, a head buffer once upgraded; empty otherwise.
    write_buffer: []u8 = &.{},
    /// Which pool `write_buffer` came from.
    write_held: lending.Held = .none,
    /// The buffer this connection waits for, not being read meanwhile.
    waiting: lending.Waiting = .none,
    /// Room for an error response, so an error never waits for a buffer.
    error_text: [lending.error_text_bytes]u8 = undefined,
    /// Bytes of `write_buffer` queued for sending.
    write_len: u32 = 0,
    /// Bytes of the queued `write_len` already on the wire; a write is in flight
    /// while this is less than `write_len`.
    write_pos: u32 = 0,
    /// Whether the connection stays open once the current response has drained.
    keep_alive: bool = true,
    /// The peer half-closed: whatever is buffered is all there will ever be.
    peer_closed: bool = false,
    /// The IPv4 address of the connection's other end, when the platform tells it.
    peer: ?[4]u8 = null,
    /// On the pending list — pipelined requests are waiting past this tick's
    /// fairness budget (`pipeline_batch`).
    pending: bool = false,
    /// An extension has queued its switching response; once it drains, `state`
    /// becomes `.upgraded` and the owner's `on_upgraded` fires.
    upgrading: bool = false,
    /// Registration index of the extension that owns this connection while
    /// `upgrading` or `.upgraded`; obtained with `Engine.extension_index`.
    owner: u32 = 0,
    /// Monotonic time at which the active timeout expires. Once upgraded it is
    /// armed with `idle_timeout_ms` and the owning extension re-arms it as traffic
    /// arrives; on expiry the extension's `on_expired` decides (or, absent one,
    /// the slot is closed like any idle keep-alive connection).
    deadline_ms: i64 = 0,
    /// Requests served on this connection, against `requests_per_connection_max`.
    served: u32 = 0,
    /// While `.streaming`: body bytes still to come.
    body_left: u64 = 0,
    /// While `.streaming`: the app layer's route and the stream's own state.
    stream: ?*const anyopaque = null,
    stream_state: ?*anyopaque = null,
    /// While a streamed route opens: the middleware runs before the body is read.
    stream_opening: bool = false,
    /// Set by a middleware while a stream opens (`Context.whole_body`): the stream is
    /// dropped, and the request is read whole and routed as any other.
    whole_body: bool = false,
    /// While a response's body is sent from a file (`Response.send_file`): the file, until
    /// the body has drained or the connection closes.
    file: ?std.Io.File.Handle = null,
    /// Where in `file` the body's next piece is read from.
    file_offset: u64 = 0,
    /// Bytes of the body still to read from `file`, or to make from `pieces`.
    file_left: u64 = 0,
    /// While a response's body is made a piece at a time (`Response.send_pieces`): what
    /// makes them, until the body has drained or the connection closes.
    pieces: ?@import("http/response.zig").PieceBody = null,
    /// While a request is routed again once its work is done: the work (`Context.worked`).
    worked: ?*later.Work = null,
    /// While the response is relayed from another server (`Context.relay`): its socket and
    /// how far the exchange is.
    relayed: relay.Relayed = .{},
};

/// What the app layer does with a request whose head is in, before its body: a streamed
/// route takes the body as it arrives (see `Router.Stream`).
pub const StreamHooks = struct {
    /// `none`: not a streamed route, buffer it as usual; `streaming`: the slot now
    /// streams; `answered`: refused, a response is on its way and the connection closes.
    head: *const fn (server: *Engine, slot: *Slot, request: *const request_module.Request) HeadAnswer,
    /// A piece of the body; false when the stream failed (it has been aborted).
    data: *const fn (server: *Engine, slot: *Slot, bytes: []const u8) bool,
    /// The whole body is in: answer, and start writing.
    end: *const fn (server: *Engine, slot: *Slot) void,
    /// The connection is going before the body ended.
    abort: *const fn (server: *Engine, slot: *Slot) void,
};

pub const HeadAnswer = enum { none, streaming, answered };

/// The app layer's answer to a request whose head is over the limits (431): given the slot,
/// whose read buffer holds the head as far as it was read, it starts writing a response of
/// its own and returns true, or returns false and the 431 goes out.
pub const HeadTooLarge = *const fn (server: *Engine, slot: *Slot) bool;

/// Most extensions one server can register.
const extensions_max: u32 = 8;

/// The engine-side contract an extension module implements (src/extensions/ holds the
/// implementations; server.zig collects these vtables from the comptime extension set).
/// The engine owns extension state: `init` is called once with the connection count,
/// `deinit` on engine deinit, and the app layer hands handlers a typed pointer to the
/// state via the context.
///
/// The optional hooks are for extensions that take over connections. A takeover starts
/// inside an ordinary route handler: the extension queues its switching response
/// directly on the slot with `slot.upgrading` and `slot.owner` set, and once that
/// response drains the slot moves to `.upgraded`, `on_upgraded` fires, and the slot's
/// events go to `on_readable`/`on_writable` instead of the HTTP pipeline. An
/// `.upgraded` slot is still covered by the timeout scan: its deadline starts at
/// `idle_timeout_ms` past the upgrade, the extension re-arms `slot.deadline_ms` as it
/// sees traffic, and when it expires `on_expired` fires — so a peer that goes silent
/// cannot hold a slot forever, whatever protocol it upgraded to.
pub const Extension = struct {
    /// Allocates the extension's per-server state, sized for `connections_max`
    /// connections. The returned pointer is what handlers see as
    /// `ctx.extensions.<name>`, cast back to the extension's `State`.
    init: *const fn (gpa: std.mem.Allocator, connections_max: u32) error{OutOfMemory}!*anyopaque,
    /// Frees what `init` allocated; called from `Engine.deinit`.
    deinit: *const fn (gpa: std.mem.Allocator, context: *anyopaque) void,
    /// Fires once the takeover's switching response has fully drained and the
    /// slot is `.upgraded`. Sending is safe from here on.
    on_upgraded: ?*const fn (server: *Engine, slot: *Slot) void = null,
    /// The connection is readable, or the peer closed. The extension drains the
    /// socket into `slot.read_buffer` itself.
    on_readable: ?*const fn (server: *Engine, slot: *Slot) void = null,
    /// The connection became writable after a short write; resume sending from
    /// `slot.write_pos`.
    on_writable: ?*const fn (server: *Engine, slot: *Slot) void = null,
    /// The upgraded slot's `deadline_ms` passed. The extension either re-arms the
    /// deadline (after probing the peer, say) or closes the slot; an extension
    /// without this hook has its silent connections closed by the engine,
    /// counted in `Counters.timed_out_total`.
    on_expired: ?*const fn (server: *Engine, slot: *Slot) void = null,
};

const Registered = struct {
    extension: *const Extension,
    context: *anyopaque,
};

/// The app layer's entry point for a complete, framed request: build the context,
/// route, serialize the response, and start writing (see server.zig's request shim).
const OnRequest = *const fn (server: *Engine, slot: *Slot, request: *const request_module.Request) void;

/// The running server: listener, event loop, slot pool, counters, and the registered
/// extensions. An `App` holds one; handlers get `ctx.counters` and `ctx.options`
/// pointing into it and nothing more. Every other field is loop state that the
/// connection machine and extensions mutate.
pub const Engine = struct {
    /// The allocator `init` took everything from and `deinit` returns it to.
    gpa: std.mem.Allocator,
    /// The configuration this engine was built with, unchanged since `init`.
    options: Options,
    /// The listening socket; closed at the start of draining.
    listener: socket.Fd,
    /// The readiness backend: kqueue, epoll, or poll.
    loop: event.Loop,
    /// One slot per `Options.connections_max`, indexed by the low half of an
    /// event token.
    slots: []Slot,
    /// Head buffers, two for every slot: one to read into, and once upgraded one to write
    /// from, so a slot never waits for one.
    heads: pool_module.Pool,
    /// Body buffers of `request_bytes_max`, for bodies that do not fit beside their head.
    bodies: pool_module.Pool,
    /// Response buffers of `response_bytes_max`, lent while a response is built and sent.
    responses: pool_module.Pool,
    /// Slots with a request in, waiting for a response buffer.
    waiting_responses: lending.Waiters,
    /// Slots with a head in, waiting for a body buffer.
    waiting_bodies: lending.Waiters,
    /// Whether the listener is read: false while every slot is taken.
    accepting: bool = true,
    /// The per-request scratch arena handed to handlers as `ctx.arena`, reset for
    /// every request. Dispatch is synchronous, so one buffer serves all slots.
    arena_buffer: []u8,
    /// Where the arena's call sites are counted, in Debug builds (`arena_trace.zig`).
    arena_sites: arena_trace.Sites,
    /// Indices of free slots, used as a stack: `free_stack[0..free_count]`.
    free_stack: []u32,
    /// Live entries of `free_stack`; `slots.len - free_count` is `active`.
    free_count: u32,
    /// Slots with pipelined requests waiting past this tick's fairness budget.
    pending_total: u32 = 0,
    /// Bodies being sent from a file, made in pieces or relayed right now, at most
    /// `options.file_bodies_max`.
    files_open: u32 = 0,
    /// Work handed to threads while requests wait for it (`later.zig`).
    works: later.Table = .{},
    /// The always-on tallies; see `Counters`.
    counters: Counters = .{},
    /// Running, draining, or stopped; see `Phase`.
    phase: Phase = .running,
    /// When the timeout scan next runs over every slot.
    next_scan_ms: i64 = 0,
    /// When draining stops waiting for in-flight responses.
    shutdown_deadline_ms: i64 = 0,
    /// The app layer's request entry point — server.zig's shim.
    on_request: OnRequest,
    /// The app layer's streamed routes, set by server.zig after init.
    stream_hooks: ?*const StreamHooks = null,
    /// The app layer's answer to a head over the limits, set by server.zig after init.
    head_too_large: ?HeadTooLarge = null,
    /// The extensions registered at init, in declaration order, with their state.
    registered: [extensions_max]Registered = undefined,
    /// How many of `registered` are live.
    registered_len: u32 = 0,

    /// Binds and listens on `options.address:port`, preallocates every slot and
    /// buffer, creates the event loop, and initializes each extension. The app
    /// layer calls this from `App.init`; `on_request` is its request shim.
    ///
    /// Fails with any member of `Error`. On failure everything allocated so far
    /// is released, so there is nothing to deinit. Asserts the options are sane:
    /// at least one slot, a read buffer that can hold a maximal head, timeouts
    /// longer than the scan interval.
    pub fn init(
        gpa: std.mem.Allocator,
        vtables: []const *const Extension,
        on_request: OnRequest,
        wanted: Options,
    ) Error!Engine {
        std.debug.assert(vtables.len <= extensions_max);
        if (wanted.connections_max == 0 or wanted.connections_max > connections_limit) return error.InvalidOptions;
        const options = try fitted_to_files(socket.file_limit_max(), wanted);
        if (options.responses_max == 0) return error.InvalidOptions;
        const bodies_needed = options.request_bytes_max > request_module.head_bytes_max;
        if (bodies_needed and bodies_count(&options) == 0) return error.InvalidOptions;
        if (options.request_bytes_max < request_module.head_bytes_max) return error.InvalidOptions;
        if (options.response_bytes_max < 1 << 10) return error.InvalidOptions;
        if (options.idle_timeout_ms < 2 * scan_interval_ms) return error.InvalidOptions;
        if (options.request_timeout_ms < 2 * scan_interval_ms) return error.InvalidOptions;

        try socket.ensure_file_limit(files_needed(&options));

        const listener = try socket.listen_tcp(options.address, options.port, backlog(&options));
        errdefer socket.close(listener);

        // A relayed answer's other server is one more socket in the loop, among the file
        // bodies; a watched work's descriptors more again.
        const registrations = options.connections_max + options.file_bodies_max +
            2 * watch.watches_max + 4;
        var loop = try event.Loop.init(gpa, events_max, registrations);
        errdefer loop.deinit();

        try loop.add_listener(listener);

        const slots = gpa.alloc(Slot, options.connections_max) catch return error.OutOfMemory;
        errdefer gpa.free(slots);

        const heads_count = std.math.mul(u32, options.connections_max, 2) catch
            return error.InvalidOptions;
        const head_bytes = request_module.head_bytes_max;
        var heads = try pool_module.Pool.init(gpa, heads_count, head_bytes, pool_memory);
        errdefer heads.deinit(gpa, pool_memory);

        var bodies = try pool_module.Pool.init(
            gpa,
            bodies_count(&options),
            options.request_bytes_max,
            pool_memory,
        );
        errdefer bodies.deinit(gpa, pool_memory);

        var responses = try pool_module.Pool.init(
            gpa,
            options.responses_max,
            options.response_bytes_max,
            pool_memory,
        );
        errdefer responses.deinit(gpa, pool_memory);

        const waiting_tokens = gpa.alloc(u64, 2 * @as(usize, options.connections_max)) catch
            return error.OutOfMemory;
        errdefer gpa.free(waiting_tokens);

        const arena_buffer = try reserve(gpa, arena_bytes(&options));
        errdefer release(gpa, arena_buffer);

        const arena_sites = try arena_trace.Sites.init(gpa);
        errdefer arena_sites.deinit(gpa);

        const free_stack = gpa.alloc(u32, options.connections_max) catch return error.OutOfMemory;
        errdefer gpa.free(free_stack);

        for (slots, 0..) |*slot, index| {
            slot.* = .{};
            free_stack[index] = @intCast(options.connections_max - 1 - index);
        }

        std.debug.assert(slots.len == options.connections_max);

        var registered: [extensions_max]Registered = undefined;
        var registered_len: u32 = 0;
        errdefer for (registered[0..registered_len]) |entry| {
            entry.extension.deinit(gpa, entry.context);
        };

        for (vtables) |extension| {
            const context = try extension.init(gpa, options.connections_max);
            registered[registered_len] = .{
                .extension = extension,
                .context = context,
            };
            registered_len += 1;
        }

        return .{
            .gpa = gpa,
            .options = options,
            .listener = listener,
            .loop = loop,
            .slots = slots,
            .heads = heads,
            .bodies = bodies,
            .responses = responses,
            .waiting_responses = .{
                .tokens = waiting_tokens[0..options.connections_max],
            },
            .waiting_bodies = .{
                .tokens = waiting_tokens[options.connections_max..],
            },
            .arena_buffer = arena_buffer,
            .arena_sites = arena_sites,
            .free_stack = free_stack,
            .free_count = options.connections_max,
            .next_scan_ms = now_ms() + scan_interval_ms,
            .on_request = on_request,
            .registered = registered,
            .registered_len = registered_len,
        };
    }

    /// Closes every open connection and the listener, frees every extension's
    /// state, and poisons the value. Connections still open are dropped without a
    /// response; `stop` first and drain if that matters.
    pub fn deinit(server: *Engine) void {
        later.deinit(server);

        for (server.slots) |*slot| {
            if (slot.state != .free) {
                socket.close(slot.fd);
            }

            if (slot.relayed.origin != socket.invalid) {
                socket.close(slot.relayed.origin);
            }
        }

        if (server.phase == .running) {
            socket.close(server.listener);
        }

        for (server.registered[0..server.registered_len]) |entry| {
            entry.extension.deinit(server.gpa, entry.context);
        }

        server.loop.deinit();
        server.gpa.free(server.free_stack);
        server.arena_sites.deinit(server.gpa);
        release(server.gpa, server.arena_buffer);
        server.gpa.free(server.waiting_responses.tokens.ptr[0 .. 2 * server.slots.len]);
        server.responses.deinit(server.gpa, pool_memory);
        server.bodies.deinit(server.gpa, pool_memory);
        server.heads.deinit(server.gpa, pool_memory);
        server.gpa.free(server.slots);
        server.* = undefined;
    }

    /// The port the listener is actually bound to — the ephemeral one when
    /// `Options.port` was 0. Fails with `error.Unexpected` if the kernel will not
    /// report it.
    pub fn bound_port(server: *const Engine) Error!u16 {
        return socket.bound_port(server.listener);
    }

    /// Routes SIGINT and SIGTERM (Ctrl-C on Windows) into `stop`. Not installed
    /// unless asked: a library must not take over a process's signals uninvited.
    /// A second signal during the drain stops immediately. Fails with
    /// `error.EventInitFailed` if the signal source cannot be registered.
    pub fn enable_shutdown_signals(server: *Engine) Error!void {
        try server.loop.add_shutdown_signals();
    }

    /// Serves until `phase` is `.stopped` — `tick` in a loop. Returns only after a
    /// `stop` (or signal) and the drain that follows it. Fails as `tick` does.
    pub fn listen(server: *Engine) Error!void {
        std.debug.assert(server.phase == .running);

        while (server.phase != .stopped) try server.tick(scan_interval_ms);
    }

    /// Begins graceful shutdown: the listener closes, idle connections close, and
    /// in-flight responses drain until done or `shutdown_timeout_ms`. Calling it
    /// again while draining stops immediately.
    pub fn stop(server: *Engine) void {
        server.shutdown_begin();
    }

    /// One event-loop iteration: wait for readiness (at most `timeout_cap_ms`),
    /// service every ready slot, accept new connections, run the timeout scan
    /// when due, and advance the drain. `listen` is this in a loop.
    ///
    /// Call it directly to interleave the server with other work, or to drive
    /// tests:
    ///
    /// ```zig
    /// while (app.engine.phase != .stopped) {
    ///     try app.tick(20);
    ///     do_other_work();
    /// }
    /// ```
    ///
    /// Fails with `error.EventWaitFailed` if the readiness wait itself fails. A
    /// failure on one connection never propagates; it closes that slot.
    pub fn tick(server: *Engine, timeout_cap_ms: i32) Error!void {
        std.debug.assert(server.phase != .stopped);
        std.debug.assert(server.free_count <= server.slots.len);
        std.debug.assert(timeout_cap_ms >= 0);

        const capped = @min(server.wait_timeout_ms(), timeout_cap_ms);
        const timeout = later.wait_cap_ms(server, capped);
        const events = try server.loop.wait(timeout);
        var listener_ready = false;

        for (events) |item| {
            if (item.token == event.token_signal) {
                server.shutdown_begin();
            } else if (item.token == event.token_listener) {
                listener_ready = true;
            } else {
                server.dispatch(item);
            }
        }

        later.collect(server);
        server.service_pending();

        if (listener_ready and server.phase == .running) {
            try server.accept_pending();
        }

        const now = now_ms();

        if (now >= server.next_scan_ms) {
            server.expire_slots(now);
            server.next_scan_ms = now + scan_interval_ms;
        }

        lending.resume_waiting(server);

        if (server.phase == .draining) {
            const drained = server.active() == 0;

            if (drained or now >= server.shutdown_deadline_ms) {
                server.phase = .stopped;
            }
        }
    }

    /// Live connections: every non-free slot is exactly one accepted connection.
    pub fn active(server: *const Engine) u32 {
        std.debug.assert(server.free_count <= server.slots.len);

        return @intCast(server.slots.len - server.free_count);
    }

    fn wait_timeout_ms(server: *const Engine) i32 {
        std.debug.assert(server.next_scan_ms > 0);

        if (server.pending_total > 0) {
            return 0;
        }

        const now = now_ms();
        var until = server.next_scan_ms - now;

        if (server.phase == .draining) {
            until = @min(until, server.shutdown_deadline_ms - now);
        }

        return @intCast(std.math.clamp(until, 0, scan_interval_ms));
    }

    fn dispatch(server: *Engine, item: event.Event) void {
        const marked: u32 = @truncate(item.token);
        const generation: u32 = @intCast(item.token >> 32);

        // A work's descriptor (`watch.zig`): its slot may have gone meanwhile.
        if (watch.is_watched(marked)) {
            return watch.service(server, marked, generation);
        }

        const index = marked & ~relay.origin_flag;

        std.debug.assert(item.token < event.token_reserved_first);

        if (index >= server.slots.len) {
            return;
        }

        const slot = &server.slots[index];

        if (slot.state == .free or slot.generation != generation) {
            return;
        }

        // The other server of a relayed answer, not the connection itself.
        if (marked != index) {
            if (slot.state == .relaying) {
                relay.service_origin(server, slot, item);
            }

            return;
        }

        // Not read until its buffer is lent; a peer gone meanwhile only closes it.
        if (slot.waiting != .none) {
            if (item.eof) {
                connection.close_slot(server, slot);
            }

            return;
        }

        switch (slot.state) {
            .reading => if (item.readable or item.eof) {
                connection.service_reading(server, slot);
            },
            .streaming => if (item.readable or item.eof) {
                connection.service_streaming(server, slot);
            },
            .writing => if (item.writable) {
                connection.service_writing(server, slot);
            } else if (item.eof) {
                connection.close_slot(server, slot);
            },
            .upgraded => {
                std.debug.assert(slot.owner < server.registered_len);

                const extension = server.registered[slot.owner].extension;

                if (item.readable or item.eof) {
                    if (extension.on_readable) |on_readable| {
                        on_readable(server, slot);
                    }
                }
                if (slot.state == .upgraded and item.writable) {
                    if (extension.on_writable) |on_writable| {
                        on_writable(server, slot);
                    }
                }
            },
            .working => if (item.eof) {
                connection.close_slot(server, slot);
            },
            .relaying => relay.service_visitor(server, slot, item),
            .free => unreachable,
        }
    }

    fn service_pending(server: *Engine) void {
        std.debug.assert(server.pending_total <= server.slots.len);

        if (server.pending_total == 0) {
            return;
        }

        for (server.slots) |*slot| {
            if (slot.pending and slot.state == .reading) {
                connection.process_requests(server, slot);
            }
        }
    }

    fn accept_pending(server: *Engine) Error!void {
        std.debug.assert(server.phase == .running);
        std.debug.assert(server.listener >= 0);

        var accepted: u32 = 0;

        while (accepted < accept_batch) : (accepted += 1) {
            if (server.free_count == 0) {
                return server.pause_accepting();
            }

            const fd = socket.accept(server.listener) catch {
                server.counters.accept_errors_total += 1;
                return;
            } orelse return;

            server.free_count -= 1;

            const index = server.free_stack[server.free_count];
            const slot = &server.slots[index];

            std.debug.assert(slot.state == .free);

            slot.* = .{
                .fd = fd,
                .peer = socket.peer_address(fd),
                .state = .reading,
                .generation = slot.generation,
                .deadline_ms = now_ms() + server.options.idle_timeout_ms,
            };

            server.loop.add_connection(fd, token(index, slot.generation)) catch {
                server.counters.event_errors_total += 1;
                socket.close(fd);
                slot.state = .free;
                server.free_stack[server.free_count] = index;
                server.free_count += 1;
                continue;
            };

            const counters = &server.counters;
            counters.accepted_total += 1;
            counters.active = server.active();
            counters.active_peak = @max(counters.active_peak, counters.active);
        }
    }

    /// Every slot is taken: the listener is not read, and new connections wait in the
    /// kernel's queue until `slot_freed`.
    fn pause_accepting(server: *Engine) void {
        std.debug.assert(server.free_count == 0);
        std.debug.assert(server.accepting);

        server.loop.watch_listener(server.listener, false) catch {
            server.counters.event_errors_total += 1;
            return;
        };

        server.accepting = false;
        server.counters.paused_total += 1;
    }

    /// A slot was given back: if accepting was paused, the listener is read again.
    pub fn slot_freed(server: *Engine) void {
        std.debug.assert(server.free_count > 0);

        if (server.accepting or server.phase != .running) {
            return;
        }

        server.loop.watch_listener(server.listener, true) catch {
            server.counters.event_errors_total += 1;
            return;
        };

        server.accepting = true;
    }

    fn shutdown_begin(server: *Engine) void {
        std.debug.assert(server.phase != .stopped);

        if (server.phase == .draining) {
            server.phase = .stopped;
            return;
        }

        server.phase = .draining;
        server.shutdown_deadline_ms = now_ms() + server.options.shutdown_timeout_ms;
        server.loop.forget(server.listener);
        socket.close(server.listener);

        for (server.slots) |*slot| {
            const idle = slot.state == .reading and slot.read_len == 0;

            if (slot.state != .free and idle) {
                connection.close_slot(server, slot);
            }
        }
    }

    fn expire_slots(server: *Engine, now: i64) void {
        std.debug.assert(now > 0);

        for (server.slots) |*slot| {
            if (slot.state == .free) {
                continue;
            }

            if (now < slot.deadline_ms) {
                continue;
            }

            if (slot.state == .upgraded) {
                std.debug.assert(slot.owner < server.registered_len);

                if (server.registered[slot.owner].extension.on_expired) |on_expired| {
                    on_expired(server, slot);
                    continue;
                }
            }

            if (slot.state == .relaying) {
                relay.expired(server, slot);
                continue;
            }

            server.counters.timed_out_total += 1;
            connection.close_slot(server, slot);
        }
    }

    /// Finds the registration index of the extension state at `context` — the value
    /// an extension stores in `slot.owner` when taking over a connection. Asserts the
    /// state belongs to a registered extension.
    pub fn extension_index(server: *const Engine, context: *const anyopaque) u32 {
        for (server.registered[0..server.registered_len], 0..) |entry, index| {
            if (entry.context == context) {
                return @intCast(index);
            }
        }

        unreachable;
    }

    /// Position of `slot` in `slots` — the index half of its event token, and the
    /// index into an extension's per-connection state.
    pub fn slot_index(server: *const Engine, slot: *const Slot) u32 {
        const base = @intFromPtr(server.slots.ptr);
        const index: u32 = @intCast((@intFromPtr(slot) - base) / @sizeOf(Slot));

        std.debug.assert(index < server.slots.len);

        return index;
    }
};

/// Packs a slot index and generation into the u64 the event loop carries back with
/// each readiness event, so a stale event can be told from a live one.
pub fn token(index: u32, generation: u32) u64 {
    return (@as(u64, generation) << 32) | index;
}

/// The monotonic clock every deadline in the engine is measured against.
pub fn now_ms() i64 {
    return socket.monotonic_ms();
}

test "a low open-file limit lowers the connections instead of refusing to start" {
    const asked: Options = .{
        .connections_max = 4096,
    };

    const roomy = try fitted_to_files(1 << 20, asked);
    try std.testing.expectEqual(@as(u32, 4096), roomy.connections_max);

    const vm_init = try fitted_to_files(4096, asked);
    const kept = fd_margin + asked.file_bodies_max + watched_fds;
    try std.testing.expectEqual(@as(u32, 4096 - kept), vm_init.connections_max);
    try std.testing.expect(files_needed(&vm_init) <= 4096);

    try std.testing.expectError(error.FileLimitTooLow, fitted_to_files(fd_margin, asked));
}
