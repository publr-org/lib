//! publr_deps — a dependency index for build artifacts.
//!
//! It knows nothing about content, rendering, or HTML. Two kinds of names,
//! both opaque byte strings the caller chooses:
//!
//!   artifact   something built to a file: "/posts/hello", "island:latest"
//!   key        something an artifact may depend on: "entry:7",
//!              "field:7:title", "type:post", "tag:nav"
//!
//! The operations, in the order a round happens:
//!
//!   record(artifact, keys)   what a build of `artifact` read — replaces the
//!                            previous set, atomically
//!   invalidate(keys, now)    something changed; coalesced into the collecting
//!                            queue; a queue that reaches capacity is sealed
//!                            into a batch at once and a fresh queue starts
//!   due(now) / take(now)     after `quiet_ms` of no changes (or as soon as a
//!                            sealed batch waits), `take` hands out one batch,
//!                            FIFO
//!   plan(arena, batch)       the affected artifacts, each once, sorted —
//!                            or error.FanOutExceeded, with the batch kept
//!   unchanged(artifact, b)   whether a rebuild produced the same bytes, so
//!                            the caller writes nothing
//!   done(batch)              the batch is executed; its keys leave the queue
//!   forget(artifact)         the artifact is gone: edges, hash, everything
//!
//! Storage is the caller's SQLite database (tables prefixed `deps_`), so
//! `record` commits in the same transaction as the content write it
//! describes, and the queue survives a restart. An injected `Observer` is
//! told everything — what changed, who depends on it, the plan, the
//! execution — and can change nothing (see TESTS.md §8).
const std = @import("std");
const sqlite = @import("publr_sqlite");

pub const Error = sqlite.Error || std.mem.Allocator.Error || error{
    /// A batch would rebuild more artifacts than `Options.fanout_max` — the
    /// "you are misusing SSG" signal. The batch is kept; nothing was planned.
    FanOutExceeded,
    /// An artifact or key name is longer than `Options.name_len_max`.
    NameTooLong,
    /// An option is out of range (a zero capacity or limit).
    InvalidLimit,
    UncommittedRead,
};

/// How an executed artifact of a plan turned out — reported by the caller
/// through `executed`, for the observer.
pub const Outcome = enum { written, identical, removed, failed };

/// A tap, not a source of truth: no return values, no way to change
/// behaviour, and everything it is shown is also available through the API.
/// Any callback may be null. Slices passed to callbacks are valid only for
/// the duration of the call.
pub const Observer = struct {
    context: ?*anyopaque = null,
    /// A key entered the queue (`first_time`), or was already pending.
    invalidated: ?*const fn (context: ?*anyopaque, key: []const u8, first_time: bool) void = null,
    /// A collecting queue became a batch: capacity reached, or quiet elapsed.
    sealed: ?*const fn (context: ?*anyopaque, batch: u64, keys: []const []const u8) void = null,
    /// One changed key of a batch, with the artifacts that depend on it — the
    /// resolved graph, one call per key.
    planned: ?*const fn (context: ?*anyopaque, batch: u64, key: []const u8, artifacts: []const []const u8) void = null,
    /// The batch's deduped plan: every affected artifact once, sorted.
    plan: ?*const fn (context: ?*anyopaque, batch: u64, artifacts: []const []const u8) void = null,
    /// The caller executed one artifact of the plan.
    executed: ?*const fn (context: ?*anyopaque, batch: u64, artifact: []const u8, outcome: Outcome, detail: []const u8) void = null,
    /// The batch was refused: it would rebuild `count` artifacts, over the limit.
    refused: ?*const fn (context: ?*anyopaque, batch: u64, count: u64, limit: u64) void = null,
};

pub const Options = struct {
    /// Milliseconds of queue inactivity before the collecting queue is due.
    quiet_ms: u32 = 5_000,
    /// Distinct pending keys that seal the collecting queue into a batch.
    queue_cap: u32 = 10_000,
    /// The most artifacts one batch may rebuild before it is refused.
    fanout_max: u32 = 10_000,
    /// Longest artifact or key name, in bytes.
    name_len_max: u32 = 1024,
    observer: Observer = .{},
    /// Maximum committed revisions retained for independent client replay.
    replay_max: u32 = 10_000,
    /// The most keys one `changes_since` returns; past it, the client is asked
    /// to revalidate in full instead.
    keys_max: u32 = 4_096,
};

/// One sealed set of changed keys, taken FIFO. The keys are duped into the
/// arena `take` was given.
pub const Batch = struct {
    no: u64,
    keys: []const []const u8,
};

const schema =
    \\CREATE TABLE IF NOT EXISTS deps_changes (
    \\    revision INTEGER NOT NULL,
    \\    key TEXT NOT NULL,
    \\    PRIMARY KEY (revision, key)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS deps_published (
    \\    revision INTEGER NOT NULL,
    \\    name TEXT NOT NULL,
    \\    PRIMARY KEY (revision, name)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS deps_edges (
    \\    artifact TEXT NOT NULL,
    \\    key TEXT NOT NULL,
    \\    PRIMARY KEY (artifact, key)
    \\) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS deps_edges_by_key ON deps_edges (key);
    \\CREATE TABLE IF NOT EXISTS deps_artifacts (
    \\    artifact TEXT PRIMARY KEY,
    \\    hash INTEGER NOT NULL
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS deps_pending (
    \\    key TEXT PRIMARY KEY,
    \\    batch INTEGER NOT NULL DEFAULT 0
    \\) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS deps_pending_by_batch ON deps_pending (batch);
    \\CREATE INDEX IF NOT EXISTS deps_changes_by_key ON deps_changes (key, revision);
    \\CREATE TABLE IF NOT EXISTS deps_values (
    \\    value TEXT PRIMARY KEY,
    \\    revision INTEGER NOT NULL,
    \\    until_ms INTEGER,
    \\    stamp INTEGER NOT NULL DEFAULT 0
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS deps_value_keys (
    \\    value TEXT NOT NULL,
    \\    key TEXT NOT NULL,
    \\    PRIMARY KEY (value, key)
    \\) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS deps_meta (
    \\    name TEXT PRIMARY KEY,
    \\    value INTEGER NOT NULL
    \\) WITHOUT ROWID;
;

pub const Index = struct {
    db: *sqlite.Database,
    options: Options,

    /// Creates the `deps_` tables (idempotently) in the caller's open
    /// database and validates the options.
    pub fn open(db: *sqlite.Database, options: Options) Error!Index {
        if (options.queue_cap == 0 or options.fanout_max == 0 or options.name_len_max == 0 or options.replay_max == 0 or options.keys_max == 0) {
            return error.InvalidLimit;
        }
        try db.exec(schema);
        return .{
            .db = db,
            .options = options,
        };
    }

    fn check_name(index: *const Index, name: []const u8) Error!void {
        if (name.len > index.options.name_len_max) return error.NameTooLong;
    }

    fn emit(index: *const Index, comptime callback: anytype, args: anytype) void {
        if (@field(index.options.observer, @tagName(callback))) |function| {
            @call(.auto, function, .{index.options.observer.context} ++ args);
        }
    }

    // ---- recording -----------------------------------------------------------

    /// The dependency set of `artifact` is exactly `keys`, replacing whatever
    /// its previous build recorded. Atomic: on failure the old set survives
    /// whole. Never touches the artifact's hash.
    pub fn record(index: *Index, artifact: []const u8, keys: []const []const u8) Error!void {
        try index.check_name(artifact);
        for (keys) |key| try index.check_name(key);

        var transaction = try index.db.transaction();
        defer transaction.rollback();

        var remove = try index.db.prepare("DELETE FROM deps_edges WHERE artifact = ?1");
        defer remove.finalize();
        try remove.bind_text(1, artifact);
        try remove.exec();

        var insert = try index.db.prepare("INSERT OR IGNORE INTO deps_edges (artifact, key) VALUES (?1, ?2)");
        defer insert.finalize();
        for (keys) |key| {
            insert.reset();
            try insert.bind_text(1, artifact);
            try insert.bind_text(2, key);
            try insert.exec();
        }

        try transaction.commit();
    }

    /// The artifact is gone: its edges and its hash. It stops appearing in
    /// every `affected` answer.
    pub fn forget(index: *Index, artifact: []const u8) Error!void {
        try index.check_name(artifact);

        var transaction = try index.db.transaction();
        defer transaction.rollback();

        var edges = try index.db.prepare("DELETE FROM deps_edges WHERE artifact = ?1");
        defer edges.finalize();
        try edges.bind_text(1, artifact);
        try edges.exec();

        var hashes = try index.db.prepare("DELETE FROM deps_artifacts WHERE artifact = ?1");
        defer hashes.finalize();
        try hashes.bind_text(1, artifact);
        try hashes.exec();

        try index.append(published_log, &.{artifact});
        try transaction.commit();
    }

    // ---- lookup --------------------------------------------------------------

    /// The keys `artifact` recorded when it was last built, sorted, duped into
    /// `arena`: `affected` the other way round. None for an artifact never
    /// recorded. One indexed query.
    pub fn keys_of(index: *Index, arena: std.mem.Allocator, artifact: []const u8) Error![]const []const u8 {
        try index.check_name(artifact);

        var select = try index.db.prepare("SELECT key FROM deps_edges WHERE artifact = ?1 ORDER BY key");
        defer select.finalize();
        try select.bind_text(1, artifact);

        var keys: std.ArrayList([]const u8) = .empty;
        while (try select.step()) {
            const row = try select.read(struct {
                key: []const u8,
            }, arena);
            try keys.append(arena, row.key);
        }
        return keys.toOwnedSlice(arena);
    }

    /// The artifacts that recorded any of `keys`: each once, sorted by name,
    /// duped into `arena`. One indexed query per key, never a scan.
    pub fn affected(index: *Index, arena: std.mem.Allocator, keys: []const []const u8) Error![]const []const u8 {
        var set: std.StringArrayHashMapUnmanaged(void) = .empty;
        var select = try index.db.prepare("SELECT artifact FROM deps_edges WHERE key = ?1");
        defer select.finalize();

        for (keys) |key| {
            try index.check_name(key);
            select.reset();
            try select.bind_text(1, key);
            while (try select.step()) {
                const artifact = try select.read(struct {
                    artifact: []const u8,
                }, arena);
                try set.put(arena, artifact.artifact, {});
            }
        }

        const artifacts = try arena.dupe([]const u8, set.keys());
        std.mem.sort([]const u8, artifacts, {}, string_less_than);
        return artifacts;
    }

    /// One page of `affected`: the artifacts, sorted by name, and `next`, the last of them
    /// while more follow (the next page's `after`), else empty.
    pub const Page = struct {
        artifacts: []const []const u8,
        next: []const u8,
    };

    /// `affected` a page at a time: at most `limit` of the artifacts that recorded any of
    /// `keys` whose names sort after `after` (empty: from the first), each once, sorted by
    /// name (bytewise), duped into `arena`. An `after` no longer recorded still pages from
    /// where it would sort. A page costs at most `limit + 1` rows per key, whatever the
    /// whole answer holds: one indexed range per key, never a scan.
    pub fn affected_page(
        index: *Index,
        arena: std.mem.Allocator,
        keys: []const []const u8,
        after: []const u8,
        limit: u32,
    ) Error!Page {
        if (limit == 0) return error.InvalidLimit;
        try index.check_name(after);
        for (keys) |key| try index.check_name(key);

        // The smallest `limit + 1` names past `after`, sorted, each once: one past the page
        // says whether more follow.
        const held_max: usize = @as(usize, limit) + 1;
        const held = try arena.alloc([]const u8, held_max);
        var held_len: usize = 0;

        // Each row is read here first and kept only if it falls among the smallest.
        const scratch = try arena.alloc(u8, index.options.name_len_max + 64);

        var select = try index.db.prepare(
            "SELECT artifact FROM deps_edges WHERE key = ?1 AND artifact > ?2 " ++
                "AND (?3 IS NULL OR artifact < ?3) ORDER BY artifact LIMIT ?4",
        );
        defer select.finalize();

        for (keys) |key| {
            select.reset();
            try select.bind_text(1, key);
            try select.bind_text(2, after);
            if (held_len == held_max) {
                try select.bind_text(3, held[held_len - 1]);
            } else {
                try select.bind_null(3);
            }
            try select.bind_int(4, @intCast(held_max));

            while (try select.step()) {
                var fixed = std.heap.FixedBufferAllocator.init(scratch);
                const row = try select.read(struct {
                    artifact: []const u8,
                }, fixed.allocator());

                std.debug.assert(std.mem.lessThan(u8, after, row.artifact));

                // Rows come sorted: once one sorts past a full hold, so do the rest.
                if (held_len == held_max and !std.mem.lessThan(u8, row.artifact, held[held_len - 1])) break;

                const at = std.sort.lowerBound([]const u8, held[0..held_len], row.artifact, order_of);
                if (at < held_len and std.mem.eql(u8, held[at], row.artifact)) continue;

                const kept = try arena.dupe(u8, row.artifact);
                if (held_len < held_max) held_len += 1;
                std.mem.copyBackwards([]const u8, held[at + 1 .. held_len], held[at .. held_len - 1]);
                held[at] = kept;
            }
        }

        std.debug.assert(held_len <= held_max);

        const more = held_len == held_max;
        const shown = if (more) held_len - 1 else held_len;

        return .{
            .artifacts = held[0..shown],
            .next = if (more) held[shown - 1] else "",
        };
    }

    /// Durable revision independent of the destructive artifact rebuild queue.
    pub fn revision(index: *Index) Error!u64 {
        return @intCast((try index.get_meta("revision")) orelse 0);
    }

    pub const Changes = struct {
        revision: u64,
        reset: bool,
        keys: []const []const u8,
    };

    /// Call after commit on a request-owned connection. An old cursor, or more
    /// than `keys_max` changed keys, requests full revalidation instead.
    ///
    /// Reads without a transaction so polling never takes the write lock: the
    /// keys are bounded above by the revision read first, and the floor is
    /// read again afterwards, so a prune that lands in between is caught.
    pub fn changes_since(index: *Index, arena: std.mem.Allocator, after: u64) Error!Changes {
        const found = try index.since(arena, key_log, after);
        return .{
            .revision = found.revision,
            .reset = found.reset,
            .keys = found.entries,
        };
    }

    // ---- values kept fresh ----------------------------------------------------

    /// What a value was worked out under, besides the keys it read.
    pub const Made = struct {
        /// What `revision()` answered before the work began, so a change made while it ran
        /// leaves the value stale, never fresh.
        at: u64,
        /// When the value stops holding whatever else happens (a sale ends), in the
        /// caller's milliseconds; null when only its keys say.
        until_ms: ?i64 = null,
        /// Anything else the caller says the value was made under (the code that worked
        /// it out, the modifiers it went through), as one number: a value asked for under
        /// another stamp is not fresh.
        stamp: u64 = 0,
    };

    /// When a value is asked for: now, and the stamp it should have been made under.
    pub const Asked = struct {
        now_ms: i64,
        stamp: u64 = 0,
    };

    /// A value worked out and stored by the caller read exactly `keys`, under `made`.
    /// Replaces what it read before. Values are not artifacts: no batch plans them and
    /// `affected` never names them.
    pub fn note(index: *Index, value: []const u8, keys: []const []const u8, made: Made) Error!void {
        try index.check_name(value);
        for (keys) |key| try index.check_name(key);

        var transaction = try index.db.transaction();
        defer transaction.rollback();

        var remove = try index.db.prepare("DELETE FROM deps_value_keys WHERE value = ?1");
        defer remove.finalize();
        try remove.bind_text(1, value);
        try remove.exec();

        var insert = try index.db.prepare("INSERT OR IGNORE INTO deps_value_keys (value, key) VALUES (?1, ?2)");
        defer insert.finalize();
        for (keys) |key| {
            insert.reset();
            try insert.bind_text(1, value);
            try insert.bind_text(2, key);
            try insert.exec();
        }

        var upsert = try index.db.prepare("INSERT INTO deps_values (value, revision, until_ms, stamp) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (value) DO UPDATE SET revision = ?2, until_ms = ?3, stamp = ?4");
        defer upsert.finalize();
        try upsert.bind_text(1, value);
        try upsert.bind_int(2, @intCast(made.at));
        if (made.until_ms) |until| try upsert.bind_int(3, until) else try upsert.bind_null(3);
        try upsert.bind_int(4, @bitCast(made.stamp));
        try upsert.exec();

        try transaction.commit();
    }

    /// Whether `value` is as its keys are now: noted under the stamp asked for, still
    /// holding at `now_ms`, and none of its keys changed after the revision it was noted
    /// at. A value noted before the oldest revision the log still holds is not fresh: what
    /// changed in between is no longer known. Two indexed queries, however many values
    /// read the same keys.
    pub fn fresh(index: *Index, value: []const u8, asked: Asked) Error!bool {
        try index.check_name(value);

        var select = try index.db.prepare("SELECT revision, until_ms, stamp FROM deps_values WHERE value = ?1");
        defer select.finalize();
        try select.bind_text(1, value);
        if (!try select.step()) return false;
        // Numbers only: nothing is allocated reading them.
        var nothing: [64]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&nothing);
        const row = try select.read(struct {
            revision: i64,
            until_ms: ?i64,
            stamp: i64,
        }, fixed.allocator());
        const at: u64 = @intCast(row.revision);
        if (@as(u64, @bitCast(row.stamp)) != asked.stamp) return false;
        if (row.until_ms) |until| {
            if (asked.now_ms >= until) return false;
        }
        if (at < try index.floor_of(key_log)) return false;

        var changed = try index.db.prepare(
            "SELECT 1 FROM deps_value_keys k JOIN deps_changes c ON c.key = k.key " ++
                "WHERE k.value = ?1 AND c.revision > ?2 LIMIT 1",
        );
        defer changed.finalize();
        try changed.bind_text(1, value);
        try changed.bind_int(2, @intCast(at));
        return !try changed.step();
    }

    /// The keys `value` read when it was last noted, sorted, duped into `arena`: what a
    /// build that reads the stored value depends on through it. None for a value never
    /// noted.
    pub fn value_keys(index: *Index, arena: std.mem.Allocator, value: []const u8) Error![]const []const u8 {
        try index.check_name(value);

        var select = try index.db.prepare("SELECT key FROM deps_value_keys WHERE value = ?1 ORDER BY key");
        defer select.finalize();
        try select.bind_text(1, value);

        var keys: std.ArrayList([]const u8) = .empty;
        while (try select.step()) {
            const row = try select.read(struct {
                key: []const u8,
            }, arena);
            try keys.append(arena, row.key);
        }
        return keys.toOwnedSlice(arena);
    }

    /// The value is gone: what it read and the revision it was noted at.
    pub fn forget_value(index: *Index, value: []const u8) Error!void {
        try index.check_name(value);

        var transaction = try index.db.transaction();
        defer transaction.rollback();

        var keys = try index.db.prepare("DELETE FROM deps_value_keys WHERE value = ?1");
        defer keys.finalize();
        try keys.bind_text(1, value);
        try keys.exec();

        var values = try index.db.prepare("DELETE FROM deps_values WHERE value = ?1");
        defer values.finalize();
        try values.bind_text(1, value);
        try values.exec();

        try transaction.commit();
    }

    // ---- what was published ---------------------------------------------------

    /// Artifacts whose bytes changed or that went away, and whatever else the
    /// caller names as changed for good (a whole site after its templates
    /// changed): what a cache in front must drop. Logged by `unchanged` and
    /// `forget` on their own, so every write path is covered.
    pub fn publish(index: *Index, names: []const []const u8) Error!void {
        for (names) |name| try index.check_name(name);
        if (names.len == 0) return;

        var transaction = try index.db.transaction();
        defer transaction.rollback();
        try index.append(published_log, names);
        try transaction.commit();
    }

    /// Something changed that has no name in the log: whoever follows it is told
    /// once to drop everything. The log is emptied and reaches back no further
    /// than its next revision, so a read after any earlier one answers `reset`.
    pub fn publish_all(index: *Index) Error!void {
        var transaction = try index.db.transaction();
        defer transaction.rollback();
        const next = (try index.published_revision()) + 1;
        try index.db.exec("DELETE FROM deps_published");
        try index.put_meta(published_log.revision_meta, @intCast(next));
        try index.put_meta(published_log.floor_meta, @intCast(next));
        try transaction.commit();
    }

    pub fn published_revision(index: *Index) Error!u64 {
        return @intCast((try index.get_meta(published_log.revision_meta)) orelse 0);
    }

    pub const Published = struct {
        revision: u64,
        reset: bool,
        names: []const []const u8,
    };

    /// What was published after revision `after`, read as `changes_since`
    /// reads; `reset` asks the cache to drop everything instead.
    pub fn published_since(index: *Index, arena: std.mem.Allocator, after: u64) Error!Published {
        const found = try index.since(arena, published_log, after);
        return .{
            .revision = found.revision,
            .reset = found.reset,
            .names = found.entries,
        };
    }

    // ---- the two logs ----------------------------------------------------------

    /// A log of names by revision, pruned to `replay_max` revisions.
    const Log = struct {
        table: []const u8,
        column: []const u8,
        revision_meta: []const u8,
        floor_meta: []const u8,
    };

    const key_log: Log = .{
        .table = "deps_changes",
        .column = "key",
        .revision_meta = "revision",
        .floor_meta = "replay_floor",
    };
    const published_log: Log = .{
        .table = "deps_published",
        .column = "name",
        .revision_meta = "published_revision",
        .floor_meta = "published_floor",
    };

    /// `values` as the log's next revision. The caller holds the transaction.
    fn append(index: *Index, comptime log: Log, values: []const []const u8) Error!void {
        const next: u64 = @as(u64, @intCast((try index.get_meta(log.revision_meta)) orelse 0)) + 1;
        var insert = try index.db.prepare("INSERT OR IGNORE INTO " ++ log.table ++ " (revision, " ++ log.column ++ ") VALUES (?1, ?2)");
        defer insert.finalize();
        for (values) |value| {
            insert.reset();
            try insert.bind_int(1, @intCast(next));
            try insert.bind_text(2, value);
            try insert.exec();
        }
        try index.put_meta(log.revision_meta, @intCast(next));
        // Never back below where `publish_all` put it.
        const floor = @max(try index.floor_of(log), next -| index.options.replay_max);
        var prune = try index.db.prepare("DELETE FROM " ++ log.table ++ " WHERE revision <= ?1");
        defer prune.finalize();
        try prune.bind_int(1, @intCast(floor));
        try prune.exec();
        try index.put_meta(log.floor_meta, @intCast(floor));
    }

    const Since = struct {
        revision: u64,
        reset: bool,
        entries: []const []const u8,
    };

    /// Reads without a transaction so polling never takes the write lock: the
    /// entries are bounded above by the revision read first, and the floor is
    /// read again afterwards, so a prune that lands in between is caught.
    fn since(index: *Index, arena: std.mem.Allocator, comptime log: Log, after: u64) Error!Since {
        if (index.db.transaction_depth != 0) return error.UncommittedRead;
        const latest: u64 = @intCast((try index.get_meta(log.revision_meta)) orelse 0);
        const reset: Since = .{
            .revision = latest,
            .reset = true,
            .entries = &.{},
        };
        if (after < try index.floor_of(log) or after > latest) return reset;
        var select = try index.db.prepare("SELECT DISTINCT " ++ log.column ++ " AS entry FROM " ++ log.table ++ " WHERE revision > ?1 AND revision <= ?2 ORDER BY entry LIMIT ?3");
        defer select.finalize();
        try select.bind_int(1, @intCast(after));
        try select.bind_int(2, @intCast(latest));
        try select.bind_int(3, @as(i64, index.options.keys_max) + 1);
        var entries: std.ArrayList([]const u8) = .empty;
        while (try select.step()) {
            if (entries.items.len == index.options.keys_max) return reset;
            const row = try select.read(struct {
                entry: []const u8,
            }, arena);
            try entries.append(arena, row.entry);
        }
        if (after < try index.floor_of(log)) return reset;
        return .{
            .revision = latest,
            .reset = false,
            .entries = try entries.toOwnedSlice(arena),
        };
    }

    fn floor_of(index: *Index, comptime log: Log) Error!u64 {
        return @intCast((try index.get_meta(log.floor_meta)) orelse 0);
    }

    // ---- the queue -----------------------------------------------------------

    /// Something changed. Coalesced: a key already pending stays one key. A
    /// collecting queue that reaches `queue_cap` distinct keys is sealed into
    /// a batch immediately; the next change starts a fresh queue with a fresh
    /// quiet period.
    pub fn invalidate(index: *Index, keys: []const []const u8, now_ms: i64) Error!void {
        for (keys) |key| try index.check_name(key);

        var transaction = try index.db.transaction();
        defer transaction.rollback();

        var insert = try index.db.prepare("INSERT OR IGNORE INTO deps_pending (key, batch) VALUES (?1, 0)");
        defer insert.finalize();
        for (keys) |key| {
            insert.reset();
            try insert.bind_text(1, key);
            try insert.exec();
            index.emit(.invalidated, .{ key, index.db.changes() == 1 });
        }

        try index.append(key_log, keys);
        try index.put_meta("last_change_ms", now_ms);
        if (try index.collecting(index.options.queue_cap)) {
            _ = try index.seal();
        }

        try transaction.commit();
    }

    /// Whether `take` would return a batch: a sealed one waits, or the
    /// collecting queue is non-empty and has been quiet for `quiet_ms`.
    pub fn due(index: *Index, now_ms: i64) Error!bool {
        if (try index.oldest_sealed() != null) return true;
        if (!try index.collecting(1)) return false;
        const last = (try index.get_meta("last_change_ms")) orelse return false;
        return now_ms - last >= index.options.quiet_ms;
    }

    /// The oldest sealed batch — sealing the collecting queue first if it is
    /// due — or null. The batch's keys stay in the database (marked with its
    /// number) until `done`, so a crash between `take` and `done` re-takes
    /// the same batch on restart. Keys are duped into `arena`, sorted.
    pub fn take(index: *Index, arena: std.mem.Allocator, now_ms: i64) Error!?Batch {
        var transaction = try index.db.transaction();
        defer transaction.rollback();

        var number = try index.oldest_sealed();
        if (number == null and try index.collecting(1)) {
            const last = (try index.get_meta("last_change_ms")) orelse 0;
            if (now_ms - last >= index.options.quiet_ms) number = try index.seal();
        }
        try transaction.commit();
        const batch_no = number orelse return null;

        var select = try index.db.prepare("SELECT key FROM deps_pending WHERE batch = ?1");
        defer select.finalize();
        try select.bind_int(1, @intCast(batch_no));
        var keys: std.ArrayList([]const u8) = .empty;
        while (try select.step()) {
            const row = try select.read(struct {
                key: []const u8,
            }, arena);
            try keys.append(arena, row.key);
        }
        std.mem.sort([]const u8, keys.items, {}, string_less_than);
        return .{
            .no = batch_no,
            .keys = keys.items,
        };
    }

    /// The batch's affected artifacts — each once, sorted — computed against
    /// the index as it is now. Tells the observer the resolved graph (one
    /// `planned` per key) and the deduped plan. `error.FanOutExceeded` when
    /// the plan would exceed `fanout_max`: the batch is kept, nothing else
    /// happens.
    pub fn plan(index: *Index, arena: std.mem.Allocator, batch: Batch) Error![]const []const u8 {
        const artifacts = try index.affected(arena, batch.keys);
        if (artifacts.len > index.options.fanout_max) {
            index.emit(.refused, .{ batch.no, @as(u64, artifacts.len), @as(u64, index.options.fanout_max) });
            return error.FanOutExceeded;
        }
        if (index.options.observer.planned != null) {
            for (batch.keys) |key| {
                index.emit(.planned, .{ batch.no, key, try index.affected(arena, &.{key}) });
            }
        }
        index.emit(.plan, .{ batch.no, artifacts });
        return artifacts;
    }

    /// The observer's window into execution — a pure tap the caller feeds as
    /// it works through a plan.
    pub fn executed(index: *const Index, batch: u64, artifact: []const u8, outcome: Outcome, detail: []const u8) void {
        index.emit(.executed, .{ batch, artifact, outcome, detail });
    }

    /// The batch was executed: its keys leave the queue.
    pub fn done(index: *Index, batch: Batch) Error!void {
        var remove = try index.db.prepare("DELETE FROM deps_pending WHERE batch = ?1");
        defer remove.finalize();
        try remove.bind_int(1, @intCast(batch.no));
        try remove.exec();
    }

    // ---- no-op rebuilds ------------------------------------------------------

    /// Whether a rebuild of `artifact` produced the same bytes as the build
    /// before it. Either way, `bytes`' hash is now the stored one.
    pub fn unchanged(index: *Index, artifact: []const u8, bytes: []const u8) Error!bool {
        try index.check_name(artifact);
        const hash: i64 = @bitCast(std.hash.XxHash3.hash(0, bytes));

        var select = try index.db.prepare("SELECT hash FROM deps_artifacts WHERE artifact = ?1");
        defer select.finalize();
        try select.bind_text(1, artifact);
        const previous: ?i64 = if (try select.step()) select.read_int() else null;
        if (previous == hash) return true;

        var transaction = try index.db.transaction();
        defer transaction.rollback();
        var upsert = try index.db.prepare("INSERT INTO deps_artifacts (artifact, hash) VALUES (?1, ?2) ON CONFLICT (artifact) DO UPDATE SET hash = ?2");
        defer upsert.finalize();
        try upsert.bind_text(1, artifact);
        try upsert.bind_int(2, hash);
        try upsert.exec();
        try index.append(published_log, &.{artifact});
        try transaction.commit();
        return false;
    }

    // ---- plumbing ------------------------------------------------------------

    /// Whether the collecting queue holds `keys` keys or more. Read from the
    /// batch index up to the last of them, so it costs at most the cap however
    /// many sealed batches wait.
    fn collecting(index: *Index, keys: u32) Error!bool {
        std.debug.assert(keys > 0);
        var select = try index.db.prepare("SELECT 1 FROM deps_pending WHERE batch = 0 LIMIT 1 OFFSET ?1");
        defer select.finalize();
        try select.bind_int(1, keys - 1);
        return try select.step();
    }

    fn oldest_sealed(index: *Index) Error!?u64 {
        var select = try index.db.prepare("SELECT MIN(batch) FROM deps_pending WHERE batch > 0");
        defer select.finalize();
        _ = try select.step();
        const number = select.read_int();
        return if (number > 0) @intCast(number) else null;
    }

    /// Seals the collecting queue as the next batch number and tells the
    /// observer. The caller holds the transaction.
    fn seal(index: *Index) Error!u64 {
        const number: u64 = @intCast(((try index.get_meta("batch_seq")) orelse 0) + 1);
        try index.put_meta("batch_seq", @intCast(number));

        var update = try index.db.prepare("UPDATE deps_pending SET batch = ?1 WHERE batch = 0");
        defer update.finalize();
        try update.bind_int(1, @intCast(number));
        try update.exec();

        if (index.options.observer.sealed != null) {
            var buffer: [4096]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&buffer);
            var keys: std.ArrayList([]const u8) = .empty;
            var select = try index.db.prepare("SELECT key FROM deps_pending WHERE batch = ?1");
            defer select.finalize();
            try select.bind_int(1, @intCast(number));
            const collected = while (try select.step()) {
                const row = select.read(struct {
                    key: []const u8,
                }, fixed.allocator()) catch break false;
                keys.append(fixed.allocator(), row.key) catch break false;
            } else true;
            // A batch too large for the buffer is still sealed; the observer
            // just sees the keys that fit.
            _ = collected;
            index.emit(.sealed, .{ number, keys.items });
        }
        return number;
    }

    fn get_meta(index: *Index, comptime name: []const u8) Error!?i64 {
        var select = try index.db.prepare("SELECT value FROM deps_meta WHERE name = '" ++ name ++ "'");
        defer select.finalize();
        if (!try select.step()) return null;
        return select.read_int();
    }

    fn put_meta(index: *Index, comptime name: []const u8, value: i64) Error!void {
        var upsert = try index.db.prepare("INSERT INTO deps_meta (name, value) VALUES ('" ++ name ++ "', ?1) ON CONFLICT (name) DO UPDATE SET value = ?1");
        defer upsert.finalize();
        try upsert.bind_int(1, value);
        try upsert.exec();
    }
};

fn string_less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Where `name` sorts against `item`, for a binary search of sorted names.
fn order_of(name: []const u8, item: []const u8) std.math.Order {
    return std.mem.order(u8, name, item);
}

test "options are validated" {
    // No database is touched before validation, so a plain struct suffices.
    var db: sqlite.Database = undefined;
    try std.testing.expectError(error.InvalidLimit, Index.open(&db, .{
        .queue_cap = 0,
    }));
    try std.testing.expectError(error.InvalidLimit, Index.open(&db, .{
        .fanout_max = 0,
    }));
    try std.testing.expectError(error.InvalidLimit, Index.open(&db, .{
        .name_len_max = 0,
    }));
}
