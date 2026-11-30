//! TESTS.md §1 — `affected(keys) → artifacts`: the question the index
//! exists to answer.
const std = @import("std");
const helper = @import("helper.zig");

test "1.1 direct dependents" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/a", &.{"entry:1"});
    try world.index.record("/b", &.{"entry:2"});
    try world.expect_affected(&.{"entry:1"}, &.{"/a"});
}

test "1.2 several keys, union, each artifact once" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/a", &.{"entry:1"});
    try world.index.record("/b", &.{ "entry:1", "entry:2" });
    try world.index.record("/c", &.{"entry:2"});
    try world.expect_affected(&.{ "entry:1", "entry:2" }, &.{ "/a", "/b", "/c" });
}

test "1.3 unknown key" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/a", &.{"entry:1"});
    try world.expect_affected(&.{"entry:999"}, &.{});
}

test "1.4 145 dependents, exact" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    var buffer: [64]u8 = undefined;
    for (0..145) |i| {
        try world.index.record(try std.fmt.bufPrint(&buffer, "/posts/a{d}", .{i}), &.{"author:3"});
    }
    for (0..55) |i| {
        try world.index.record(try std.fmt.bufPrint(&buffer, "/posts/b{d}", .{i}), &.{"author:4"});
    }
    const artifacts = try world.index.affected(world.arena(), &.{"author:3"});
    try std.testing.expectEqual(@as(usize, 145), artifacts.len);
    for (artifacts) |artifact| {
        try std.testing.expect(std.mem.startsWith(u8, artifact, "/posts/a"));
    }
}

test "1.5 nested references recorded flat" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/posts/hello", &.{ "entry:7", "entry:3", "entry:1", "entry:9" });
    try world.expect_affected(&.{"entry:1"}, &.{"/posts/hello"});
}

test "1.6 a field key is narrower than its entry key" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/a", &.{"field:3:name"});
    try world.index.record("/b", &.{"field:3:bio"});
    try world.expect_affected(&.{"field:3:bio"}, &.{"/b"});
}

test "1.7 type key covers open result sets" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/posts", &.{"type:post"});
    try world.index.record("/posts/hello", &.{"entry:7"});
    try world.expect_affected(&.{"type:post"}, &.{"/posts"});
}

test "1.8 tag key is just a key" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/a", &.{"tag:nav"});
    try world.expect_affected(&.{"tag:nav"}, &.{"/a"});
}

test "1.9 order is stable" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/b", &.{"entry:1"});
    try world.index.record("/a", &.{"entry:1"});
    try world.index.record("/c", &.{"entry:1"});
    try world.expect_affected(&.{"entry:1"}, &.{ "/a", "/b", "/c" });
}

test "1.x an artifact's own keys: affected the other way round" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    try world.index.record("/posts/hello", &.{ "entry:7", "entry:3", "type:post" });
    try world.index.record("/b", &.{"entry:3"});

    const keys = try world.index.keys_of(world.arena(), "/posts/hello");
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqualStrings("entry:3", keys[0]);
    try std.testing.expectEqualStrings("type:post", keys[2]);

    // Recorded again: replaced, not added to; never recorded: none.
    try world.index.record("/posts/hello", &.{"entry:1"});
    try std.testing.expectEqual(@as(usize, 1), (try world.index.keys_of(world.arena(), "/posts/hello")).len);
    try std.testing.expectEqual(@as(usize, 0), (try world.index.keys_of(world.arena(), "/nowhere")).len);
}

/// Every page of `affected_page`, joined: what one `affected` answers.
fn all_pages(world: *helper.World, keys: []const []const u8, limit: u32) ![]const []const u8 {
    var joined: std.ArrayList([]const u8) = .empty;
    var after: []const u8 = "";
    var pages: usize = 0;
    while (true) : (pages += 1) {
        try std.testing.expect(pages < 1_000);
        const page = try world.index.affected_page(world.arena(), keys, after, limit);
        try std.testing.expect(page.artifacts.len <= limit);
        try joined.appendSlice(world.arena(), page.artifacts);
        if (page.next.len == 0) break;
        try std.testing.expectEqual(@as(usize, limit), page.artifacts.len);
        try std.testing.expectEqualStrings(page.artifacts[page.artifacts.len - 1], page.next);
        after = page.next;
    }
    return joined.items;
}

test "1.10 pages join to the whole answer, each once, sorted" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    var buffer: [64]u8 = undefined;
    // Three keys whose dependents interleave and overlap.
    for (0..97) |i| {
        const name = try std.fmt.bufPrint(&buffer, "/p{d}", .{i});
        if (i % 2 == 0) try world.index.record(name, &.{"entry:1"});
        if (i % 3 == 0) try world.index.record(name, &.{ "entry:1", "entry:2" });
        if (i % 5 == 0) try world.index.record(name, &.{"type:post"});
    }
    try world.index.record("/other", &.{"entry:9"});

    const keys: []const []const u8 = &.{ "entry:1", "entry:2", "type:post", "entry:404" };
    const whole = try world.index.affected(world.arena(), keys);
    for ([_]u32{ 1, 2, 7, 10, 1_000 }) |limit| {
        const joined = try all_pages(&world, keys, limit);
        try std.testing.expectEqual(whole.len, joined.len);
        for (whole, joined) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

test "1.11 a page past a name no longer recorded starts where it would sort" {
    var world: helper.World = undefined;
    try world.open(.{});
    defer world.close();
    for ([_][]const u8{ "/a", "/b", "/c", "/d" }) |name| try world.index.record(name, &.{"entry:1"});

    const first = try world.index.affected_page(world.arena(), &.{"entry:1"}, "", 2);
    try std.testing.expectEqualStrings("/b", first.next);
    try world.index.forget("/b");

    const second = try world.index.affected_page(world.arena(), &.{"entry:1"}, first.next, 2);
    try std.testing.expectEqual(@as(usize, 2), second.artifacts.len);
    try std.testing.expectEqualStrings("/c", second.artifacts[0]);
    try std.testing.expectEqualStrings("/d", second.artifacts[1]);
    try std.testing.expectEqual(@as(usize, 0), second.next.len);

    // An exact last page says none follow; a page past the end is empty.
    const exact = try world.index.affected_page(world.arena(), &.{"entry:1"}, "/a", 2);
    try std.testing.expectEqual(@as(usize, 0), exact.next.len);
    const past = try world.index.affected_page(world.arena(), &.{"entry:1"}, "/d", 2);
    try std.testing.expectEqual(@as(usize, 0), past.artifacts.len);
    try std.testing.expectEqual(@as(usize, 0), past.next.len);

    try std.testing.expectError(error.InvalidLimit, world.index.affected_page(world.arena(), &.{"entry:1"}, "", 0));
}
