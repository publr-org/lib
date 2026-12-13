//! What an `order()` sorts by, read from the query before any document is: the fields of the
//! documents it sorts, through the projections and references between them, for a dataset
//! that keeps some fields no order may read (`Dataset.VTable.ordered`).

const std = @import("std");
const tree = @import("tree.zig");
const dataset_module = @import("dataset.zig");
const evaluate_module = @import("evaluate.zig");
const hints = @import("hints.zig");

const Index = tree.Index;
const Context = evaluate_module.Context;
const Error = evaluate_module.Error;
const OrderedBy = dataset_module.OrderedBy;

const depth_max: u32 = 32;

/// The fields sorted by, worked back from the order to the documents it starts from.
const Names = struct {
    items: std.ArrayList(OrderedBy) = .empty,
    /// Read behind a `->` whose field is not reached yet.
    followed: bool = false,
};

/// Asks the dataset whether the documents of `base` may be put in order by `arguments`.
pub fn check(
    context: *Context,
    base: Index,
    arguments: []const Index,
    scope: *const evaluate_module.Scope,
    depth: u32,
) Error!void {
    if (context.dataset.vtable.ordered == null) {
        return;
    }

    var names: Names = .{};

    for (arguments) |argument| {
        try read(context, argument, &names.items, null, 0);
    }

    var at = base;

    for (0..depth_max) |_| {
        if (names.items.items.len == 0) {
            return;
        }

        switch (context.query.node(at)) {
            .group => |inner| at = inner,
            .pipe => |pipe| at = pipe.base,
            .everything => return ask(context, &.{}, &names),
            .traversal => |held| {
                const all = context.query.node(held.base) == .everything;
                const filtered = all and held.steps.len > 0 and held.steps[0] == .filter;
                var left = held.steps.len;

                while (left > @intFromBool(filtered)) {
                    left -= 1;
                    try back(context, held.steps[left], &names);
                }

                if (filtered) {
                    const given = try hints.of(context, held.steps[0].filter, scope, depth);

                    return ask(context, given, &names);
                }

                at = held.base;
            },
            // A field of the document around the order: its type is there to read.
            .this_attribute => |name| {
                try back(context, .{
                    .attribute = name,
                }, &names);

                const kind = evaluate_module.attribute_of(scope.this, "_type");

                return ask(context, if (kind == .string) &.{.{
                    .attribute = "_type",
                    .values = &.{kind},
                }} else &.{}, &names);
            },
            else => return,
        }
    }
}

fn ask(context: *Context, given: []const dataset_module.Hint, names: *const Names) Error!void {
    std.debug.assert(given.len <= 64);

    if (names.items.items.len == 0) {
        return;
    }

    const asking = context.dataset.vtable.ordered.?;

    return asking(context.dataset.context, context.arena, given, names.items.items);
}

/// One step back: what the names read before it was taken.
fn back(context: *Context, step: tree.Step, names: *Names) Error!void {
    std.debug.assert(step != .bracket);

    switch (step) {
        .element, .slice, .filter, .array_postfix, .bracket => {},
        .attribute => |name| {
            if (names.followed) {
                for (names.items.items) |*each| {
                    each.via = if (each.via == .none) .{
                        .field = name,
                    } else .unknown;
                }

                names.followed = false;
            } else {
                // Inside the field's own value: the order reads the field.
                names.items.clearRetainingCapacity();
                try names.items.append(context.arena, .{
                    .attribute = name,
                });
            }
        },
        .dereference => |name| {
            if (name) |attribute| {
                names.items.clearRetainingCapacity();
                try names.items.append(context.arena, .{
                    .attribute = attribute,
                });
            } else if (names.followed) {
                for (names.items.items) |*each| {
                    each.via = .unknown;
                }
            }

            names.followed = true;
        },
        .projection => |attributes| {
            var before: std.ArrayList(OrderedBy) = .empty;

            for (names.items.items) |each| {
                const key = if (each.via == .field) each.via.field else each.attribute;
                const from = made_of(attributes, key) orelse {
                    try before.append(context.arena, each);
                    continue;
                };

                if (each.via != .none) {
                    try before.append(context.arena, .{
                        .attribute = each.attribute,
                        .via = .unknown,
                    });
                    continue;
                }

                try read(context, from, &before, each.inner, 0);
            }

            names.items = before;
        },
    }
}

/// What a projection makes `key` of; null when it is not named there, and is the field
/// itself if it is there at all.
fn made_of(attributes: []const tree.Attribute, key: []const u8) ?Index {
    std.debug.assert(attributes.len < 1 << 16);

    for (attributes) |attribute| {
        switch (attribute) {
            .keyed, .derived => |entry| if (std.mem.eql(u8, entry.key, key)) {
                return entry.value;
            },
            .spread, .conditional => {},
        }
    }

    return null;
}

/// Every field of the document an expression reads, added to `into`: of an expression read
/// only in part, `inner` is the part.
fn read(
    context: *Context,
    index: Index,
    into: *std.ArrayList(OrderedBy),
    inner: ?[]const u8,
    depth: u32,
) Error!void {
    std.debug.assert(index < context.query.nodes.len);

    if (depth > depth_max) {
        return error.TooDeep;
    }

    const under = depth + 1;

    switch (context.query.node(index)) {
        .this_attribute => |name| try into.append(context.arena, .{
            .attribute = name,
            .inner = inner,
        }),
        .asc, .desc, .group, .not_, .negate, .positive => |held| {
            try read(context, held, into, inner, under);
        },
        .binary => |binary| {
            try read(context, binary.left, into, null, under);
            try read(context, binary.right, into, null, under);
        },
        .pair => |pair| {
            try read(context, pair.first, into, inner, under);
            try read(context, pair.second, into, inner, under);
        },
        .range => |range| {
            try read(context, range.start, into, null, under);
            try read(context, range.end, into, null, under);
        },
        .array => |elements| for (elements) |element| {
            try read(context, element.value, into, inner, under);
        },
        .object => |attributes| for (attributes) |attribute| {
            switch (attribute) {
                .keyed, .derived => |entry| {
                    if (inner == null or std.mem.eql(u8, entry.key, inner.?)) {
                        try read(context, entry.value, into, null, under);
                    }
                },
                .spread, .conditional => {},
            }
        },
        .call => |call| for (call.arguments) |argument| {
            try read(context, argument, into, inner, under);
        },
        .pipe => |pipe| try read(context, pipe.base, into, inner, under),
        .traversal => |held| try read_steps(context, held.base, held.steps, into, inner, under),
        else => {},
    }
}

/// The fields a traversal reads: its first one, or, behind a reference, the one read of the
/// record it points at.
fn read_steps(
    context: *Context,
    base: Index,
    steps: []const tree.Step,
    into: *std.ArrayList(OrderedBy),
    inner: ?[]const u8,
    depth: u32,
) Error!void {
    std.debug.assert(depth > 0);

    var names: std.ArrayList(OrderedBy) = .empty;

    try read(context, base, &names, read_next(context, steps, inner), depth);

    for (steps, 0..) |step, position| {
        if (step != .dereference) {
            continue;
        }

        // The whole record: nothing of it is put in order.
        const behind = step.dereference orelse
            read_next(context, steps[position + 1 ..], inner) orelse return;

        for (names.items) |*name| {
            name.via = if (name.via == .none) .{
                .field = name.attribute,
            } else .unknown;
            name.attribute = behind;
        }
    }

    try into.appendSlice(context.arena, names.items);
}

/// The field the steps read first of what they are given; `inner` when none of them does.
fn read_next(context: *Context, steps: []const tree.Step, inner: ?[]const u8) ?[]const u8 {
    std.debug.assert(steps.len < 1 << 16);

    for (steps, 0..) |step, position| {
        switch (step) {
            .element, .slice, .filter, .array_postfix, .bracket => {},
            .attribute => |name| return name,
            .dereference => return null,
            .projection => |attributes| {
                const key = read_next(context, steps[position + 1 ..], inner) orelse return null;
                const from = made_of(attributes, key) orelse return key;

                return switch (context.query.node(from)) {
                    .this_attribute => |name| name,
                    else => key,
                };
            },
        }
    }

    return inner;
}
