//! The process's authentication state in one value: the argon2 parameters and the
//! scratch buffer every hash runs in, the throttle table, the secret CSRF tokens
//! are signed with, and a dummy hash to verify against when the user does not
//! exist — so a sign-in takes the same time whether or not the account is real.
//! Everything is allocated in `init`; a hash or a verify never allocates again. Between hashes
//! the scratch's pages are given back to the system (`release_scratch`): the buffer stays
//! the process's, but a process that signs nobody in holds none of its memory (19 MiB at the
//! default cost).
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const password = @import("password.zig");
const throttle_module = @import("throttle.zig");
const csrf = @import("csrf.zig");

/// One per process, passed by pointer to whatever signs users in.
///
/// ```zig
/// var state: auth.State = undefined;
/// try state.init(gpa, io, .{});
/// defer state.deinit();
/// ```
pub const State = struct {
    gpa: std.mem.Allocator,
    params: password.Params,
    scratch_buffer: []align(std.heap.page_size_min) u8,
    scratch: std.heap.FixedBufferAllocator,
    /// The sign-in throttle; see `Throttle` for the shape of a sign-in.
    throttle: throttle_module.Throttle,
    /// The secret CSRF tokens are signed with, and the throttle's key: the one `init` is
    /// given, so tokens hold after a restart, else drawn from the platform CSPRNG.
    secret: [csrf.secret_len]u8,
    /// The dummy hash: made at `init`, or with `dummy_on_first_use` the first time a
    /// sign-in asks for it (`dummy_hash`), so a process that signs nobody in never spends a
    /// hash on it.
    dummy_hash_buffer: [password.hash_len_max]u8,
    dummy_hash_len: u32,
    io: std.Io,

    const scratch_alignment: std.mem.Alignment = .fromByteUnits(std.heap.page_size_min);

    /// What the session cookie is called, before any prefix: every Publr app
    /// speaks the same name.
    pub const session_cookie = "publr_session";
    /// The session cookie's name for this build: `session_cookie`, or
    /// `<prefix>_publr_session` when the app passed `cookie_prefix` to the
    /// dependency (`b.dependency("publr_auth", .{ .cookie_prefix = "tyik" })`) —
    /// which an app must do to coexist with another on one host, since browsers
    /// scope cookies by host, never by port. The prefix must be cookie-name
    /// characters (an RFC 6265 token): a compile error otherwise.
    ///
    /// ```zig
    /// const id = cookie_value(req.header("cookie"), auth.State.cookie_name);
    /// ```
    pub const cookie_name = cookie_name_for(build_options.cookie_prefix);
    /// `cookie_name` under the `__Host-` prefix, for production: a browser then
    /// refuses to store the cookie unless it is `Secure`, has `Path=/` and no
    /// `Domain`, so it can only be set over TLS and only by this host, never by
    /// a sibling subdomain. Set the cookie under this name when serving over
    /// TLS; keep `cookie_name` for plain-HTTP development, where browsers
    /// would drop the `__Host-` form.
    ///
    /// ```zig
    /// const name = if (site.tls) auth.State.secure_cookie_name else auth.State.cookie_name;
    /// ```
    pub const secure_cookie_name = "__Host-" ++ cookie_name;

    pub const Options = struct {
        /// The argon2 cost; `password.params_test` for a test suite.
        params: password.Params = password.params_default,
        /// Hash the dummy password when a sign-in first asks for it, not at `init`. The
        /// caller then asks for it on every sign-in before looking the account up, so the
        /// first one costs the same whether the account exists or not.
        dummy_on_first_use: bool = false,
        /// The secret to sign with, kept by the app so what it signed holds after a restart;
        /// drawn at `init` when null.
        secret: ?[csrf.secret_len]u8 = null,
    };

    /// Allocates the scratch buffer for `options.params`, draws the secret (unless given), and
    /// hashes a random dummy password (unless `dummy_on_first_use`). Fails when the
    /// allocation fails or the platform cannot provide secure entropy.
    pub fn init(state: *State, gpa: std.mem.Allocator, io: std.Io, options: Options) !void {
        std.debug.assert(options.params.p == 1);
        std.debug.assert(options.params.m >= 8);
        std.debug.assert(options.params.m <= password.m_max);

        state.gpa = gpa;
        state.params = options.params;
        // The raw path: `alloc` writes every page in a safe build, and none of this is needed
        // before the first hash.
        const scratch_bytes = password.scratch_bytes(options.params);
        const scratch = gpa.rawAlloc(scratch_bytes, scratch_alignment, @returnAddress()) orelse
            return error.OutOfMemory;

        state.scratch_buffer = @alignCast(scratch[0..scratch_bytes]);
        errdefer gpa.rawFree(state.scratch_buffer, scratch_alignment, @returnAddress());

        state.scratch = std.heap.FixedBufferAllocator.init(state.scratch_buffer);

        if (options.secret) |secret| {
            state.secret = secret;
        } else {
            io.randomSecure(&state.secret) catch return error.EntropyUnavailable;
        }

        state.throttle = .{};
        std.crypto.auth.hmac.sha2.HmacSha256.create(&state.throttle.secret, "throttle", &state.secret);

        state.io = io;
        state.dummy_hash_len = 0;

        if (!options.dummy_on_first_use) {
            _ = state.dummy_hash();
        }

        std.debug.assert(state.scratch_buffer.len > 0);
    }

    /// Frees the scratch buffer and poisons the value.
    pub fn deinit(state: *State) void {
        std.debug.assert(state.scratch_buffer.len > 0);
        std.debug.assert(state.dummy_hash_len <= password.hash_len_max);

        state.gpa.rawFree(state.scratch_buffer, scratch_alignment, @returnAddress());
        state.* = undefined;
    }

    /// `password.hash` with this state's parameters and scratch: the encoded
    /// string to store, written into `out`.
    ///
    /// ```zig
    /// var out: [auth.password.hash_len_max]u8 = undefined;
    /// const encoded = try state.hash_password(plain, io, &out);
    /// ```
    pub fn hash_password(
        state: *State,
        plain: []const u8,
        io: std.Io,
        out: *[password.hash_len_max]u8,
    ) password.Error![]const u8 {
        std.debug.assert(state.scratch_buffer.len >= password.scratch_bytes(state.params));
        std.debug.assert(out.len == password.hash_len_max);

        state.scratch.reset();
        defer state.scratch.reset();
        defer state.release_scratch();

        return password.hash(plain, state.params, state.scratch.allocator(), io, out);
    }

    /// Whether `plain` matches the encoded hash. For an unknown account verify
    /// against `dummy_hash` instead of skipping the check, so the answer takes
    /// the same time either way.
    ///
    /// ```zig
    /// const stored = found.password_hash orelse state.dummy_hash();
    /// const ok = state.verify_password(stored, plain, io) and found.password_hash != null;
    /// ```
    pub fn verify_password(state: *State, encoded: []const u8, plain: []const u8, io: std.Io) bool {
        std.debug.assert(encoded.len <= password.hash_len_max);
        std.debug.assert(state.scratch_buffer.len > 0);

        state.scratch.reset();
        defer state.scratch.reset();
        defer state.release_scratch();

        password.verify(encoded, plain, state.scratch.allocator(), io) catch return false;

        return true;
    }

    /// The scratch's pages back to the system once a hash is done with them: the buffer stays
    /// allocated, its contents are dropped, and the next hash writes them afresh. Without
    /// this, one sign-in kept the whole scratch resident for the process's life. Where the
    /// system cannot be told, the pages simply stay.
    fn release_scratch(state: *State) void {
        std.debug.assert(state.scratch_buffer.len > 0);
        std.debug.assert(@intFromPtr(state.scratch_buffer.ptr) % std.heap.page_size_min == 0);

        const advice: ?u32 = comptime switch (builtin.os.tag) {
            .linux => std.posix.MADV.DONTNEED,
            // Plain FREE leaves the pages counted against the process until the system
            // needs them; FREE_REUSABLE takes them off its footprint at once.
            .macos, .ios => std.posix.MADV.FREE_REUSABLE,
            .freebsd, .netbsd, .openbsd, .dragonfly => std.posix.MADV.FREE,
            else => null,
        };

        if (comptime advice == null) {
            return;
        }

        // Whole pages only: a page the buffer shares with other memory is left alone.
        const whole = state.scratch_buffer.len - state.scratch_buffer.len % std.heap.page_size_min;

        if (whole == 0) {
            return;
        }

        std.posix.madvise(state.scratch_buffer.ptr, whole, advice.?) catch return;
    }

    /// A valid hash of a password nobody knows: what to verify against when the
    /// account does not exist. Made at `init`, or on the first call with
    /// `dummy_on_first_use`.
    pub fn dummy_hash(state: *State) []const u8 {
        std.debug.assert(state.dummy_hash_len <= password.hash_len_max);

        if (state.dummy_hash_len == 0) {
            var dummy_password: [32]u8 = undefined;
            state.io.random(&dummy_password);
            const dummy_hex = std.fmt.bytesToHex(dummy_password, .lower);
            const out = &state.dummy_hash_buffer;
            // The state's own scratch fits its own parameters: hashing cannot fail.
            const encoded = state.hash_password(&dummy_hex, state.io, out) catch unreachable;

            state.dummy_hash_len = @intCast(encoded.len);
        }

        std.debug.assert(state.dummy_hash_len > 0);

        return state.dummy_hash_buffer[0..state.dummy_hash_len];
    }
};

test "state hashes and verifies with its own scratch; dummy hash never matches" {
    var state: State = undefined;
    try state.init(std.testing.allocator, std.testing.io, .{
        .params = password.params_test,
    });
    defer state.deinit();

    var out: [password.hash_len_max]u8 = undefined;
    const encoded = try state.hash_password("open sesame", std.testing.io, &out);

    try std.testing.expect(state.verify_password(encoded, "open sesame", std.testing.io));
    try std.testing.expect(!state.verify_password(encoded, "open sesame!", std.testing.io));
    const dummy = state.verify_password(state.dummy_hash(), "open sesame", std.testing.io);
    try std.testing.expect(!dummy);
    try std.testing.expect(state.throttle.wait_ms(1, 0) == 0);
}

fn cookie_name_for(comptime prefix: []const u8) []const u8 {
    comptime {
        if (prefix.len > 32) {
            @compileError("cookie prefix \"" ++ prefix ++ "\" is longer than 32 bytes");
        }
        if (!cookie_prefix_valid(prefix)) {
            @compileError("cookie prefix \"" ++ prefix ++ "\" is not a cookie-name token");
        }
    }

    return if (prefix.len == 0) State.session_cookie else prefix ++ "_" ++ State.session_cookie;
}

fn cookie_prefix_valid(prefix: []const u8) bool {
    for (prefix) |char| {
        const separator = std.mem.indexOfScalar(u8, "()<>@,;:\\\"/[]?={} \t", char) != null;

        if (char <= ' ' or char >= 0x7f or separator) {
            return false;
        }
    }

    return true;
}

test "the session cookie is publr_session, optionally prefixed by the build" {
    try std.testing.expectEqualStrings("publr_session", cookie_name_for(""));
    try std.testing.expectEqualStrings("tyik_publr_session", cookie_name_for("tyik"));
    try std.testing.expect(std.mem.endsWith(u8, State.cookie_name, State.session_cookie));
    try std.testing.expectEqualStrings("__Host-" ++ State.cookie_name, State.secure_cookie_name);

    try std.testing.expect(cookie_prefix_valid("mini-cms-auth"));
    try std.testing.expect(!cookie_prefix_valid("has space"));
    try std.testing.expect(!cookie_prefix_valid("a=b"));
}

test "hashes keep working after the scratch's pages went back to the system" {
    var state: State = undefined;
    try state.init(std.testing.allocator, std.testing.io, .{
        // A cost of whole pages, so every hash below gives them back.
        .params = .{
            .t = 1,
            .m = 1024,
            .p = 1,
        },
    });
    defer state.deinit();

    try std.testing.expect(state.scratch_buffer.len >= 2 * std.heap.page_size_min);

    var out: [password.hash_len_max]u8 = undefined;
    const encoded = try state.hash_password("open sesame", std.testing.io, &out);

    try std.testing.expect(state.verify_password(encoded, "open sesame", std.testing.io));
    try std.testing.expect(state.verify_password(encoded, "open sesame", std.testing.io));
    try std.testing.expect(!state.verify_password(encoded, "open sesame!", std.testing.io));
    try std.testing.expect(!state.verify_password(state.dummy_hash(), "open sesame", std.testing.io));
}

test "a dummy hash on first use is made when first asked for, the same every time after" {
    var state: State = undefined;
    try state.init(std.testing.allocator, std.testing.io, .{
        .params = password.params_test,
        .dummy_on_first_use = true,
    });
    defer state.deinit();

    try std.testing.expectEqual(@as(u32, 0), state.dummy_hash_len);

    const first = state.dummy_hash();

    try std.testing.expect(!state.verify_password(first, "open sesame", std.testing.io));
    try std.testing.expectEqualStrings(first, state.dummy_hash());
}

test "a token signed with a kept secret holds after a restart; a drawn secret's does not" {
    const session = "a session";
    const secret: [csrf.secret_len]u8 = @splat(5);
    var buffer: [csrf.token_len]u8 = undefined;
    var before: State = undefined;
    var after: State = undefined;
    var drawn: State = undefined;

    try before.init(std.testing.allocator, std.testing.io, .{
        .params = password.params_test,
        .secret = secret,
    });
    const token = csrf.token(before.secret, session, &buffer);
    before.deinit();

    try after.init(std.testing.allocator, std.testing.io, .{
        .params = password.params_test,
        .secret = secret,
    });
    defer after.deinit();
    try drawn.init(std.testing.allocator, std.testing.io, .{
        .params = password.params_test,
    });
    defer drawn.deinit();

    try std.testing.expect(csrf.verify(after.secret, session, token));
    try std.testing.expect(!csrf.verify(drawn.secret, session, token));
}
