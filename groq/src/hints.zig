//! What a filter on `*` says about the documents it can match, for a dataset to read fewer:
//! its top-level `&&` clauses `attribute == value`, `attribute in [values]` and `attribute <
//! value` (or `<=`, `>`, `>=`) whose value does not depend on the document (a literal, a
//! `$param`, `^.field`, `now()`). The filter is still
//! applied in full afterwards; hints only narrow.

const std = @import("std");
const tree = @import("tree.zig");
const value_module = @import("value.zig");
const evaluate_module = @import("evaluate.zig");
const dataset_module = @import("dataset.zig");

const Index = tree.Index;
const Value = value_module.Value;
const Hint = dataset_module.Hint;
const Context = evaluate_module.Context;
const Scope = evaluate_module.Scope;

pub const hints_max: u32 = 16;

pub fn of(
    context: *Context,
    predicate: Index,
    scope: *const Scope,
    depth: u32,
) evaluate_module.Error![]const Hint {
    const read = try read_hints(context, predicate, scope, depth);

    return read.hints;
}

/// The hints when they say all the filter does: every top-level `&&` clause one of them.
/// A dataset can then answer for the filter without reading a document (`count`); null
/// when any clause is something else.
pub fn whole(
    context: *Context,
    predicate: Index,
    scope: *const Scope,
    depth: u32,
) evaluate_module.Error!?[]const Hint {
    const read = try read_hints(context, predicate, scope, depth);

    return if (read.whole) read.hints else null;
}

const Read = struct {
    hints: []const Hint,
    /// Every clause became a hint.
    whole: bool,
};

fn read_hints(
    context: *Context,
    predicate: Index,
    scope: *const Scope,
    depth: u32,
) evaluate_module.Error!Read {
    var whole_filter = true;
    var found: std.ArrayList(Hint) = .empty;
    var pending: [64]Index = undefined;
    var count: u32 = 1;

    pending[0] = predicate;

    // A document's own scope: `^` inside the filter is the scope the filter runs in.
    const element: Scope = .{
        .this = .null,
        .parent = scope,
    };

    while (count > 0 and found.items.len < hints_max) {
        count -= 1;

        const node = context.query.node(pending[count]);

        // The same for every document: true says nothing, anything else keeps none, which
        // is the filter's to find.
        if (node != .literal and constant(context, pending[count], 0)) {
            const held = try evaluate_module.evaluate(context, pending[count], &element, depth);

            whole_filter = whole_filter and held.is_true();
            continue;
        }

        switch (node) {
            .group => |inner| {
                pending[count] = inner;
                count += 1;
            },
            .binary => |binary| switch (binary.operator) {
                .and_ => if (count + 2 <= pending.len) {
                    pending[count] = binary.left;
                    pending[count + 1] = binary.right;
                    count += 2;
                } else {
                    whole_filter = false;
                },
                .equal, .in_ => if (try hint_of(context, binary, &element, depth)) |hint| {
                    try found.append(context.arena, hint);
                } else {
                    whole_filter = false;
                },
                .less, .less_equal, .greater, .greater_equal, .match => {
                    if (try bound_of(context, binary, &element, depth)) |hint| {
                        try found.append(context.arena, hint);
                        // Which words match is the filter's to decide.
                        whole_filter = whole_filter and hint.operator != .match;
                    } else {
                        whole_filter = false;
                    }
                },
                .or_ => switch (try sides_of(context, pending[count], scope, depth)) {
                    // One side always true: the clause lets every document through.
                    .always => {},
                    // The others are never true: this one says it all.
                    .one => |side| {
                        pending[count] = side;
                        count += 1;
                    },
                    .either => |hint| {
                        whole_filter = false;
                        try found.append(context.arena, hint);
                    },
                    .unknown => whole_filter = false,
                },
                else => whole_filter = false,
            },
            else => whole_filter = false,
        }
    }

    return .{
        .hints = found.items,
        // Clauses left unread past the most hints are not said.
        .whole = whole_filter and count == 0,
    };
}

/// The sides of an `||` at most: more say nothing.
const alternatives_max: u32 = 8;

const Sides = union(enum) {
    always,
    one: Index,
    either: Hint,
    unknown,
};

/// What an `||` says: `slug == $slug || group == $group`, both sides' hints when each says
/// something. A side that is the same for every document (`$query == ""`) either lets them
/// all through or is as if it were not there.
fn sides_of(
    context: *Context,
    index: Index,
    scope: *const Scope,
    depth: u32,
) evaluate_module.Error!Sides {
    std.debug.assert(index < context.query.nodes.len);

    const element: Scope = .{
        .this = .null,
        .parent = scope,
    };
    var sides: [alternatives_max]Index = undefined;
    var pending: [alternatives_max]Index = undefined;
    var waiting: u32 = 1;
    var count: u32 = 0;

    pending[0] = index;

    while (waiting > 0) {
        waiting -= 1;

        const side = pending[waiting];

        if (constant(context, side, 0)) {
            const held = try evaluate_module.evaluate(context, side, &element, depth);

            if (held.is_true()) {
                return .always;
            }

            continue;
        }

        const node = context.query.node(side);

        if (node == .group) {
            pending[waiting] = node.group;
            waiting += 1;
        } else if (node == .binary and node.binary.operator == .or_) {
            if (waiting + 2 > pending.len) {
                return .unknown;
            }

            pending[waiting] = node.binary.left;
            pending[waiting + 1] = node.binary.right;
            waiting += 2;
        } else {
            if (count == sides.len) {
                return .unknown;
            }

            sides[count] = side;
            count += 1;
        }
    }

    if (count == 0) {
        return .unknown;
    }

    if (count == 1) {
        return .{
            .one = sides[0],
        };
    }

    const alternatives = try context.arena.alloc([]const Hint, count);

    for (sides[0..count], alternatives) |side, *said| {
        said.* = (try read_hints(context, side, scope, depth)).hints;

        // A side that says nothing lets any document through.
        if (said.len == 0) {
            return .unknown;
        }
    }

    return .{
        .either = .{
            .attribute = "",
            .values = &.{},
            .operator = .either,
            .alternatives = alternatives,
        },
    };
}

/// `attribute > value` and the like, or the same the other way round.
fn bound_of(
    context: *Context,
    binary: @FieldType(tree.Node, "binary"),
    element: *const Scope,
    depth: u32,
) evaluate_module.Error!?Hint {
    const left = context.query.node(binary.left);
    const right = context.query.node(binary.right);
    const field_first = left == .this_attribute and constant(context, binary.right, 0);
    const field_second = right == .this_attribute and constant(context, binary.left, 0);

    const matched = binary.operator == .match;

    if (!field_first and (matched or !field_second)) {
        return null;
    }

    const other = if (field_first) binary.right else binary.left;
    const held = try evaluate_module.evaluate(context, other, element, depth);

    if (held != .string and (matched or held != .number)) {
        return null;
    }

    const one = try context.arena.alloc(Value, 1);

    one[0] = held;

    return .{
        .attribute = if (field_first) left.this_attribute else right.this_attribute,
        .values = one,
        .operator = switch (binary.operator) {
            .less => if (field_first) .less else .greater,
            .less_equal => if (field_first) .less_equal else .greater_equal,
            .greater => if (field_first) .greater else .less,
            .greater_equal => if (field_first) .greater_equal else .less_equal,
            .match => .match,
            else => unreachable,
        },
    };
}

fn hint_of(
    context: *Context,
    binary: @FieldType(tree.Node, "binary"),
    element: *const Scope,
    depth: u32,
) evaluate_module.Error!?Hint {
    const left = context.query.node(binary.left);
    const right = context.query.node(binary.right);
    var attribute: []const u8 = undefined;
    var other: Index = undefined;

    const field_first = left == .this_attribute and constant(context, binary.right, 0);
    const field_second = right == .this_attribute and constant(context, binary.left, 0);

    if (binary.operator == .in_ and !field_first and field_second) {
        return held_by(context, binary.left, right.this_attribute, element, depth);
    }

    if (field_first) {
        attribute = left.this_attribute;
        other = binary.right;
    } else if (field_second) {
        attribute = right.this_attribute;
        other = binary.left;
    } else {
        return null;
    }

    const held = try evaluate_module.evaluate(context, other, element, depth);

    if (binary.operator == .equal) {
        if (!scalar(held)) {
            return null;
        }

        const one = try context.arena.alloc(Value, 1);

        one[0] = held;

        return .{
            .attribute = attribute,
            .values = one,
        };
    }

    if (held != .array) {
        return null;
    }

    for (held.array) |item| {
        if (!scalar(item)) {
            return null;
        }
    }

    return .{
        .attribute = attribute,
        .values = held.array,
    };
}

/// `$id in category`: the attribute an array holding the one value, which is no array.
fn held_by(
    context: *Context,
    other: Index,
    attribute: []const u8,
    element: *const Scope,
    depth: u32,
) evaluate_module.Error!?Hint {
    std.debug.assert(other < context.query.nodes.len);
    std.debug.assert(attribute.len > 0);

    const held = try evaluate_module.evaluate(context, other, element, depth);

    if (!scalar(held)) {
        return null;
    }

    const one = try context.arena.alloc(Value, 1);

    one[0] = held;

    return .{
        .attribute = attribute,
        .values = one,
        .operator = .holds,
    };
}

/// Whether a clause reads nothing of the document: parameters, literals, what is around the
/// filter, compared and joined. `$query == ""` is one.
fn constant(context: *Context, index: Index, depth: u32) bool {
    std.debug.assert(index < context.query.nodes.len);

    if (depth > 16) {
        return false;
    }

    return switch (context.query.node(index)) {
        .binary => |binary| constant(context, binary.left, depth + 1) and
            constant(context, binary.right, depth + 1),
        .not_, .group => |inner| constant(context, inner, depth + 1),
        else => outer(context, index, depth),
    };
}

fn scalar(value: Value) bool {
    return value == .string or value == .number or value == .boolean;
}

/// Whether a value is the same for every document: no `@`, no attribute of the document.
fn outer(context: *Context, index: Index, depth: u32) bool {
    std.debug.assert(context.query.root < context.query.nodes.len);

    if (depth > 16) {
        return false;
    }

    return switch (context.query.node(index)) {
        .literal, .param => true,
        .parent => true,
        .group => |inner| outer(context, inner, depth + 1),
        .negate, .positive => |inner| outer(context, inner, depth + 1),
        .array => |elements| all_outer(context, elements, depth),
        .call => |called| called.arguments.len == 0 and std.mem.eql(u8, called.name, "now"),
        .traversal => |traversal| context.query.node(traversal.base) == .parent and
            only_attributes(traversal.steps),
        else => false,
    };
}

fn all_outer(context: *Context, elements: []const tree.Element, depth: u32) bool {
    std.debug.assert(depth <= 16);

    for (elements) |element| {
        if (!outer(context, element.value, depth + 1)) {
            return false;
        }
    }

    return true;
}

/// `^.author.name`: attribute steps only.
fn only_attributes(steps: []const tree.Step) bool {
    std.debug.assert(steps.len > 0);

    for (steps) |step| {
        if (step != .attribute) {
            return false;
        }
    }

    return true;
}
