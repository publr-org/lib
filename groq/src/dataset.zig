//! Where a query's `*` reads from and `->` looks up in. In memory for the conformance suite
//! and tests; Publr's own reads its records as the caller may read them. A dataset may
//! answer `candidates` with more than the hints allow, never one `keep` refused.

const std = @import("std");
const value_module = @import("value.zig");

const Value = value_module.Value;

/// What an attribute must hold for a document to match, taken from a filter's top-level `&&`:
/// one of `values` (`_type == "post"`, `slug == $slug`, `product == ^._id`), or, for any
/// other operator, something so compared to the one value (`rating > 4`). A dataset that
/// answers for a `whole` filter compares exactly as the query does, or says it cannot.
pub const Hint = struct {
    attribute: []const u8,
    values: []const Value,
    operator: Operator = .one_of,

    /// For `either`: the hints of each side of an `||`, one of them holding in full.
    alternatives: []const []const Hint = &.{},

    pub const Operator = enum {
        one_of,
        less,
        less_equal,
        greater,
        greater_equal,
        /// `name match "ada*"`: the one value is the pattern.
        match,
        /// `$id in category`: the attribute is an array, one of its items the one value.
        holds,
        either,
    };
};

/// One `order()` argument a dataset may sort by: a document's own attribute, `asc` or
/// `desc`, by the total order (null and anything but a number or a string last).
pub const OrderKey = struct {
    attribute: []const u8,
    descending: bool = false,
};

/// A field an `order()` reads: the sorted document's own, or (`via`) one of the record a
/// reference points at, the reference in a field of the sorted document or further away.
pub const OrderedBy = struct {
    attribute: []const u8,
    via: Via = .none,
    /// What is read inside it, when the order reads a part of it only (`who.name`).
    inner: ?[]const u8 = null,

    pub const Via = union(enum) { none, field: []const u8, unknown };
};

/// `*[filter] | order(keys)[start...end]`: the kept documents at those positions of the
/// sorted ones, `end` exclusive. Without keys, of the dataset's own order.
pub const Window = struct {
    keys: []const OrderKey,
    start: u64,
    end: u64,
    /// The hints are the whole filter (`hints.whole`): every document they allow is kept,
    /// so a dataset may count positions without reading the documents before `start`.
    whole: bool,
};

pub const Found = union(enum) {
    document: Value,
    /// There, but not for this caller: why, for the answer's problems.
    unreadable: []const u8,
    missing,
};

/// `OutOfReach`: the query names what the caller may not read at all.
pub const Error = error{ OutOfMemory, TooDeep, DatasetFailed, TooMuchWork, OutOfReach };

/// The filter on `*`, asked of each document as it is read: a dataset reading from storage
/// a page at a time keeps only what it keeps, copied out of the page, and gives the page
/// back, so a query holds what it matched, never all it read.
pub const Keep = struct {
    context: *anyopaque,
    keeps: *const fn (context: *anyopaque, document: Value) Error!bool,

    pub fn of(keep: Keep, document: Value) Error!bool {
        std.debug.assert(document != .number or std.math.isFinite(document.number));

        return keep.keeps(keep.context, document);
    }
};

pub const Dataset = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        everything: *const fn (context: *anyopaque, arena: std.mem.Allocator) Error![]const Value,
        candidates: *const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            hints: []const Hint,
            keep: ?Keep,
        ) Error![]const Value,
        find: *const fn (context: *anyopaque, arena: std.mem.Allocator, id: []const u8) Error!Found,
        /// How many documents the hints allow, when they are the whole filter: null when
        /// the dataset cannot tell without reading them, and they are read and counted.
        count: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            hints: []const Hint,
        ) Error!?u64 = null,
        /// The kept documents at positions `window.start` up to `window.end` of the hinted,
        /// kept ones sorted by `window.keys` (ties in the dataset's order): only those read
        /// and built, from an index, whatever the store holds. Null when the dataset cannot
        /// read in that order, and every candidate is read and sorted.
        window: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            hints: []const Hint,
            keep: ?Keep,
            window: Window,
        ) Error!?[]const Value = null,
        /// Asked before documents the hints allow are put in order: fails when a field the
        /// order reads is one this dataset never sorts by.
        ordered: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            hints: []const Hint,
            by: []const OrderedBy,
        ) Error!void = null,
    };

    /// The kept documents in `window` (`VTable.window`); null when the dataset does not read
    /// in that order.
    pub fn window(
        dataset: Dataset,
        arena: std.mem.Allocator,
        hints: []const Hint,
        keep: ?Keep,
        asked: Window,
    ) Error!?[]const Value {
        std.debug.assert(hints.len <= 64);
        std.debug.assert(asked.start <= asked.end);

        const reading = dataset.vtable.window orelse return null;

        return reading(dataset.context, arena, hints, keep, asked);
    }

    pub fn everything(dataset: Dataset, arena: std.mem.Allocator) Error![]const Value {
        return dataset.vtable.everything(dataset.context, arena);
    }

    /// The documents the hints allow that `keep` keeps (every one, without it), in the
    /// dataset's order.
    pub fn candidates(
        dataset: Dataset,
        arena: std.mem.Allocator,
        hints: []const Hint,
        keep: ?Keep,
    ) Error![]const Value {
        std.debug.assert(hints.len <= 64);

        return dataset.vtable.candidates(dataset.context, arena, hints, keep);
    }

    /// How many documents the hints allow, the hints being the whole filter; null when
    /// the dataset does not count without reading.
    pub fn count(dataset: Dataset, arena: std.mem.Allocator, hints: []const Hint) Error!?u64 {
        std.debug.assert(hints.len <= 64);

        const counting = dataset.vtable.count orelse return null;

        return counting(dataset.context, arena, hints);
    }

    pub fn find(dataset: Dataset, arena: std.mem.Allocator, id: []const u8) Error!Found {
        std.debug.assert(id.len > 0 or id.len == 0);

        return dataset.vtable.find(dataset.context, arena, id);
    }
};

/// Documents held in memory, `*` in the order given. Hinted attributes are indexed on first
/// use (value to documents, in order), so a join reads one bucket, not every document.
pub const Memory = struct {
    documents: []const Value,
    index: ?std.StringHashMapUnmanaged(Value) = null,
    attributes: std.StringHashMapUnmanaged(Buckets) = .empty,

    /// For one attribute: the positions of the documents holding each value, in order.
    const Buckets = std.StringHashMapUnmanaged([]const u32);

    const vtable: Dataset.VTable = .{
        .everything = &everything,
        .candidates = &candidates,
        .find = &find,
    };

    pub fn dataset(memory: *Memory) Dataset {
        return .{
            .context = memory,
            .vtable = &vtable,
        };
    }

    fn of(context: *anyopaque) *Memory {
        return @ptrCast(@alignCast(context));
    }

    fn everything(context: *anyopaque, arena: std.mem.Allocator) Error![]const Value {
        _ = arena;

        return of(context).documents;
    }

    /// The documents of the smallest hinted bucket that `keep` keeps, in the dataset's
    /// order. They are in memory already: kept as they are, not copied.
    fn candidates(
        context: *anyopaque,
        arena: std.mem.Allocator,
        hints: []const Hint,
        keep: ?Keep,
    ) Error![]const Value {
        const found = try bucketed(of(context), arena, hints);
        const test_each = keep orelse return found;
        var kept: std.ArrayList(Value) = .empty;

        for (found) |document| {
            if (try test_each.of(document)) {
                try kept.append(arena, document);
            }
        }

        return kept.items;
    }

    fn bucketed(
        memory: *Memory,
        arena: std.mem.Allocator,
        hints: []const Hint,
    ) Error![]const Value {
        std.debug.assert(memory.documents.len <= std.math.maxInt(u32));

        var best: ?[]const u32 = null;

        for (hints) |hint| {
            // Buckets hold equal values only.
            if (hint.operator != .one_of) {
                continue;
            }

            const buckets = try memory.buckets_of(arena, hint.attribute);
            var positions: std.ArrayList(u32) = .empty;
            var keyed = true;

            for (hint.values) |wanted| {
                var key_buffer: [64]u8 = undefined;
                const key = key_of(&key_buffer, wanted) orelse {
                    keyed = false;
                    break;
                };

                if (buckets.get(key)) |found| {
                    try positions.appendSlice(arena, found);
                }
            }

            // A value too long to key cannot narrow: the hint is left out.
            if (!keyed) {
                continue;
            }

            if (best == null or positions.items.len < best.?.len) {
                std.mem.sort(u32, positions.items, {}, std.sort.asc(u32));
                best = positions.items;
            }
        }

        const chosen = best orelse return memory.documents;
        const documents = try arena.alloc(Value, chosen.len);
        var count: u32 = 0;
        var previous: ?u32 = null;

        for (chosen) |position| {
            if (previous != null and previous.? == position) {
                continue;
            }

            documents[count] = memory.documents[position];
            count += 1;
            previous = position;
        }

        return documents[0..count];
    }

    fn buckets_of(memory: *Memory, arena: std.mem.Allocator, attribute: []const u8) Error!Buckets {
        std.debug.assert(memory.documents.len <= std.math.maxInt(u32));

        if (memory.attributes.get(attribute)) |built| {
            return built;
        }

        var lists: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;

        for (memory.documents, 0..) |document, position| {
            if (document != .object) {
                continue;
            }

            const held = document.object.get(attribute) orelse continue;
            var key_buffer: [64]u8 = undefined;
            const key = key_of(&key_buffer, held) orelse continue;
            const entry = try lists.getOrPut(arena, key);

            if (!entry.found_existing) {
                entry.key_ptr.* = try arena.dupe(u8, key);
                entry.value_ptr.* = .empty;
            }

            try entry.value_ptr.append(arena, @intCast(position));
        }

        var built: Buckets = .empty;
        var entries = lists.iterator();

        while (entries.next()) |entry| {
            try built.put(arena, entry.key_ptr.*, entry.value_ptr.items);
        }

        try memory.attributes.put(arena, attribute, built);

        return built;
    }

    fn find(context: *anyopaque, arena: std.mem.Allocator, id: []const u8) Error!Found {
        std.debug.assert(of(context).documents.len <= std.math.maxInt(u32));

        const memory = of(context);

        if (memory.index == null) {
            var built: std.StringHashMapUnmanaged(Value) = .empty;

            for (memory.documents) |document| {
                if (document != .object) {
                    continue;
                }

                const own = document.object.get("_id") orelse continue;

                if (own == .string and !built.contains(own.string)) {
                    try built.put(arena, own.string, document);
                }
            }

            memory.index = built;
        }

        const found = memory.index.?.get(id) orelse return .missing;

        return .{
            .document = found,
        };
    }
};

/// A scalar as a bucket key, its type first so `1` and `"1"` differ; null for other values
/// and for text too long to key (such documents are found by a full read instead).
fn key_of(buffer: *[64]u8, value: Value) ?[]const u8 {
    std.debug.assert(value != .number or std.math.isFinite(value.number));

    return switch (value) {
        .string => |text| std.fmt.bufPrint(buffer, "s{s}", .{text}) catch null,
        .number => |number| std.fmt.bufPrint(buffer, "n{d}", .{number}) catch null,
        .boolean => |truth| if (truth) "btrue" else "bfalse",
        else => null,
    };
}
