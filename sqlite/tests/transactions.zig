//! The scoped-transaction contract: commit persists, rollback discards,
//! nesting via savepoints, and the defer-rollback shape.
const std = @import("std");
const sqlite = @import("publr_sqlite");

const Database = sqlite.Database;

test "commit persists, rollback discards, nesting via savepoints" {
    var runtime = try sqlite.Runtime.init(.{});
    defer runtime.deinit();

    var db = try Database.open(&runtime, ":memory:", .{});
    defer db.close();

    try db.exec("CREATE TABLE t (n INTEGER)");

    var outer = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (1)");

    var inner = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (2)");
    inner.rollback();

    var inner_two = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (3)");
    try inner_two.commit();

    try outer.commit();
    try std.testing.expectEqual(@as(u32, 0), db.transaction_depth);
    try expect_count(&db, 2);

    var rolled = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (4)");
    rolled.rollback();
    try expect_count(&db, 2);
}

test "defer rollback after commit is a no-op" {
    var runtime = try sqlite.Runtime.init(.{});
    defer runtime.deinit();

    var db = try Database.open(&runtime, ":memory:", .{});
    defer db.close();

    try db.exec("CREATE TABLE t (n INTEGER)");

    {
        var transaction = try db.transaction();
        defer transaction.rollback();

        try db.exec("INSERT INTO t (n) VALUES (1)");
        try transaction.commit();
    }

    try std.testing.expectEqual(@as(u32, 0), db.transaction_depth);
    try expect_count(&db, 1);
}

test "outer rollback discards an inner committed savepoint" {
    var runtime = try sqlite.Runtime.init(.{});
    defer runtime.deinit();

    var db = try Database.open(&runtime, ":memory:", .{});
    defer db.close();

    try db.exec("CREATE TABLE t (n INTEGER)");

    var outer = try db.transaction();
    var inner = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (1)");
    try inner.commit();
    outer.rollback();

    try expect_count(&db, 0);
}

test "constraint inside a transaction rolls the whole write back" {
    var runtime = try sqlite.Runtime.init(.{});
    defer runtime.deinit();

    var db = try Database.open(&runtime, ":memory:", .{});
    defer db.close();

    try db.exec("CREATE TABLE t (name TEXT NOT NULL UNIQUE)");
    try db.exec("INSERT INTO t (name) VALUES ('taken')");

    const failed = write_pair(&db);
    try std.testing.expectError(error.Constraint, failed);
    try std.testing.expectEqual(@as(u32, 0), db.transaction_depth);
    try expect_count(&db, 1);
}

fn write_pair(db: *Database) sqlite.Error!void {
    var transaction = try db.transaction();
    defer transaction.rollback();

    try db.exec("INSERT INTO t (name) VALUES ('fresh')");
    try db.exec("INSERT INTO t (name) VALUES ('taken')");

    try transaction.commit();
}

fn expect_count(db: *Database, expected: i64) !void {
    std.debug.assert(expected >= 0);
    std.debug.assert(db.transaction_depth == 0);

    var select = try db.prepare("SELECT count(*) FROM t");
    defer select.finalize();

    try std.testing.expect(try select.step());
    try std.testing.expectEqual(expected, select.read_int());
}

test "a transaction put off locks nothing until its first statement, then is whole" {
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const folder = try scratch.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(folder);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ folder, "late.db" });
    defer std.testing.allocator.free(path);

    var runtime = try sqlite.Runtime.init(.{});
    defer runtime.deinit();
    var db = try Database.open(&runtime, path, .{});
    defer db.close();
    var other = try Database.open(&runtime, path, .{});
    defer other.close();

    try db.exec("PRAGMA journal_mode = WAL");
    try db.exec("CREATE TABLE t (n INTEGER)");

    var late = db.transaction_late(0);

    try std.testing.expectEqual(@as(u32, 1), db.transaction_depth);
    // Open, but not begun: someone else writes, and it then reads what they wrote.
    try other.exec("INSERT INTO t (n) VALUES (1)");
    {
        var select = try db.prepare("SELECT count(*) FROM t");
        defer select.finalize();

        try std.testing.expect(try select.step());
        try std.testing.expectEqual(@as(i64, 1), select.read_int());
    }
    // Begun by that read: nobody writes between it and what is written from it.
    try std.testing.expectError(error.Busy, other.exec("INSERT INTO t (n) VALUES (2)"));
    try db.exec("INSERT INTO t (n) VALUES (3)");
    late.rollback();
    try expect_count(&db, 1);

    // One nested inside begins it too, and its own rollback undoes only itself.
    var outer = db.transaction_late(0);
    var inner = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (4)");
    inner.rollback();
    try db.exec("INSERT INTO t (n) VALUES (5)");
    try outer.commit();
    try expect_count(&db, 2);

    // The lock refused when it begins: said, still open, and begun by the next statement.
    var held = try other.transaction();
    var refused = db.transaction_late(0);
    try std.testing.expectError(error.Busy, db.prepare("SELECT n FROM t"));
    try std.testing.expectEqual(@as(u32, 1), db.transaction_depth);
    try std.testing.expect(db.late_refused);
    held.rollback();
    try db.exec("INSERT INTO t (n) VALUES (6)");
    try refused.commit();
    try expect_count(&db, 3);

    // Never begun, both ways of ending it are nothing.
    var unused = db.transaction_late(0);
    try unused.commit();
    var dropped = db.transaction_late(0);
    dropped.rollback();
    try std.testing.expectEqual(@as(u32, 0), db.transaction_depth);
}

test "a transaction put off midway keeps what it wrote, and the nested ones their own part" {
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const folder = try scratch.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(folder);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ folder, "off.db" });
    defer std.testing.allocator.free(path);

    var runtime = try sqlite.Runtime.init(.{});
    defer runtime.deinit();
    var db = try Database.open(&runtime, path, .{});
    defer db.close();
    var other = try Database.open(&runtime, path, .{});
    defer other.close();

    try db.exec("PRAGMA journal_mode = WAL");
    try db.exec("CREATE TABLE t (n INTEGER)");

    var outer = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (1)");

    var nested = try db.transaction();
    var deeper = try db.transaction();
    {
        var select = try db.prepare("SELECT n FROM t");
        defer select.finalize();

        try std.testing.expect(try select.step());
    }

    // Read in, not written in: the first row is kept, and the other process writes.
    try std.testing.expect(db.has_written());
    try std.testing.expect(try db.put_off(0));
    try std.testing.expect(try db.put_off(0));
    try std.testing.expect(!db.has_written());
    try std.testing.expectEqual(@as(u32, 3), db.transaction_depth);
    try other.exec("INSERT INTO t (n) VALUES (2)");
    try expect_count(&other, 2);

    // One that ends without another statement ends alone.
    try deeper.commit();
    try other.exec("INSERT INTO t (n) VALUES (3)");

    // The next statement begins it again, the nested one as it was: undone by itself.
    try db.exec("INSERT INTO t (n) VALUES (4)");
    try std.testing.expectError(error.Busy, other.exec("INSERT INTO t (n) VALUES (9)"));
    try std.testing.expect(db.changed_while_off);
    db.changed_while_off = false;
    try std.testing.expect(!try db.put_off(0));
    nested.rollback();
    try db.exec("INSERT INTO t (n) VALUES (5)");

    // Written in one nested and kept by it: still the one's around it, unless that is the outermost.
    var kept = try db.transaction();
    var within = try db.transaction();
    try db.exec("INSERT INTO t (n) VALUES (6)");
    try within.commit();
    try std.testing.expect(!try db.put_off(0));
    try kept.commit();
    // Put off and begun again with nobody writing between: nothing changed, its own included.
    try std.testing.expect(try db.put_off(0));
    try db.begin_put_off();
    try std.testing.expect(!db.changed_while_off);
    try std.testing.expect(try db.put_off(0));
    try other.exec("INSERT INTO t (n) VALUES (7)");
    outer.rollback();

    try std.testing.expectEqual(@as(u32, 0), db.transaction_depth);
    try expect_count(&db, 6);
}
