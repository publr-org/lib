//! GROQ (GROQ-1.revision5, spec.groq.dev): a query from text to value, parsed, validated
//! and evaluated over a dataset. All of the language but its extensions (Portable Text,
//! geo, documents), custom functions, delta mode and `diff::`/`delta::`, and the vendor
//! functions. The conformance suite runs with `zig build conformance -- <suite.ndjson>`.
//!
//! ```zig
//! const groq = @import("publr_groq");
//!
//! var memory: groq.Memory = .{ .documents = documents };
//! var problem: groq.Problem = .{};
//! const query = "*[_type == \"post\"]{ title }";
//! const answer = try groq.execute(arena, query, memory.dataset(), &problem, .{});
//! const json = try groq.values.to_json(arena, answer.value);
//! ```

const std = @import("std");
const syntax = @import("syntax.zig");
const validate_module = @import("validate.zig");
const evaluate_module = @import("evaluate.zig");
const value_module = @import("value.zig");
const dataset_module = @import("dataset.zig");

pub const Value = value_module.Value;
pub const values = value_module;
pub const evaluation = evaluate_module;
pub const datetimes = @import("datetime.zig");
pub const DatasetError = dataset_module.Error;
pub const Dataset = dataset_module.Dataset;
pub const Memory = dataset_module.Memory;
pub const Hint = dataset_module.Hint;
pub const Keep = dataset_module.Keep;
pub const Found = dataset_module.Found;
pub const OrderKey = dataset_module.OrderKey;
pub const OrderedBy = dataset_module.OrderedBy;
pub const Window = dataset_module.Window;
pub const Problem = syntax.Problem;
pub const tree = @import("tree.zig");
pub const parse = syntax.parse;
pub const bind = syntax.bind;
pub const validate = validate_module.validate;

pub const Error = error{ Invalid, OutOfMemory, TooDeep, TooMuchWork, DatasetFailed, OutOfReach };

pub const Options = struct {
    params: value_module.Object = .{},
    now: value_module.Datetime = .{
        .seconds = 0,
    },
    strings_are_references: bool = false,
    work_steps: u64 = std.math.maxInt(u64),
};

pub const Answer = struct {
    value: Value,
    problems: []const evaluate_module.Problem,
};

pub fn execute(
    arena: std.mem.Allocator,
    text: []const u8,
    dataset: Dataset,
    problem: *Problem,
    options: Options,
) Error!Answer {
    std.debug.assert(options.work_steps > 0);

    const query = try syntax.parse(arena, text, problem);

    return run(arena, &query, dataset, problem, options);
}

/// `execute` for a query parsed once and kept (`parse`): its parameters bound, then
/// validated and evaluated.
pub fn run(
    arena: std.mem.Allocator,
    parsed: *const tree.Query,
    dataset: Dataset,
    problem: *Problem,
    options: Options,
) Error!Answer {
    std.debug.assert(options.work_steps > 0);

    const query = try syntax.bind(arena, parsed, options.params, problem);

    try validate_module.validate(arena, &query, options.params, problem);

    var context: evaluate_module.Context = .{
        .arena = arena,
        .query = &query,
        .dataset = dataset,
        .params = options.params,
        .now = options.now,
        .strings_are_references = options.strings_are_references,
        .work_left = options.work_steps,
    };

    const result = try evaluate_module.run(&context);

    return .{
        .value = result,
        .problems = context.problems.items,
    };
}

test "references() matches ids stored as plain strings, never a document's own id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\[{"_id":"t1","_type":"section"},
        \\ {"_id":"soup","_type":"dish","section":["t1"]},
        \\ {"_id":"cake","_type":"dish","section":["t2"]}]
    ;
    const json = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const documents = (try value_module.from_json(arena, json)).array;
    var memory: Memory = .{
        .documents = documents,
    };
    var problem: Problem = .{};
    const answer = try execute(arena, "*[references(\"t1\")]._id", memory.dataset(), &problem, .{
        .strings_are_references = true,
    });

    try std.testing.expectEqual(@as(usize, 1), answer.value.array.len);
    try std.testing.expectEqualStrings("soup", answer.value.array[0].string);

    // Without the option only `{_ref}` objects point anywhere.
    const strict = try execute(arena, "*[references(\"t1\")]._id", memory.dataset(), &problem, .{});

    try std.testing.expectEqual(@as(usize, 0), strict.value.array.len);
}

test {
    _ = @import("tokens.zig");
    _ = @import("value.zig");
    _ = @import("datetime.zig");
    _ = @import("operators.zig");
    _ = @import("syntax.zig");
    _ = @import("text_match.zig");
}
