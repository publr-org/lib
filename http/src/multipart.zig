//! What a browser form with a file sends: a `multipart/form-data` body, read as it arrives.
//! The reader is fed the body in pieces of any size and tells a handler where each part
//! begins, hands over its bytes as they come and says where it ends, so a file of any size
//! passes through without being held.
//!
//! ```zig
//! const boundary = http.Multipart.boundary_of(req.header("content-type") orelse "") orelse
//!     return res.text(.bad_request, "not a form with files");
//! var reader = try http.Multipart.init(boundary);
//! try reader.feed(piece, &handler); // as each piece arrives
//! try reader.finish();              // once the body is over
//! ```
//!
//! The handler has `begin(part: Multipart.Part) !void`, `data(bytes: []const u8) !void` and
//! `end() !void`. Fixed capacity: a boundary past `boundary_len_max`, a part's headers past
//! `head_bytes_max` or a body that breaks the format is `error.Malformed`.
const std = @import("std");

pub const Multipart = struct {
    /// RFC 2046 caps a boundary at 70 characters.
    pub const boundary_len_max: u32 = 70;
    /// The most a part's headers may take, its blank line included.
    pub const head_bytes_max: u32 = 2048;
    const delimiter_len_max: u32 = "\r\n--".len + boundary_len_max;

    pub const Error = error{Malformed};

    /// One part's headers, as the form named it.
    pub const Part = struct {
        /// The form field's name.
        name: []const u8,
        /// The file's name as the browser gave it; null for a plain field.
        filename: ?[]const u8,
        /// Its `Content-Type`, as sent; empty when none was.
        content_type: []const u8,
    };

    const State = enum {
        /// Before the first boundary, or inside a part's body.
        body,
        /// Right after a boundary: `--` ends the body, a line break starts a part.
        after_delimiter,
        /// The `-` of a closing `--` seen, the second one to come.
        closing,
        /// The line break after a boundary: its `\n` to come.
        line_end,
        head,
        done,
    };

    delimiter_buffer: [delimiter_len_max]u8 = undefined,
    delimiter_len: u32,
    /// How much of the delimiter the bytes most recently seen match.
    matched: u32,
    state: State = .body,
    /// Whether a part is open: before the first boundary, bytes are the preamble.
    in_part: bool = false,
    head_buffer: [head_bytes_max]u8 = undefined,
    head_len: u32 = 0,
    parts: u32 = 0,

    /// A reader for bodies split by `boundary` (from `boundary_of`).
    pub fn init(boundary: []const u8) Error!Multipart {
        if (boundary.len == 0 or boundary.len > boundary_len_max) {
            return error.Malformed;
        }

        var reader: Multipart = .{
            .delimiter_len = @intCast("\r\n--".len + boundary.len),
            // The first boundary has no line break before it.
            .matched = 2,
        };

        @memcpy(reader.delimiter_buffer[0..4], "\r\n--");
        @memcpy(reader.delimiter_buffer[4..reader.delimiter_len], boundary);

        std.debug.assert(reader.delimiter_len <= delimiter_len_max);

        return reader;
    }

    /// The boundary a `multipart/form-data` content type names; null for any other type.
    pub fn boundary_of(content_type: []const u8) ?[]const u8 {
        std.debug.assert(boundary_len_max > 0);

        const kind = "multipart/form-data";

        if (content_type.len < kind.len) {
            return null;
        }

        if (!std.ascii.eqlIgnoreCase(content_type[0..kind.len], kind)) {
            return null;
        }

        const value = parameter(content_type[kind.len..], "boundary") orelse return null;

        if (value.len == 0 or value.len > boundary_len_max) {
            return null;
        }

        return value;
    }

    /// Takes the next piece of the body, telling `handler` what it holds.
    pub fn feed(reader: *Multipart, bytes: []const u8, handler: anytype) !void {
        std.debug.assert(reader.delimiter_len > 4);
        std.debug.assert(reader.matched <= reader.delimiter_len);

        var index: u32 = 0;
        const len: u32 = @intCast(bytes.len);

        while (index < len) {
            index = switch (reader.state) {
                .body => try reader.body(bytes, index, handler),
                .head => try reader.head(bytes, index, handler),
                .done => len,
                else => try reader.between(bytes[index], index),
            };
        }

        std.debug.assert(index == len);
    }

    /// Whether the body ended where it should: after its closing boundary.
    pub fn finish(reader: *const Multipart) Error!void {
        std.debug.assert(reader.delimiter_len > 4);

        if (reader.state != .done) {
            return error.Malformed;
        }
    }

    fn delimiter(reader: *const Multipart) []const u8 {
        return reader.delimiter_buffer[0..reader.delimiter_len];
    }

    /// A part's bytes up to the delimiter, handed on as runs; where reading goes on.
    fn body(reader: *Multipart, bytes: []const u8, start: u32, handler: anytype) !u32 {
        std.debug.assert(start < bytes.len);
        std.debug.assert(reader.state == .body);

        const wanted = reader.delimiter();
        const run_start = start;
        var index = start;

        while (index < bytes.len) : (index += 1) {
            const byte = bytes[index];

            if (byte == wanted[reader.matched]) {
                reader.matched += 1;

                if (reader.matched == wanted.len) {
                    const run_end = (index + 1) - @min(index + 1 - run_start, wanted.len);

                    try reader.emit(bytes[run_start..run_end], handler);
                    reader.matched = 0;
                    reader.state = .after_delimiter;

                    if (reader.in_part) {
                        try handler.end();
                    }

                    reader.in_part = false;

                    return index + 1;
                }

                continue;
            }

            if (reader.matched > 0) {
                // Matched bytes from an earlier piece are not in this one: handed on now.
                const here = index - run_start;
                const earlier = reader.matched -| here;

                try reader.emit(wanted[0..earlier], handler);
                reader.matched = 0;
            }

            // The delimiter's first byte, `\r`, is nowhere else in it: a failed match can
            // only start again at this byte.
            if (byte == wanted[0]) {
                reader.matched = 1;
            }
        }

        const held = @min(reader.matched, index - run_start);

        try reader.emit(bytes[run_start .. index - held], handler);

        return index;
    }

    fn emit(reader: *const Multipart, bytes: []const u8, handler: anytype) !void {
        std.debug.assert(reader.state == .body);

        if (bytes.len > 0 and reader.in_part) {
            try handler.data(bytes);
        }
    }

    /// One byte between a boundary and what follows it.
    fn between(reader: *Multipart, byte: u8, index: u32) Error!u32 {
        std.debug.assert(reader.state != .body and reader.state != .head);

        reader.state = switch (reader.state) {
            .after_delimiter => switch (byte) {
                '-' => .closing,
                '\r' => .line_end,
                ' ', '\t' => .after_delimiter,
                else => return error.Malformed,
            },
            .closing => if (byte == '-') .done else return error.Malformed,
            .line_end => if (byte == '\n') .head else return error.Malformed,
            else => unreachable,
        };

        if (reader.state == .head) {
            reader.head_len = 0;
        }

        return index + 1;
    }

    /// A part's headers, gathered to their blank line; where reading goes on.
    fn head(reader: *Multipart, bytes: []const u8, start: u32, handler: anytype) !u32 {
        std.debug.assert(start < bytes.len);
        std.debug.assert(reader.state == .head);

        var index = start;

        while (index < bytes.len) : (index += 1) {
            if (reader.head_len == head_bytes_max) {
                return error.Malformed;
            }

            reader.head_buffer[reader.head_len] = bytes[index];
            reader.head_len += 1;

            if (std.mem.endsWith(u8, reader.head_buffer[0..reader.head_len], "\r\n\r\n")) {
                const part = try part_of(reader.head_buffer[0 .. reader.head_len - 4]);

                try handler.begin(part);
                reader.parts += 1;
                reader.in_part = true;
                reader.state = .body;

                return index + 1;
            }
        }

        return index;
    }
};

/// A part's name, filename and type from its header lines.
fn part_of(lines: []const u8) Multipart.Error!Multipart.Part {
    std.debug.assert(lines.len <= Multipart.head_bytes_max);

    var part: Multipart.Part = .{
        .name = "",
        .filename = null,
        .content_type = "",
    };
    var named = false;
    var split = std.mem.splitSequence(u8, lines, "\r\n");

    while (split.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const header = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(header, "content-type")) {
            part.content_type = value;
        } else if (std.ascii.eqlIgnoreCase(header, "content-disposition")) {
            const disposition = "form-data";

            if (value.len < disposition.len) {
                return error.Malformed;
            }

            if (!std.ascii.eqlIgnoreCase(value[0..disposition.len], disposition)) {
                return error.Malformed;
            }

            part.name = parameter(value[disposition.len..], "name") orelse {
                return error.Malformed;
            };
            part.filename = parameter(value[disposition.len..], "filename");
            named = true;
        }
    }

    if (!named or part.name.len == 0) {
        return error.Malformed;
    }

    return part;
}

/// A `; key=value` or `; key="value"` parameter of a header's value.
fn parameter(rest: []const u8, key: []const u8) ?[]const u8 {
    std.debug.assert(key.len > 0);

    var split = std.mem.splitScalar(u8, rest, ';');

    while (split.next()) |item| {
        const pair = std.mem.trim(u8, item, " \t");
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;

        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, pair[0..equals], " \t"), key)) {
            continue;
        }

        const value = std.mem.trim(u8, pair[equals + 1 ..], " \t");

        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
            return value[1 .. value.len - 1];
        }

        return value;
    }

    return null;
}

const Recorder = struct {
    buffer: [4096]u8 = undefined,
    len: u32 = 0,

    fn add(recorder: *Recorder, bytes: []const u8) !void {
        if (recorder.len + bytes.len > recorder.buffer.len) {
            return error.NoSpaceLeft;
        }

        @memcpy(recorder.buffer[recorder.len..][0..bytes.len], bytes);
        recorder.len += @intCast(bytes.len);
    }

    pub fn begin(recorder: *Recorder, part: Multipart.Part) !void {
        try recorder.add("[");
        try recorder.add(part.name);

        if (part.filename) |filename| {
            try recorder.add("|");
            try recorder.add(filename);
            try recorder.add("|");
            try recorder.add(part.content_type);
        }

        try recorder.add("]");
    }

    pub fn data(recorder: *Recorder, bytes: []const u8) !void {
        try recorder.add(bytes);
    }

    pub fn end(recorder: *Recorder) !void {
        try recorder.add("/");
    }

    fn text(recorder: *const Recorder) []const u8 {
        return recorder.buffer[0..recorder.len];
    }
};

const sample_body = "preamble\r\n--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"name\"\r\n\r\n" ++
    "Ann\r\n--XyZ\r\n" ++
    "Content-Disposition: form-data; name=\"cv\"; filename=\"cv.pdf\"\r\n" ++
    "Content-Type: application/pdf\r\n\r\n" ++
    "%PDF\r\n-- not -X the end\r\r\n--Xy\r\n--XyZ--\r\nepilogue";
const sample_seen = "[name]Ann/[cv|cv.pdf|application/pdf]%PDF\r\n-- not -X the end\r\r\n--Xy/";

test "a body read whole and split at every byte reads the same" {
    var whole: Recorder = .{};
    var reader = try Multipart.init("XyZ");

    try reader.feed(sample_body, &whole);
    try reader.finish();
    try std.testing.expectEqualStrings(sample_seen, whole.text());
    try std.testing.expectEqual(@as(u32, 2), reader.parts);

    var split: u32 = 1;

    while (split < sample_body.len) : (split += 1) {
        var recorder: Recorder = .{};
        var pieces = try Multipart.init("XyZ");

        try pieces.feed(sample_body[0..split], &recorder);
        try pieces.feed(sample_body[split..], &recorder);
        try pieces.finish();
        try std.testing.expectEqualStrings(sample_seen, recorder.text());
    }

    var bytewise: Recorder = .{};
    var single = try Multipart.init("XyZ");

    for (sample_body) |byte| {
        try single.feed(&.{byte}, &bytewise);
    }

    try single.finish();
    try std.testing.expectEqualStrings(sample_seen, bytewise.text());
}

test "a body cut short or broken is malformed" {
    var recorder: Recorder = .{};
    var short = try Multipart.init("XyZ");

    try short.feed(sample_body[0..40], &recorder);
    try std.testing.expectError(error.Malformed, short.finish());

    var nameless = try Multipart.init("B");

    try std.testing.expectError(
        error.Malformed,
        nameless.feed("--B\r\nContent-Type: text/plain\r\n\r\nx\r\n--B--", &recorder),
    );

    var bad_line = try Multipart.init("B");

    try std.testing.expectError(error.Malformed, bad_line.feed("--Bx", &recorder));
    try std.testing.expectError(error.Malformed, Multipart.init(""));
    const long: [71]u8 = @splat('b');

    try std.testing.expectError(error.Malformed, Multipart.init(&long));

    var long_head = try Multipart.init("B");
    const filler: [2100]u8 = @splat('a');

    try long_head.feed("--B\r\nX-Pad: ", &recorder);
    try std.testing.expectError(error.Malformed, long_head.feed(&filler, &recorder));
}

test "the boundary of a form's content type" {
    const quoted = Multipart.boundary_of("multipart/form-data; boundary=\"a b\"");
    const plain = Multipart.boundary_of("Multipart/Form-Data;charset=utf-8; boundary=----WebKit1");

    try std.testing.expectEqualStrings("a b", quoted.?);
    try std.testing.expectEqualStrings("----WebKit1", plain.?);
    try std.testing.expect(Multipart.boundary_of("application/json") == null);
    try std.testing.expect(Multipart.boundary_of("multipart/form-data") == null);
    try std.testing.expect(Multipart.boundary_of("multipart/form-data; boundary=") == null);
}
