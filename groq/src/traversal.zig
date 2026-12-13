//! Traversals (GROQ-1.revision5, section 3.11): each step's shape (plain, element, array,
//! projection), how two steps combine (join, map, flat map, inner map), and each step
//! applied to a value. `*[filter]` asks the dataset for candidates, narrowed by the
//! filter's hints.

const std = @import("std");
const tree = @import("tree.zig");
const value_module = @import("value.zig");
const evaluate_module = @import("evaluate.zig");
const hints = @import("hints.zig");
const dataset_module = @import("dataset.zig");
const ordering = @import("ordering.zig");

const Index = tree.Index;
const Step = tree.Step;
const Value = value_module.Value;
const Context = evaluate_module.Context;
const Scope = evaluate_module.Scope;
const Error = evaluate_module.Error;
const depth_max = evaluate_module.depth_max;

/// The traversal of `steps` from the value of `base_index`. `*`, an array literal or a pipe
/// call starts as if `[]` came first (section 7.2).
pub fn traversal_of(
    context: *Context,
    base_index: Index,
    steps: []const Step,
    scope: *const Scope,
    depth: u32,
) Error!Value {
    if (try windowed(context, base_index, steps, scope, depth)) |answer| {
        return answer;
    }

    const from_everything = context.query.node(base_index) == .everything;
    const filtered = from_everything and steps.len > 0 and steps[0] == .filter;
    const base: Value = if (filtered)
        try filtered_everything(context, steps[0].filter, scope, depth)
    else
        try evaluate_module.evaluate(context, base_index, scope, depth);
    // The dataset applied the filter as it read: the steps go on from after it.
    const rest = if (filtered) steps[1..] else steps;
    const implicit = switch (context.query.node(base_index)) {
        .everything, .array, .pipe => true,
        else => false,
    };

    if (implicit) {
        const all = try context.arena.alloc(Step, rest.len + 1);

        all[0] = .array_postfix;
        @memcpy(all[1..], rest);

        return traverse(context, all, base, scope, depth);
    }

    return traverse(context, rest, base, scope, depth);
}

/// Order keys a window is asked with at most: more fall back to sorting every candidate.
const window_keys_max: u32 = 4;

/// What a window is asked of: the filter on `*`, the order, and the steps from the slice or
/// index that cuts it.
const Cut = struct {
    predicate: ?Index,
    ordered: []const Index,
    steps: []const Step,
};

/// `*[filter] | order(keys)` then its steps, or `*[filter]` then its steps, unordered: null
/// for any other shape.
fn cut_of(context: *Context, base_index: Index, steps: []const Step) ?Cut {
    std.debug.assert(base_index < context.query.nodes.len);

    switch (context.query.node(base_index)) {
        .everything => {
            if (steps.len > 0 and steps[0] != .filter) {
                return .{
                    .predicate = null,
                    .ordered = &.{},
                    .steps = steps,
                };
            }

            if (steps.len < 2) {
                return null;
            }

            return .{
                .predicate = steps[0].filter,
                .ordered = &.{},
                .steps = steps[1..],
            };
        },
        .pipe => |pipe| {
            const arguments = pipe.call.arguments;
            const ordered = std.mem.eql(u8, pipe.call.name, "order") and arguments.len > 0 and
                arguments.len <= window_keys_max;

            if (!ordered or steps.len == 0) {
                return null;
            }

            const predicate: ?Index = switch (context.query.node(pipe.base)) {
                .everything => null,
                .traversal => |held| blk: {
                    const one_filter = held.steps.len == 1 and held.steps[0] == .filter;

                    if (context.query.node(held.base) != .everything or !one_filter) {
                        return null;
                    }

                    break :blk held.steps[0].filter;
                },
                else => return null,
            };

            return .{
                .predicate = predicate,
                .ordered = arguments,
                .steps = steps,
            };
        },
        else => return null,
    }
}

/// `*[filter] | order(keys)[start...end]` or `…[index]`, and the same without an order,
/// answered from the dataset's window: only the documents at those positions are read,
/// however many the filter matches. Null when the query has another shape (an order by
/// anything but the document's own attributes, a position counted from the end) or the
/// dataset cannot read in that order; the candidates are then read, sorted and sliced.
fn windowed(
    context: *Context,
    base_index: Index,
    steps: []const Step,
    scope: *const Scope,
    depth: u32,
) Error!?Value {
    std.debug.assert(depth < depth_max);

    const cut = cut_of(context, base_index, steps) orelse return null;
    var keys: [window_keys_max]dataset_module.OrderKey = undefined;

    for (cut.ordered, keys[0..cut.ordered.len]) |argument, *key| {
        const sorted_by, const descending = switch (context.query.node(argument)) {
            .asc => |held| .{ held, false },
            .desc => |held| .{ held, true },
            else => .{ argument, false },
        };

        key.* = switch (context.query.node(sorted_by)) {
            .this_attribute => |name| .{
                .attribute = name,
                .descending = descending,
            },
            else => return null,
        };
    }

    // Positions from the start only: one counted from the end needs the count.
    const start: u64, const end: u64 = switch (cut.steps[0]) {
        .slice => |slice| blk: {
            if (slice.start < 0 or slice.end < 0) {
                return null;
            }

            const last: u64 = @intCast(slice.end);

            break :blk .{ @intCast(slice.start), if (slice.exclusive) last else last + 1 };
        },
        .element => |index| blk: {
            if (index < 0) {
                return null;
            }

            break :blk .{ @intCast(index), @as(u64, @intCast(index)) + 1 };
        },
        else => return null,
    };

    if (cut.ordered.len > 0) {
        const sorted = context.query.node(base_index).pipe;

        try ordering.check(context, sorted.base, cut.ordered, scope, depth);
    }

    const predicate = cut.predicate;
    const given = if (predicate) |each| try hints.of(context, each, scope, depth) else &.{};
    const whole = if (predicate) |each|
        try hints.whole(context, each, scope, depth) != null
    else
        true;
    var filter: Filter = .{
        .context = context,
        .predicate = predicate orelse 0,
        .scope = scope,
        .depth = depth,
    };
    const asked: dataset_module.Window = .{
        .keys = keys[0..cut.ordered.len],
        .start = start,
        .end = @max(start, end),
        .whole = whole,
    };
    const keep: ?dataset_module.Keep = if (predicate != null) filter.keep() else null;
    const found = try context.dataset.window(context.arena, given, keep, asked) orelse {
        return null;
    };

    std.debug.assert(found.len <= asked.end - asked.start);

    // The window holds the positions asked for, from its own first: the step reads them
    // from there, and the steps after it go on as they would.
    const all = try context.arena.alloc(Step, cut.steps.len + 1);

    all[0] = .array_postfix;
    all[1] = switch (cut.steps[0]) {
        .slice => .{
            .slice = .{
                .start = 0,
                .end = @intCast(found.len),
                .exclusive = true,
            },
        },
        .element => .{
            .element = 0,
        },
        else => unreachable,
    };
    @memcpy(all[2..], cut.steps[1..]);

    return try traverse(context, all, .{
        .array = found,
    }, scope, depth);
}

/// `count(*)` or `count(*[filter])` answered by the dataset, when the filter's hints are all
/// of it: no document is read. Null for any other argument, or a dataset that cannot tell,
/// and the documents are read and counted.
pub fn counted(
    context: *Context,
    index: Index,
    scope: *const Scope,
    depth: u32,
) Error!?Value {
    std.debug.assert(index < context.query.nodes.len);

    const predicate: ?Index = switch (context.query.node(index)) {
        .everything => null,
        .traversal => |traversal| blk: {
            const from_everything = context.query.node(traversal.base) == .everything;
            const one_filter = traversal.steps.len == 1 and traversal.steps[0] == .filter;

            if (!from_everything or !one_filter) {
                return null;
            }

            break :blk traversal.steps[0].filter;
        },
        else => return null,
    };
    const given = if (predicate) |filter|
        try hints.whole(context, filter, scope, depth) orelse return null
    else
        &.{};
    const number = try context.dataset.count(context.arena, given) orelse return null;

    return Value.of_number(@floatFromInt(number));
}

/// `*[predicate]`: the candidates the predicate's hints allow, each kept or not by the
/// predicate as the dataset reads it.
fn filtered_everything(
    context: *Context,
    predicate: Index,
    scope: *const Scope,
    depth: u32,
) Error!Value {
    std.debug.assert(predicate < context.query.nodes.len);

    const given = try hints.of(context, predicate, scope, depth);
    var filter: Filter = .{
        .context = context,
        .predicate = predicate,
        .scope = scope,
        .depth = depth,
    };

    return .{
        .array = try context.dataset.candidates(context.arena, given, filter.keep()),
    };
}

const Filter = struct {
    context: *Context,
    predicate: Index,
    scope: *const Scope,
    depth: u32,

    fn keep(filter: *Filter) dataset_module.Keep {
        std.debug.assert(filter.depth < depth_max);

        return .{
            .context = filter,
            .keeps = &keeps,
        };
    }

    fn keeps(opaque_filter: *anyopaque, document: Value) dataset_module.Error!bool {
        const filter: *Filter = @ptrCast(@alignCast(opaque_filter));
        const inner: Scope = .{
            .this = document,
            .parent = filter.scope,
        };

        std.debug.assert(filter.depth < depth_max);

        const matched = try evaluate_module.evaluate(
            filter.context,
            filter.predicate,
            &inner,
            filter.depth,
        );

        return matched.is_true();
    }
};

/// What a run of steps works on and returns: arrays or plain values.
const Class = struct {
    takes_array: bool,
    gives_array: bool,
};

const Mode = enum { join, map, flat_map, inner_map };

fn class_of(steps: []const Step) Class {
    std.debug.assert(steps.len > 0);

    var class = own_class(steps[steps.len - 1]);
    var index = steps.len - 1;

    while (index > 0) {
        index -= 1;
        class = combined(steps[index], class).class;
    }

    return class;
}

fn own_class(step: Step) Class {
    std.debug.assert(step != .element or @abs(step.element) <= 9_000_000_000_000_000);

    return switch (step.shape()) {
        .plain, .projection => .{
            .takes_array = false,
            .gives_array = false,
        },
        .element => .{
            .takes_array = true,
            .gives_array = false,
        },
        .array => .{
            .takes_array = true,
            .gives_array = true,
        },
    };
}

/// How a step combines with the run after it (TraversalPlain, TraversalArray,
/// TraversalArraySource, TraversalArrayTarget), and what the two together are.
fn combined(first: Step, rest: Class) struct {
    mode: Mode,
    class: Class,
} {
    std.debug.assert(first != .element or @abs(first.element) <= 9_000_000_000_000_000);

    return switch (first.shape()) {
        .plain => .{
            .mode = .join,
            .class = .{
                .takes_array = false,
                .gives_array = rest.gives_array,
            },
        },
        .element => .{
            .mode = .join,
            .class = .{
                .takes_array = true,
                .gives_array = rest.gives_array,
            },
        },
        .array => if (rest.takes_array)
            .{
                .mode = .join,
                .class = .{
                    .takes_array = true,
                    .gives_array = rest.gives_array,
                },
            }
        else
            .{
                .mode = if (rest.gives_array) .flat_map else .map,
                .class = .{
                    .takes_array = true,
                    .gives_array = true,
                },
            },
        .projection => if (rest.takes_array)
            .{
                .mode = .inner_map,
                .class = .{
                    .takes_array = true,
                    .gives_array = rest.gives_array,
                },
            }
        else
            .{
                .mode = .join,
                .class = .{
                    .takes_array = false,
                    .gives_array = rest.gives_array,
                },
            },
    };
}

fn traverse(
    context: *Context,
    steps: []const Step,
    base: Value,
    scope: *const Scope,
    depth: u32,
) Error!Value {
    if (depth >= depth_max) {
        return error.TooDeep;
    }

    if (steps.len == 0) {
        return base;
    }

    if (steps.len == 1) {
        return apply(context, steps[0], base, scope, depth);
    }

    const rest = steps[1..];
    const mode = combined(steps[0], class_of(rest)).mode;
    const inner = depth + 1;

    switch (mode) {
        .join => {
            const stepped = try apply(context, steps[0], base, scope, inner);

            return traverse(context, rest, stepped, scope, inner);
        },
        .map, .flat_map => {
            const stepped = try apply(context, steps[0], base, scope, inner);

            if (stepped != .array) {
                return .null;
            }

            var items: std.ArrayList(Value) = .empty;

            for (stepped.array) |item| {
                const each = try traverse(context, rest, item, scope, inner);

                // Flat-mapped results that are not arrays are kept as they are, as the
                // conformance suite has it (`integers[].attr[]` is `[null, null, null]`).
                if (mode == .flat_map and each == .array) {
                    try items.appendSlice(context.arena, each.array);
                } else {
                    try items.append(context.arena, each);
                }
            }

            return .{
                .array = items.items,
            };
        },
        .inner_map => {
            if (base != .array) {
                return .null;
            }

            const mapped = try context.arena.alloc(Value, base.array.len);

            for (base.array, mapped) |item, *each| {
                each.* = try apply(context, steps[0], item, scope, inner);
            }

            return traverse(context, rest, .{
                .array = mapped,
            }, scope, inner);
        },
    }
}

fn apply(context: *Context, step: Step, base: Value, scope: *const Scope, depth: u32) Error!Value {
    std.debug.assert(context.query.root < context.query.nodes.len);

    return switch (step) {
        .attribute => |name| evaluate_module.attribute_of(base, name),
        .element => |index| element_of(base, index),
        .slice => |slice| slice_of(base, slice.start, slice.end, slice.exclusive),
        .filter => |predicate| filter_of(context, base, predicate, scope, depth),
        .array_postfix => if (base == .array) base else .null,
        .projection => |attributes| {
            if (base != .object) {
                return .null;
            }

            const inner: Scope = .{
                .this = base,
                .parent = scope,
            };

            return evaluate_module.object_of(context, attributes, &inner, depth);
        },
        .dereference => |name| dereference_of(context, base, name),
        .bracket => unreachable,
    };
}

fn element_of(base: Value, given: i64) Value {
    std.debug.assert(base != .number or std.math.isFinite(base.number));

    if (base != .array) {
        return .null;
    }

    const length: i64 = @intCast(base.array.len);
    const index = if (given < 0) given + length else given;

    if (index < 0 or index >= length) {
        return .null;
    }

    return base.array[@intCast(index)];
}

/// A negative end counts from the back; the inclusive end moves one on; both are then
/// held within the array, and nothing is taken when the start is not before the end.
fn slice_of(base: Value, start_given: i64, end_given: i64, exclusive: bool) Value {
    std.debug.assert(base != .number or std.math.isFinite(base.number));

    if (base != .array) {
        return .null;
    }

    const length: i64 = @intCast(base.array.len);
    var start = if (start_given < 0) start_given + length else start_given;
    var end = if (end_given < 0) end_given + length else end_given;

    if (!exclusive) {
        end += 1;
    }

    start = std.math.clamp(start, 0, length);
    end = std.math.clamp(end, 0, length);

    if (start >= end) {
        return .{
            .array = &.{},
        };
    }

    return .{
        .array = base.array[@intCast(start)..@intCast(end)],
    };
}

fn filter_of(
    context: *Context,
    base: Value,
    predicate: Index,
    scope: *const Scope,
    depth: u32,
) Error!Value {
    if (base != .array) {
        return base;
    }

    var kept: std.ArrayList(Value) = .empty;

    for (base.array) |item| {
        const inner: Scope = .{
            .this = item,
            .parent = scope,
        };
        const matched = try evaluate_module.evaluate(context, predicate, &inner, depth);

        if (matched.is_true()) {
            try kept.append(context.arena, item);
        }
    }

    return .{
        .array = kept.items,
    };
}

fn dereference_of(context: *Context, base: Value, name: ?[]const u8) Error!Value {
    std.debug.assert(context.query.root < context.query.nodes.len);

    const id: []const u8 = switch (base) {
        .object => |object| blk: {
            const reference = object.get("_ref") orelse return .null;

            break :blk if (reference == .string) reference.string else return .null;
        },
        .string => |text| if (context.strings_are_references) text else return .null,
        else => return .null,
    };
    const found = switch (try context.dataset.find(context.arena, id)) {
        .document => |document| document,
        .missing => return .null,
        .unreadable => |reason| {
            try context.problems.append(context.arena, .{
                .id = id,
                .reason = reason,
            });
            return .null;
        },
    };

    if (name) |attribute| {
        return evaluate_module.attribute_of(found, attribute);
    }

    return found;
}
